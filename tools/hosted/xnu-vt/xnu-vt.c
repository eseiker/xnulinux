// SPDX-License-Identifier: GPL-2.0-only
/* The hosted macOS on a Linux virtual terminal: while its VT is the active one it has the output and the host's keyboards
 * and pointers (XnuInput's input_in). Runs as root; Ctrl-Alt-F<n> leaves for VT n.
 *
 *     xnu-vt --tty /dev/tty8 [--output kms|gpu] [--mode native|native@2|WIDTHxHEIGHT[@2]] [--card /dev/dri/card0]
 *            [--fb /dev/shm/xnu-fb.raw] [--fps 60] [--input /var/tmp/xnu-input] [--stats SECONDS]
 *
 * kms copies xnu.ko's fb_dump into a dumb buffer; gpu shows each frame from the hosted system's own memory (xnu-vt-vk.c).
 * --mode asks xnu.ko for a display mode when the VT is entered. The hosted pointer image is not in the frame: an arrow is
 * drawn where the pointer was sent. --stats (gpu) says every SECONDS on the VT how many frames were shown and how many
 * macOS swapped, the longest time between two shown, where a frame's time went, and how the pointer's reports came.
 * Ctrl-Alt-G moves the pointer evenly by itself for ten seconds, Ctrl-Alt-R turns its smoothing off and on (path_report).
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <linux/kd.h>
#include <linux/vt.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/signalfd.h>
#include <sys/stat.h>
#include <sys/timerfd.h>
#include <time.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include "xnu-vt-vk.h"

#define MAX_DEV 32
#define BIT(a, n) (((a)[(n) / 8] >> ((n) % 8)) & 1)

static void die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "xnu-vt: ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
    exit(1);
}

struct rec { uint16_t type, code; int32_t value; } __attribute__((packed));

/* touchpad: a multi-touch pad (a MacBook's): one finger moves the pointer, two scroll, a press is a click (with two
 * fingers on the pad, the right button), and a tap of two fingers is the right button too. res: its units a millimetre;
 * last: where the finger was, have: whether last is of this touch; fingers: how many are on it; button: the one its
 * press sent; touch: when the touch began (seconds), most: the most fingers it had, travel: how far they went (mm),
 * pressed: whether it pressed the pad. */
struct dev {
    int fd; char name[24]; int abs_min[2], abs_max[2], hires[2];
    int touchpad, res[2], last[2], have[2], fingers, button, most, pressed;
    double touch, travel;
};

static int tty = -1, drm = -1, input = -1, old_kbmode = K_UNICODE, vt_num;
struct fb_tail { uint64_t seq; uint32_t width, height; };
static int width, height;
static const uint8_t *src;
static const struct fb_tail *tail;
static size_t room;
static uint8_t *prev, *frame;
static const char *ask;
static uint32_t fb_id, crtc_id, conn_id, pitch, mode_w, mode_h, scale, off_x, off_y;
static uint32_t cell;
static size_t dst_size;

/* --output gpu: xnu.ko's struct fb_ctl at fb_pa (XnuDisplay's FramebufferControl), then the scanout, mapped through fki */
struct fb_ctl {
    uint32_t magic, max_width, max_height, want_width, want_height, want_density, width, height, present_beat;
    uint32_t frame_seq, frame_id, frame_width, frame_height, frame_row_bytes;
    uint64_t frame_offset;
    uint32_t frame_ranges, frame_submits, frame_serial, reserved[13];
    struct { uint64_t pa, len; } ranges[];
};
#define FB_CTL_MAGIC 0x4d424658u
#define FB_CTL_SIZE 0x40000
#define HOLD_US 4500   /* and copying and presenting take up to 2.5 ms, of a frame's 8.3 at 120 Hz */
#define FB_CTL_RANGES ((FB_CTL_SIZE - 128) / 16)
static volatile struct fb_ctl *ctl;
static uint64_t fb_pa;   /* where ctl is */
static struct { uint32_t id; void *map; size_t len; unsigned long used; int dmabuf; } surfaces[VKP_SOURCES];   /* dmabuf: -1 none */
static unsigned long surface_clock, waits, recopies, forced, imported;
static pthread_mutex_t gpu_lock = PTHREAD_MUTEX_INITIALIZER;
static int gpu, gpu_on, gpu_wanted;
static unsigned stats_s;   /* --stats; its window starts again when the VT is entered (stats_reset, under gpu_lock) */
static int stats_reset;
static drmModeModeInfo mode;
static uint8_t *dst;
static struct dev devs[MAX_DEV];
static int ndev, active, full;
static uint8_t held[KEY_MAX / 8 + 1];
static double px, py;
static struct rec out[256];
static int nout;
static unsigned long frames, records;

static uint64_t now_us(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000 + (uint64_t)t.tv_nsec / 1000;
}

/* --stats: the swaps macOS makes (frame_submits), and the frames XnuDisplay names, each a surface other than the last, seen
 * every 100 us; late: named more than GAP_US after the one before */
static struct {
    unsigned long swaps, frames, late; uint64_t longest;
    /* the pointer: the devices' reports of its moves and the time between two of one motion, the positions sent on, and
     * macOS's frames made while it moved, with those that no position had been sent for since the last */
    unsigned long reports, gaps, sent, moving, without; uint64_t apart, most_apart;
} pace;
static unsigned long positions;   /* sent since the start (under pace_lock, as the next one) */
static uint64_t last_report;
static pthread_mutex_t pace_lock = PTHREAD_MUTEX_INITIALIZER;
#define GAP_US 12500   /* a frame and a half at 120 Hz */

static int clicked;   /* the records not yet sent press or release a button */

static void put(uint16_t type, uint16_t code, int32_t value)
{
    if (nout == (int)(sizeof out / sizeof out[0]))
        die("more than %d input records without a report end", nout);
    out[nout++] = (struct rec){type, code, value};
    clicked |= type == EV_KEY && code >= BTN_LEFT && code <= BTN_MIDDLE;
}

static void flush_input(void)
{
    if (!nout)
        return;
    put(EV_SYN, 0, 0);
    ssize_t n = write(input, out, nout * sizeof out[0]);
    if (n != (ssize_t)(nout * sizeof out[0]))
        die("input write: %s", n < 0 ? strerror(errno) : "short");
    records += nout;
    nout = 0;
}

static void release_keys(void)
{
    for (int k = 0; k <= KEY_MAX; k++)
        if (BIT(held, k)) {
            put(EV_KEY, k, 0);
            held[k / 8] &= ~(1 << (k % 8));
            if (nout > 200)
                flush_input();
        }
    flush_input();
}

/* Keyboards, mice and absolute pointers not open yet (at the VT's start, and those plugged in later); a device with
 * only a power or lid key stays with the system. */
static char refused[MAX_DEV][sizeof devs[0].name];
static int nrefused;

static void open_devices(void)
{
    DIR *d = opendir("/dev/input");
    struct dirent *e;
    if (!d)
        die("/dev/input: %s", strerror(errno));
    while ((e = readdir(d)) && ndev < MAX_DEV) {
        char path[280];
        uint8_t ev[EV_MAX / 8 + 1] = {0}, key[KEY_MAX / 8 + 1] = {0}, rel[REL_MAX / 8 + 1] = {0}, abs[ABS_MAX / 8 + 1] = {0};
        int open_already = 0;
        if (strncmp(e->d_name, "event", 5) || strlen(e->d_name) >= sizeof devs[0].name)
            continue;
        for (int i = 0; i < ndev; i++)
            open_already |= !strcmp(devs[i].name, e->d_name);
        for (int i = 0; i < nrefused; i++)
            open_already |= !strcmp(refused[i], e->d_name);
        if (open_already)
            continue;
        snprintf(path, sizeof path, "/dev/input/%s", e->d_name);
        int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0 && errno == ENOENT)
            continue;
        if (fd < 0) {   /* a device whose driver refuses an open (EPIPE from one of a MacBook's under Asahi) stays the system's */
            fprintf(stderr, "xnu-vt: %s: %s: left to the system\n", path, strerror(errno));
            if (nrefused < MAX_DEV)
                strcpy(refused[nrefused++], e->d_name);   /* asked once: the scan each second does not ask again */
            continue;
        }
        ioctl(fd, EVIOCGBIT(0, sizeof ev), ev);
        ioctl(fd, EVIOCGBIT(EV_KEY, sizeof key), key);
        ioctl(fd, EVIOCGBIT(EV_REL, sizeof rel), rel);
        ioctl(fd, EVIOCGBIT(EV_ABS, sizeof abs), abs);
        int keyboard = BIT(ev, EV_KEY) && BIT(key, KEY_A) && BIT(key, KEY_ENTER);
        int mouse = BIT(ev, EV_REL) && BIT(rel, REL_X) && BIT(key, BTN_LEFT);
        int tablet = BIT(ev, EV_ABS) && BIT(abs, ABS_X) && BIT(abs, ABS_Y) && BIT(key, BTN_LEFT) && !BIT(abs, ABS_MT_SLOT);
        int touchpad = BIT(ev, EV_ABS) && BIT(abs, ABS_X) && BIT(abs, ABS_Y) && BIT(key, BTN_LEFT) && BIT(abs, ABS_MT_SLOT) &&
            BIT(key, BTN_TOUCH);
        if (!keyboard && !mouse && !tablet && !touchpad) {
            close(fd);
            continue;
        }
        struct dev *v = &devs[ndev];
        *v = (struct dev){.fd = fd, .touchpad = touchpad};
        strcpy(v->name, e->d_name);
        v->hires[0] = BIT(rel, REL_WHEEL_HI_RES);
        v->hires[1] = BIT(rel, REL_HWHEEL_HI_RES);
        for (int a = 0; a < 2 && (tablet || touchpad); a++) {
            struct input_absinfo info;
            if (ioctl(fd, EVIOCGABS(a), &info) || info.maximum <= info.minimum)
                die("%s: no range for its axis %d", path, a);
            v->abs_min[a] = info.minimum;
            v->abs_max[a] = info.maximum;
            v->res[a] = info.resolution > 0 ? info.resolution : (info.maximum - info.minimum) / 100;   /* else: 10 cm across */
            if (v->res[a] < 1)
                v->res[a] = 1;
        }
        int clock = CLOCK_MONOTONIC;   /* the reports' times, as now_us */
        if (ioctl(fd, EVIOCSCLOCKID, &clock))
            die("%s: its clock: %s", path, strerror(errno));
        if (active && ioctl(fd, EVIOCGRAB, 1))
            die("%s: grab: %s", path, strerror(errno));
        ndev++;
    }
    closedir(d);
}

/* The devices stay open while the VT is not the active one, only not grabbed: a driver that powers its device down at
 * the last close (a MacBook's touchpad under Asahi) refuses the next open with EPIPE, and the desktop's compositor
 * closes them when it leaves for this VT. On: what they buffered meanwhile is dropped first. */
static void grab_devices(int on)
{
    int kept = 0;
    for (int i = 0; i < ndev; i++) {
        struct input_event drop[64];
        while (on && read(devs[i].fd, drop, sizeof drop) > 0)
            ;
        if (ioctl(devs[i].fd, EVIOCGRAB, on)) {
            if (errno != ENODEV)
                die("%s: grab: %s", devs[i].name, strerror(errno));
            close(devs[i].fd);   /* unplugged meanwhile */
            continue;
        }
        devs[i].have[0] = devs[i].have[1] = devs[i].fingers = devs[i].button = 0;
        devs[kept++] = devs[i];
    }
    ndev = kept;
}

static void gpu_hold(void)
{
    __atomic_store_n(&gpu_wanted, 1, __ATOMIC_RELEASE);
    pthread_mutex_lock(&gpu_lock);
    __atomic_store_n(&gpu_wanted, 0, __ATOMIC_RELEASE);
}

/* The pointer's way from the devices to macOS. A device reports at a rate of its own, XnuInput looks for reports every
 * 4 ms and more, and WindowServer moves a dragged window to the last position it has as it makes a frame: of 120 frames a
 * second, one in five has no new position where a pad reports 95 times, and the window stands still in it however well
 * it is drawn. So the positions sent on are the devices' path as it was PATH_BEHIND_US ago, every
 * PATH_TICK_US: between two reports on the line between them, and a little past the last one, by at most half the time
 * between it and the one before, where the next is late. A button's press and release go at the reported position itself.
 *
 * Two fingers' scrolling goes the same way: an application scrolls by what came since its last frame, and a pad's
 * reports every 8 ms are one in most frames of 120 a second, two or none in others. */
#define PATH_TICK_US 2000
#define PATH_BEHIND_US 5000
#define PATH_REST_US 25000   /* no report for so long: the pointer rests where the last one had it */
static double rx, ry;   /* where the devices have the pointer; px, py: where it was sent */
static struct path {
    struct { uint64_t t; double x, y; } at[3];   /* the last reports, the newest last */
    int on, ended;   /* ended: no report comes after the last, there is nothing past it */
} way, scroll;       /* the pointer's; the scrolling's, in wheel units of 120 a notch */
static double sx, sy, sent_x, sent_y;   /* all that was scrolled, and what of it was sent */
static int path_fd = -1, moved, scrolled, smooth = 1;
/* Ctrl-Alt-G: the pointer goes to and fro by itself for GLIDE_US, evenly, whatever the devices report: a window held
 * meanwhile that does not move evenly is not drawn or shown evenly. In the first half its position is sent every
 * PATH_TICK_US, in the second every PAD_TICK_US, as often as a pad reports. What the window did is measured in the frames
 * shown (track_shown) and said at the end. Ctrl-Alt-R: the path above, or each report as it comes. */
#define GLIDE_US 10000000
#define GLIDE_SPEED 1000   /* output pixels a second */
#define GLIDE_REACH 500    /* to each side */
#define PAD_TICK_US 8000
static uint64_t glide_end, glide_last, glide_turn, glide_late;   /* when it last turned round; the longest time between two positions */

/* The frames shown while the pointer goes by itself: of each the pixels in some rows below the pointer, to either side */
#define TRACK_ROWS 16
#define TRACK_SIDE 300
#define TRACK_MOST 60      /* pixels a frame looked for */
#define TRACK_FRAMES 1400
#define TRACK_PLAIN 1000   /* track_shift: the rows are too plain to tell */
#define TURN_MS 150        /* the window follows a turn some frames later: these are left out of the count */
static struct track {
    int fresh, slow, turned, x;   /* another surface than the one before; the second half; ms since a turn; the first pixel's column */
    uint8_t green[TRACK_ROWS][2 * TRACK_SIDE];
} *track;
static int tracked, tracking;      /* tracking: the presenting thread fills track (set and cleared under gpu_lock) */
static double glide_low, glide_high, glide_speed;

static void pointer(void)
{
    static int x = -1, y = -1;
    if (!scale)
        return;
    int nx = (int)(px * 32767 / (width - 1)), ny = (int)(py * 32767 / (height - 1));
    if (nx == x && ny == y)
        return;
    put(EV_ABS, 0, x = nx);
    put(EV_ABS, 1, y = ny);
    pthread_mutex_lock(&pace_lock);
    pace.sent++;
    positions++;
    pthread_mutex_unlock(&pace_lock);
}

/* Ticks every `every_us` while the pointer or the scrolling is on its way. */
static void path_timer(int every_us)
{
    if (!glide_end && !way.on && !scroll.on)
        every_us = 0;
    struct itimerspec t = {{0, every_us * 1000}, {0, every_us * 1000}};
    if (timerfd_settime(path_fd, 0, &t, NULL))
        die("the pointer's timer: %s", strerror(errno));
}

/* The pointer where the devices have it, at once. */
static void path_rest(void)
{
    px = rx;
    py = ry;
    way.on = 0;
    if (!glide_end)
        path_timer(PATH_TICK_US);
    pointer();
}

/* A report at `t` has the path at x, y; it came from x0, y0 where it was at rest. */
static void path_add(struct path *p, uint64_t t, double x0, double y0, double x, double y)
{
    int on = p->on;
    if (!on)   /* from rest: the way to the first report takes as long as one between two */
        for (int i = 0; i < 3; i++) {
            p->at[i].t = t - 10000 * (3 - i);
            p->at[i].x = x0;
            p->at[i].y = y0;
        }
    if (t > p->at[2].t) {
        p->at[0] = p->at[1];
        p->at[1] = p->at[2];
    }
    p->at[2].t = t;
    p->at[2].x = x;
    p->at[2].y = y;
    p->on = 1;
    p->ended = 0;
    if (!on && !glide_end)
        path_timer(PATH_TICK_US);
}

/* Where the path was PATH_BEHIND_US before `now`; the step it is on, from at[] of what this returns to the next. */
static int path_then(const struct path *p, uint64_t now, double *x, double *y)
{
    uint64_t then = now - PATH_BEHIND_US;
    int i = then < p->at[1].t ? 0 : 1;
    double span = p->at[i + 1].t - p->at[i].t, most = p->ended ? 1 : 1 + (span / 2 < 8000 ? span / 2 : 8000) / span;
    double f = ((double)then - (double)p->at[i].t) / span;
    f = f < 0 ? 0 : f > most ? most : f;
    *x = p->at[i].x + (p->at[i + 1].x - p->at[i].x) * f;
    *y = p->at[i].y + (p->at[i + 1].y - p->at[i].y) * f;
    return i;
}

/* Scrolls on to x, y. In whole pixels: XnuInput has 3 units a pixel, and macOS takes a part of one for all of it. */
static void scroll_to(double x, double y)
{
    int dx = (int)((x - sent_x) / 3) * 3, dy = (int)((y - sent_y) / 3) * 3;
    if (dx)
        put(EV_REL, REL_HWHEEL_HI_RES, dx);
    if (dy)
        put(EV_REL, REL_WHEEL_HI_RES, dy);
    sent_x += dx;
    sent_y += dy;
}

static void move_to(int axis, double to)
{
    double max = (axis ? height : width) - 1;
    if (glide_end)
        return;
    *(axis ? &ry : &rx) = to < 0 ? 0 : to > max ? max : to;
    moved = 1;
}

/* A device's report ends, made at `t`. */
static void path_report(uint64_t t)
{
    static double scroll_was[2];
    if (moved) {
        pthread_mutex_lock(&pace_lock);
        uint64_t gap = t - last_report;
        pace.reports++;
        if (gap < 50000) {   /* longer: another motion */
            pace.gaps++;
            pace.apart += gap;
            if (gap > pace.most_apart)
                pace.most_apart = gap;
        }
        last_report = t;
        pthread_mutex_unlock(&pace_lock);
    }
    if (clicked || (moved && !smooth)) {
        path_rest();
    } else if (moved) {
        path_add(&way, t, px, py, rx, ry);
    }
    if (scrolled && smooth)
        path_add(&scroll, t, scroll_was[0], scroll_was[1], sx, sy);
    else if (scrolled)
        scroll_to(sx, sy);
    scroll_was[0] = sx;
    scroll_was[1] = sy;
    clicked = moved = scrolled = 0;
}

/* How far the picture around the pointer went from one frame to the next: the shift with the least difference. */
static int track_shift(const struct track *a, const struct track *b)
{
    long least = -1, most = 0;
    int shift = 0;
    for (int d = -TRACK_MOST; d <= TRACK_MOST; d++) {
        /* the picture's column c is at c - b->x in b, and was d to the left in a */
        int from = b->x > a->x + d ? b->x : a->x + d, to = (b->x < a->x + d ? b->x : a->x + d) + 2 * TRACK_SIDE;
        long sum = 0;
        if (to - from < TRACK_SIDE)
            continue;
        for (int r = 0; r < TRACK_ROWS; r++)
            for (int c = from; c < to; c++)
                sum += abs(b->green[r][c - b->x] - a->green[r][c - d - a->x]);
        sum = sum * 100 / (to - from);
        if (least < 0 || sum < least) {
            least = sum;
            shift = d;
        }
        most = sum > most ? sum : most;
    }
    return most < 100 * TRACK_ROWS / 4 || least * 2 > most ? TRACK_PLAIN : shift;
}

static int track_line(char *line, int size, const struct track *t, int d)
{
    return d == TRACK_PLAIN ? snprintf(line, size, " ?") : snprintf(line, size, t->fresh ? " %d" : d ? " %d*" : " -", d);
}

static void track_say(void)
{
    for (int slow = 0; slow < 2; slow++) {
        int shown = 0, fresh = 0, still = 0, jumps = 0, plain = 0, moves = 0, turns = 0;
        double sum = 0, squares = 0;
        char line[1200] = "", turn[600] = "";
        for (int i = 1, n = 0, m = 0; i < tracked; i++) {
            const struct track *t = &track[i];
            if (t->slow != slow)
                continue;
            int d = track_shift(&track[i - 1], t);
            turns += t->turned < track[i - 1].turned;
            if (turns == 3 && t->turned < 600 && m < (int)sizeof turn - 16)
                m += track_line(turn + m, sizeof turn - m, t, d);
            if (t->turned < TURN_MS)
                continue;
            shown++;
            fresh += t->fresh;
            if (n < (int)sizeof line - 16 && shown > 60 && shown <= 300)
                n += track_line(line + n, sizeof line - n, t, abs(d));
            if (d == TRACK_PLAIN) {
                plain++;
                continue;
            }
            d = abs(d);
            moves++;
            sum += d;
            squares += d * d;
            still += d == 0;
            jumps += d > 1.6 * GLIDE_SPEED / scale / 120;
        }
        double mean = moves ? sum / moves : 0;
        fprintf(stderr, "xnu-vt: the window, a position every %d ms: %d frames shown, %d of them macOS's new ones; it went %.1f pixels a frame "
                "(the pointer %.1f), uneven by %.1f; it stood still in %d, went more than 1.6 times as far in %d; %d too plain to tell\n",
                (slow ? PAD_TICK_US : PATH_TICK_US) / 1000, shown, fresh, mean, (double)GLIDE_SPEED / scale / 120,
                sqrt(moves ? squares / moves - mean * mean : 0), still, jumps, plain);
        /* (*: the surface named was the last one's: XnuDisplay gave up the frame between, and macOS drew in the one shown) */
        fprintf(stderr, "xnu-vt: pixels in each frame shown (-: no new frame, *: in the same surface):%s\n", line);
        fprintf(stderr, "xnu-vt: and in the %d ms after a turn, to the right and (-) to the left:%s\n", 600, turn);
    }
}

static void path_tick(void)
{
    uint64_t now = now_us();
    if (glide_end) {
        rx += glide_speed * (now - glide_last) / 1e6;
        if (now - glide_last > glide_late)
            glide_late = now - glide_last;
        glide_last = now;
        if (rx >= glide_high || rx <= glide_low) {
            rx = rx >= glide_high ? glide_high : glide_low;
            glide_speed = rx == glide_high ? -fabs(glide_speed) : fabs(glide_speed);
            glide_turn = now;
        }
        static int slow;
        if (slow != (now > glide_end - GLIDE_US / 2)) {
            slow = !slow;
            path_timer(slow ? PAD_TICK_US : PATH_TICK_US);
        }
        if (now >= glide_end) {
            glide_end = 0;
            if (gpu) {
                gpu_hold();
                tracking = 0;
                pthread_mutex_unlock(&gpu_lock);
                track_say();
            }
            fprintf(stderr, "xnu-vt: the pointer is the devices' again; %.1f ms at most between two of its positions\n", glide_late / 1e3);
        }
        pthread_mutex_lock(&pace_lock);
        last_report = now;
        pthread_mutex_unlock(&pace_lock);
        path_rest();
    } else if (way.on && now - way.at[2].t > PATH_REST_US) {
        path_rest();
    } else if (way.on) {
        double x, y;
        path_then(&way, now, &x, &y);
        px = x < 0 ? 0 : x > width - 1 ? width - 1 : x;
        py = y < 0 ? 0 : y > height - 1 ? height - 1 : y;
        pointer();
    }
    if (scroll.on) {
        double x, y;
        int i = path_then(&scroll, now, &x, &y);
        /* gone a little too far past a late report's place, it waits there and does not scroll back */
        if ((x - sent_x) * (scroll.at[i + 1].x - scroll.at[i].x) <= 0)
            x = sent_x;
        if ((y - sent_y) * (scroll.at[i + 1].y - scroll.at[i].y) <= 0)
            y = sent_y;
        scroll_to(x, y);
        if (now - scroll.at[2].t > (scroll.ended ? PATH_BEHIND_US : PATH_REST_US)) {
            scroll.on = 0;
            if (!glide_end)
                path_timer(PATH_TICK_US);
        }
    }
}

static void glide(void)
{
    double reach = (double)GLIDE_REACH / scale;
    path_rest();
    glide_low = rx > reach ? rx - reach : 0;
    glide_high = rx + reach < width - 1 ? rx + reach : width - 1;
    glide_speed = (double)GLIDE_SPEED / scale;
    glide_last = now_us();
    glide_end = glide_last + GLIDE_US;
    glide_turn = glide_last;
    glide_late = 0;
    if (gpu) {
        if (!track && !(track = malloc(TRACK_FRAMES * sizeof *track)))
            die("out of memory");
        gpu_hold();
        tracked = 0;
        tracking = 1;
        pthread_mutex_unlock(&gpu_lock);
    }
    path_timer(PATH_TICK_US);
    fprintf(stderr, "xnu-vt: the pointer goes to and fro by itself for %d s\n", GLIDE_US / 1000000);
}

static void acquire(void);
static void release(void);

/* While macOS's screen moves, the host's CPUs run at their highest clock. At the clocks schedutil chose, WindowServer's one
 * busy thread did not make a frame in every vertical sync. Each of the hosted CPUs is a thread of Linux's bound to a CPU,
 * and macOS moves its own threads from one to another: Linux sees a load on each, not the one thread that is late. */
#ifndef CPUFREQ
#define CPUFREQ "/sys/devices/system/cpu/cpufreq"
#endif
#define CLOCKS_US 1000000   /* a screen still for so long gives them back */
static uint64_t last_change;   /* when the presenting thread last had a new frame */

static void clock_write(const char *policy, const char *file, const char *value)
{
    char path[320];
    snprintf(path, sizeof path, CPUFREQ "/%s/%s", policy, file);
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0 || write(fd, value, strlen(value)) < 0)
        die("%s: %s", path, strerror(errno));
    close(fd);
}

static void clock_read(const char *policy, const char *file, char *value, int size)
{
    char path[320];
    snprintf(path, sizeof path, CPUFREQ "/%s/%s", policy, file);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    ssize_t n = fd < 0 ? -1 : read(fd, value, size - 1);
    if (n < 0)
        die("%s: %s", path, strerror(errno));
    value[n] = 0;
    close(fd);
}

static void clocks(int up)
{
    static int raised;
    char value[32];
    if (up == raised)
        return;
    raised = up;
    DIR *d = opendir(CPUFREQ);
    if (!d) {
        if (errno != ENOENT)   /* a host whose clocks are not Linux's to set */
            die(CPUFREQ ": %s", strerror(errno));
        return;
    }
    for (struct dirent *e; (e = readdir(d));)
        if (!strncmp(e->d_name, "policy", 6)) {
            clock_read(e->d_name, up ? "scaling_max_freq" : "cpuinfo_min_freq", value, sizeof value);
            clock_write(e->d_name, "scaling_min_freq", value);
        }
    closedir(d);
}

static void clocks_down(void)
{
    clocks(0);
}

/* Output pixels a millimetre of a finger's travel, slow, and how much faster it goes when the finger is quick (a
 * millimetre or more an event); scrolling's pixels a millimetre, as XnuInput's scroll service takes them (wheel units of
 * 120 a 40-pixel notch). */
#define PAD_GAIN 6.0
#define PAD_ACCEL 2.0
#define PAD_SCROLL 12.0
/* A tap: the fingers off the pad within this many seconds of the first touching it, having gone less than this many
 * millimetres, without pressing it (libinput's tap is 180 ms and about 1.3 mm of travel) */
#define TAP_SECONDS 0.25
#define TAP_MM 2.0

static void touchpad_event(struct dev *v, const struct input_event *e)
{
    if (e->type == EV_KEY) {
        int f = e->code == BTN_TOOL_FINGER ? 1 : e->code == BTN_TOOL_DOUBLETAP ? 2 : e->code == BTN_TOOL_TRIPLETAP ? 3 :
            e->code == BTN_TOOL_QUADTAP ? 4 : e->code == BTN_TOOL_QUINTTAP ? 5 : 0;
        if (f && e->value) {
            v->fingers = f;
            v->most = f > v->most ? f : v->most;
            v->have[0] = v->have[1] = 0;   /* the emulated position jumps to another finger when their number changes */
            scroll.ended = 1;
        } else if (e->code == BTN_TOUCH && e->value) {
            v->touch = e->input_event_sec + e->input_event_usec / 1e6;
            v->most = v->fingers;
            v->travel = 0;
            v->pressed = 0;
        } else if (e->code == BTN_TOUCH && !e->value) {
            double now = e->input_event_sec + e->input_event_usec / 1e6;
            if (v->most == 2 && !v->pressed && now - v->touch < TAP_SECONDS && v->travel < TAP_MM && scale) {
                path_rest();
                put(EV_KEY, BTN_RIGHT, 1);   /* a two-finger tap: the right button, down and up */
                flush_input();
                put(EV_KEY, BTN_RIGHT, 0);
            }
            v->fingers = 0;
            scroll.ended = 1;
            v->most = 0;
            v->have[0] = v->have[1] = 0;
        } else if (e->code == BTN_LEFT && e->value != 2 && scale) {
            if (e->value) {
                v->button = v->fingers >= 2 ? BTN_RIGHT : BTN_LEFT;
                v->pressed = 1;
            }
            if (v->button) {
                put(EV_KEY, v->button, e->value);
                if (e->value)   /* held, for release_keys when the VT is left with it down */
                    held[v->button / 8] |= 1 << (v->button % 8);
                else
                    held[v->button / 8] &= ~(1 << (v->button % 8));
            }
            if (!e->value)
                v->button = 0;
        }
        return;
    }
    if (e->type != EV_ABS || (e->code != ABS_X && e->code != ABS_Y) || !v->fingers || !scale)
        return;
    int a = e->code == ABS_Y;
    int was = v->last[a], had = v->have[a];
    v->last[a] = e->value;
    v->have[a] = 1;
    if (!had)
        return;
    double mm = (double)(e->value - was) / v->res[a];
    v->travel += mm < 0 ? -mm : mm;
    if (v->fingers == 1) {
        double fast = mm < 0 ? -mm : mm, pixels = mm * PAD_GAIN * (1 + PAD_ACCEL * (fast > 1 ? 1 : fast));
        move_to(a, (a ? ry : rx) + pixels * (double)cell / scale);
    } else if (v->fingers == 2) {
        /* fingers moving down show what is above, as a MacBook's pad does with natural scrolling */
        *(a ? &sy : &sx) += (a ? mm : -mm) * PAD_SCROLL * 3;
        scrolled = 1;
    }
}

static int read_device(struct dev *v)
{
    struct input_event ev[64];
    ssize_t n;
    while ((n = read(v->fd, ev, sizeof ev)) > 0) {
        for (int i = 0; i < (int)(n / sizeof ev[0]) && active; i++) {
            const struct input_event *e = &ev[i];
            if (e->type == EV_SYN && e->code == SYN_REPORT) {
                path_report((uint64_t)e->input_event_sec * 1000000 + (uint64_t)e->input_event_usec);
                flush_input();
            } else if (v->touchpad) {
                touchpad_event(v, e);
            } else if (e->type == EV_KEY && e->value != 2) {   /* the hosted system repeats keys itself */
                int ctrl = BIT(held, KEY_LEFTCTRL) || BIT(held, KEY_RIGHTCTRL), alt = BIT(held, KEY_LEFTALT) || BIT(held, KEY_RIGHTALT);
                int fn = e->code >= KEY_F1 && e->code <= KEY_F10 ? e->code - KEY_F1 + 1 : e->code == KEY_F11 ? 11 : e->code == KEY_F12 ? 12 : 0;
                if (e->value && ctrl && alt && fn) {
                    if (fn != vt_num && ioctl(tty, VT_ACTIVATE, fn))
                        die("VT_ACTIVATE %d: %s", fn, strerror(errno));
                    continue;
                }
                if ((e->code == KEY_G || e->code == KEY_R) && (e->value ? ctrl && alt : !BIT(held, e->code))) {
                    if (e->value && e->code == KEY_G && scale) {
                        glide();
                    } else if (e->value && e->code == KEY_R) {
                        smooth = !smooth;
                        fprintf(stderr, "xnu-vt: %s\n", smooth ? "the path between a pointer's reports" : "a pointer's reports as they come");
                    }
                    continue;
                }
                if (e->value)
                    held[e->code / 8] |= 1 << (e->code % 8);
                else
                    held[e->code / 8] &= ~(1 << (e->code % 8));
                put(EV_KEY, e->code, e->value);
            } else if (!scale) {
            } else if (e->type == EV_REL && (e->code == REL_X || e->code == REL_Y)) {
                int a = e->code == REL_Y;   /* the pointer's speed on the output is the same in every mode */
                move_to(a, (a ? ry : rx) + e->value * (double)cell / scale);
            } else if (e->type == EV_REL && (e->code == REL_WHEEL_HI_RES || e->code == REL_HWHEEL_HI_RES)) {
                put(EV_REL, e->code, e->value);
            } else if (e->type == EV_REL && (e->code == REL_WHEEL || e->code == REL_HWHEEL)) {
                /* as XnuInput's scrolling by pixels (120 a notch): macOS scales a HID wheel by the rate of its reports */
                int h = e->code == REL_HWHEEL;
                if (!v->hires[h])
                    put(EV_REL, h ? REL_HWHEEL_HI_RES : REL_WHEEL_HI_RES, e->value * 120);
            } else if (e->type == EV_ABS && (e->code == ABS_X || e->code == ABS_Y)) {
                int a = e->code == ABS_Y;
                double f = (double)(e->value - v->abs_min[a]) / (v->abs_max[a] - v->abs_min[a]);
                move_to(a, f * ((a ? height : width) - 1));
            }
        }
    }
    if (n < 0 && errno == ENODEV)
        return 0;
    if (n < 0 && errno != EAGAIN)
        die("%s: read: %s", v->name, strerror(errno));
    return 1;
}

/* The arrow: X its outline, . its body; its tip is the pointer's position. */
static const char *const arrow[] = {
    "X           ", "XX          ", "X.X         ", "X..X        ", "X...X       ", "X....X      ", "X.....X     ",
    "X......X    ", "X.......X   ", "X........X  ", "X.........X ", "X......XXXXX", "X...X..X    ", "X..X X..X   ",
    "X.X  X..X   ", "XX    X..X  ", "X     X..X  ", "       XX   ",
};
#define ARROW_H ((int)(sizeof arrow / sizeof arrow[0]))

static void draw_arrow(int cx, int cy)
{
    uint32_t sx = off_x + cx * scale, sy = off_y + cy * scale, ex = off_x + width * scale, ey = off_y + height * scale;
    for (int y = 0; y < ARROW_H; y++)
        for (int x = 0; arrow[y][x]; x++) {
            if (arrow[y][x] == ' ')
                continue;
            uint32_t color = arrow[y][x] == 'X' ? 0x00000000 : 0x00ffffff;
            for (uint32_t j = 0; j < cell && sy + y * cell + j < ey; j++) {
                uint32_t *d = (uint32_t *)(dst + (size_t)(sy + y * cell + j) * pitch) + sx + x * cell;
                for (uint32_t k = 0; k < cell && sx + x * cell + k < ex; k++)
                    d[k] = color;
            }
        }
}

static void resize(int w, int h)
{
    if (width) {
        px = px * (w - 1) / (width - 1);
        py = py * (h - 1) / (height - 1);
    } else {
        px = w / 2;
        py = h / 2;
    }
    rx = px;
    ry = py;
    way.on = scroll.on = 0;
    glide_end = 0;
    tracking = 0;   /* (the presenting thread waits meanwhile) */
    path_timer(0);
    width = w;
    height = h;
    scale = mode_w / width < mode_h / height ? mode_w / width : mode_h / height;
    off_x = (mode_w - width * scale) / 2;
    off_y = (mode_h - height * scale) / 2;
    memset(dst, 0, dst_size);
    full = 1;
    fprintf(stderr, "xnu-vt: hosted %dx%d x%u on %ux%u\n", width, height, scale, mode_w, mode_h);
    if (!scale)
        fprintf(stderr, "xnu-vt: the output's mode is smaller than the hosted display's: nothing is drawn\n");
}

/* The hosted system's pages at these physical ranges, in order, as fki maps them for a host service. */
struct range { uint64_t pa, len; };
static void *foreign(const struct range *ranges, unsigned count, size_t len)
{
    struct foreign_arg { uint64_t ranges, count; } arg = {(uintptr_t)ranges, count};
    int hc = open("/dev/xnu-hostcall", O_RDWR | O_CLOEXEC);
    if (hc < 0)
        die("/dev/xnu-hostcall: %s", strerror(errno));
    int fd = ioctl(hc, _IOW('X', 4, struct foreign_arg), &arg);   /* XNU_HOSTCALL_FOREIGN */
    if (fd < 0)
        die("the hosted system's memory at %#llx (%u ranges): %s", (unsigned long long)ranges[0].pa, count, strerror(errno));
    close(hc);   /* open, it would count as a service that answers the hosted system's calls */
    void *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (p == MAP_FAILED)
        die("the hosted system's memory at %#llx: mmap: %s", (unsigned long long)ranges[0].pa, strerror(errno));
    close(fd);
    return p;
}

/* The same pages as a dma-buf, for a GPU that imports one (vkp_dmabuf); -1 where the GPU takes the mapping itself. */
static int foreign_dmabuf(const struct range *ranges, unsigned count)
{
    if (!vkp_dmabuf())
        return -1;
    struct foreign_arg { uint64_t ranges, count; } arg = {(uintptr_t)ranges, count};
    int hc = open("/dev/xnu-hostcall", O_RDWR | O_CLOEXEC);
    if (hc < 0)
        die("/dev/xnu-hostcall: %s", strerror(errno));
    int fd = ioctl(hc, _IOW('X', 6, struct foreign_arg), &arg);   /* XNU_HOSTCALL_FOREIGN_DMABUF */
    if (fd < 0)
        die("the hosted system's memory at %#llx (%u ranges) as a dma-buf: %s", (unsigned long long)ranges[0].pa, count,
            strerror(errno));
    close(hc);
    return fd;
}

/* The frame XnuDisplay names at `seq` as a view (of width 0 when it cannot be shown). 0: it changed meanwhile. */
static int frame_view(struct vkp_view *v, uint32_t seq, const char *const *rows)
{
    static struct range ranges[FB_CTL_RANGES];
    uint32_t id = ctl->frame_id, w = ctl->frame_width, h = ctl->frame_height, row = ctl->frame_row_bytes, count = ctl->frame_ranges;
    uint64_t offset = ctl->frame_offset;
    unsigned source = 0;
    size_t len = FB_CTL_SIZE + room;
    if (!id) {
        w = ctl->width;
        h = ctl->height;
        row = w * 4;
        offset = FB_CTL_SIZE;
    } else {
        unsigned oldest = 1;
        for (unsigned i = 1; i < VKP_SOURCES; i++) {
            if (surfaces[i].id == id)
                source = i;
            if (surfaces[i].used < surfaces[oldest].used)
                oldest = i;
        }
        if (!source) {
            if (!count || count > FB_CTL_RANGES)
                return 0;
            len = 0;
            for (uint32_t i = 0; i < count; i++) {
                ranges[i].pa = ctl->ranges[i].pa;
                ranges[i].len = ctl->ranges[i].len;
                len += ranges[i].len;
            }
            if (ctl->frame_seq != seq)
                return 0;
            source = oldest;
            if (surfaces[source].map) {
                vkp_source(source, NULL, -1, 0);
                munmap(surfaces[source].map, surfaces[source].len);
                if (surfaces[source].dmabuf >= 0)
                    close(surfaces[source].dmabuf);
            }
            surfaces[source].map = foreign(ranges, count, len);
            surfaces[source].dmabuf = foreign_dmabuf(ranges, count);
            surfaces[source].len = len;
            surfaces[source].id = id;
            vkp_source(source, surfaces[source].map, surfaces[source].dmabuf, len);
            imported++;
        }
        surfaces[source].used = ++surface_clock;
        len = surfaces[source].len;
    }
    if (ctl->frame_seq != seq)
        return 0;
    uint32_t s = w && h ? (mode_w / w < mode_h / h ? mode_w / w : mode_h / h) : 0;
    if (!s || (row & 3) || row < (uint64_t)w * 4 || offset + (uint64_t)(h - 1) * row + (uint64_t)w * 4 > len) {
        *v = (struct vkp_view){0};
        return 1;
    }
    int32_t x = (mode_w - w * s) / 2, y = (mode_h - h * s) / 2;
    *v = (struct vkp_view){.source = source, .offset = offset, .row_pixels = row / 4, .width = w, .height = h, .scale = s, .x = x, .y = y,
        .arrow = rows, .arrow_x = x + (int)(px * (w - 1) / (width > 1 ? width - 1 : 1)) * s,
        .arrow_y = y + (int)(py * (h - 1) / (height > 1 ? height - 1 : 1)) * s, .cell = cell};
    return 1;
}

static void *pace_main(void *arg)
{
    uint32_t submits = ctl->frame_submits, id = ctl->frame_id;
    uint64_t named = 0;
    unsigned long had = 0;
    (void)arg;
    for (;; usleep(100)) {
        uint32_t s = ctl->frame_submits, seq = __atomic_load_n(&ctl->frame_seq, __ATOMIC_ACQUIRE), i = ctl->frame_id;
        uint64_t now = now_us();
        pthread_mutex_lock(&pace_lock);
        pace.swaps += s - submits;
        submits = s;
        if (!(seq & 1) && i != id) {
            uint64_t gap = now - named;
            pace.frames++;
            if (now - last_report < 50000 || last_report > now) {
                pace.moving++;
                pace.without += positions == had;
            }
            had = positions;
            if (named && gap < 500000) {   /* longer: nothing moved on the screen */
                pace.late += gap > GAP_US;
                if (gap > pace.longest)
                    pace.longest = gap;
            }
            id = i;
            named = now;
        }
        pthread_mutex_unlock(&pace_lock);
    }
    return NULL;
}

/* What tells one frame named from another: its surface, as WindowServer draws into another one each time. The name alone does
 * not: XnuDisplay names the frame on screen again on ticks without one. Nor do the swaps: the pointer's are among them. */
struct named { uint32_t seq, id; };

static struct named named_now(void)
{
    struct named n = {.seq = __atomic_load_n(&ctl->frame_seq, __ATOMIC_ACQUIRE)};
    n.id = ctl->frame_id;
    return n;
}

static int is_new(struct named n, struct named shown)
{
    return !(n.seq & 1) && n.id != shown.id;
}

/* The frame just shown, for track_say. */
static void track_shown(const struct vkp_view *v, int fresh, uint64_t now)
{
    if (!tracking || tracked == TRACK_FRAMES || !v->width)
        return;
    struct track *t = &track[tracked++];
    int x = (int)px - TRACK_SIDE, right = v->width - 2 * TRACK_SIDE;
    t->fresh = fresh;
    t->slow = now > glide_end - GLIDE_US / 2;
    t->turned = (int)((now - glide_turn) / 1000);
    t->x = x < 0 ? 0 : x > right ? right : x;
    for (int r = 0; r < TRACK_ROWS; r++) {
        int y = (int)py + 8 + r * 37, bottom = (int)v->height - 1;
        const uint8_t *row = (const uint8_t *)surfaces[v->source].map + v->offset + (size_t)(y < bottom ? y : bottom) * v->row_pixels * 4;
        for (int c = 0; c < 2 * TRACK_SIDE; c++)   /* green, of BGRA */
            t->green[r][c] = row[(t->x + c) * 4 + 1];
    }
}

static void *present_main(void *arg)
{
    static const char *rows[ARROW_H + 1];
    /* --stats: microseconds in the window, by where they went */
    uint64_t since = 0, last = 0, longest = 0, t_image = 0, t_hold = 0, t_wait = 0, t_copy = 0, t_present = 0;
    unsigned long shown = 0, again = 0;   /* again: no new frame came in time, the one before was shown */
    struct named last_named = {0};
    uint64_t last_new = 0;
    (void)arg;
    for (int i = 0; i < ARROW_H; i++)
        rows[i] = arrow[i];
    for (;;) {
        if (__atomic_load_n(&gpu_wanted, __ATOMIC_ACQUIRE)) {
            usleep(1000);
            continue;
        }
        pthread_mutex_lock(&gpu_lock);
        if (!gpu_on) {
            pthread_mutex_unlock(&gpu_lock);
            usleep(10000);
            continue;
        }
        struct vkp_view v = {0};
        uint64_t t0 = now_us();
        if (stats_reset) {
            stats_reset = 0;
            since = t0;
            last = longest = t_image = t_hold = t_wait = t_copy = t_present = shown = 0;
            vkp_present_us = vkp_fence_us = again = 0;
            pthread_mutex_lock(&pace_lock);
            memset(&pace, 0, sizeof pace);
            pthread_mutex_unlock(&pace_lock);
        }
        vkp_frame_begin();
        uint64_t t1 = now_us(), copying = 0;
        /* The frame named, as it is: XnuDisplay names a surface once its frame is finished, and the Metal layer changes a
         * framebuffer's pages in one copy at the end of a later frame, which comes after a newer one is named. Waiting
         * until no swap was under way as well (frame_submits == frame_serial) missed the vertical sync, as at 120 frames
         * a second one nearly always is. The framebuffer dump is drawn over where it is: that one is copied again when it
         * changed meanwhile, and after 12 ms shown as it is. */
        /* The image came at a vertical sync, and the one drawn now is shown a sync or two later. macOS's frames come at a
         * rate of its own: one that is late by less than HOLD_US is waited for, where taking the last one again showed
         * that twice and then dropped one of the two that came in the next frame's time. Not on a still screen. */
        struct named n;
        while (t1 - last_new < 100000 && !is_new(named_now(), last_named) && now_us() - t1 < HOLD_US)
            usleep(100);
        uint64_t t_held = now_us();
        for (int tries = 0;; tries++) {
            int final = tries >= 40;
            n = named_now();
            if (!final && (n.seq & 1)) {
                waits++;
                usleep(300);
                continue;
            }
            if (!frame_view(&v, n.seq, rows) && !final)
                continue;
            uint64_t c = now_us();
            vkp_frame_copy(&v);
            copying += now_us() - c;
            if (final)
                forced++;
            if (final || v.source || __atomic_load_n(&ctl->frame_seq, __ATOMIC_ACQUIRE) == n.seq)
                break;
            recopies++;
        }
        int fresh = is_new(n, last_named);
        if (fresh) {
            last_new = t1;
            __atomic_store_n(&last_change, t1, __ATOMIC_RELAXED);
        }
        last_named = n;
        uint64_t t2 = now_us();
        vkp_frame_end(&v);
        track_shown(&v, fresh, t1);
        ctl->present_beat = ctl->present_beat + 1;
        frames++;
        if (stats_s) {
            uint64_t t3 = now_us();
            t_image += t1 - t0;
            t_copy += copying;
            t_hold += t_held - t1;
            t_wait += t2 - t_held - copying;
            t_present += t3 - t2;
            if (last && t3 - last > longest)
                longest = t3 - last;
            last = t3;
            shown++;
            again += !fresh;
            if (t3 - since >= (uint64_t)stats_s * 1000000) {
                double secs = (t3 - since) / 1e6, count = shown;
                pthread_mutex_lock(&pace_lock);
                fprintf(stderr, "xnu-vt: %.1f s: %lu frames shown (%.1f/s), %lu of them again, %.1f ms the longest between two; macOS: %lu frames "
                        "(%.1f/s), %lu more than %.1f ms after the last, %.1f ms the longest, %lu swaps with the pointer's; a frame's ms: %.2f for an image, %.2f held for a new one, %.2f waiting for its name, "
                        "%.2f copying, %.2f presenting (%.2f in vkQueuePresentKHR, %.2f waiting for the arrow's pass); the pointer: %lu reports, %.1f ms apart (%.1f at most), %lu positions sent; "
                        "%lu frames of macOS's while it moved, %lu of them with no new position\n",
                        secs, shown, count / secs, again, longest / 1e3, pace.frames, pace.frames / secs, pace.late,
                        GAP_US / 1e3, pace.longest / 1e3, pace.swaps, t_image / count / 1e3, t_hold / count / 1e3,
                        t_wait / count / 1e3, t_copy / count / 1e3, t_present / count / 1e3, vkp_present_us / count / 1e3, vkp_fence_us / count / 1e3,
                        pace.reports, pace.gaps ? pace.apart / 1e3 / pace.gaps : 0, pace.most_apart / 1e3, pace.sent, pace.moving, pace.without);
                pthread_mutex_unlock(&pace_lock);
                stats_reset = 1;
            }
        }
        pthread_mutex_unlock(&gpu_lock);
    }
    return NULL;
}

/* The rows that differ from the screen's, or that the arrow left or entered, scaled into the dumb buffer and flushed. */
static void draw(void)
{
    int w, h;
    for (int tries = 0;; tries++) {
        uint64_t before = __atomic_load_n(&tail->seq, __ATOMIC_ACQUIRE);
        w = tail->width;
        h = tail->height;
        if (w > 0 && h > 0 && (size_t)w * h * 4 <= room) {
            memcpy(frame, src, (size_t)w * h * 4);
            if (!(before & 1) && before == __atomic_load_n(&tail->seq, __ATOMIC_ACQUIRE))
                break;
        }
        if (tries == 100)
            return;
    }
    if (w != width || h != height)
        resize(w, h);
    if (!scale)
        return;
    static int ax = -1, ay = -1;
    int cx = (int)px, cy = (int)py, moved = cx != ax || cy != ay;
    int first = -1, last = -1, arrow_rows = (ARROW_H * cell + scale - 1) / scale;
    size_t row = (size_t)width * 4;
    for (int y = 0; y < height; y++)
        if (full || (moved && ((y >= ay && y < ay + arrow_rows) || (y >= cy && y < cy + arrow_rows))) ||
            memcmp(frame + y * row, prev + y * row, row)) {
            if (first < 0)
                first = y;
            last = y;
        }
    if (first < 0)
        return;
    for (int y = first; y <= last; y++) {
        const uint32_t *s = (const uint32_t *)(frame + y * row);
        uint32_t *d = (uint32_t *)(dst + (size_t)(off_y + y * scale) * pitch) + off_x;
        for (int x = 0; x < width; x++)
            for (uint32_t k = 0; k < scale; k++)
                *d++ = s[x];
        for (uint32_t k = 1; k < scale; k++)
            memcpy(dst + (size_t)(off_y + y * scale + k) * pitch + off_x * 4, dst + (size_t)(off_y + y * scale) * pitch + off_x * 4, row * scale);
    }
    memcpy(prev + first * row, frame + first * row, (last - first + 1) * row);
    if (cy <= last && cy + arrow_rows > first)
        draw_arrow(cx, cy);
    ax = cx;
    ay = cy;
    drmModeClip clip = {off_x, off_y + first * scale, off_x + width * scale, off_y + (last + 1) * scale};
    if (full)
        clip = (drmModeClip){0, 0, mode_w, mode_h};
    int r = drmModeDirtyFB(drm, fb_id, &clip, 1);
    if (r && r != -ENOSYS)   /* a driver that scans the buffer out itself has nothing to flush */
        die("drmModeDirtyFB: %s", strerror(-r));
    full = 0;
    frames++;
}

static void acquire(void)
{
    if (drmSetMaster(drm))
        die("drmSetMaster: %s", strerror(errno));
    if (gpu) {
        gpu_hold();
        vkp_acquire();
        gpu_on = 1;
        stats_reset = 1;
        pthread_mutex_unlock(&gpu_lock);
    } else if (drmModeSetCrtc(drm, crtc_id, fb_id, 0, 0, &conn_id, 1, &mode))
        die("drmModeSetCrtc: %s", strerror(errno));
    active = full = 1;
    grab_devices(1);
    open_devices();
    memset(dst, 0, dst_size);
    if (ask) {
        char text[32];
        int n = !strncmp(ask, "native", 6) ? snprintf(text, sizeof text, "%ux%u%s", mode_w, mode_h, ask + 6) : snprintf(text, sizeof text, "%s", ask);
        int fd = open("/sys/module/xnu/parameters/fb_mode", O_WRONLY | O_CLOEXEC);
        if (fd < 0 || write(fd, text, n) != n)
            die("fb_mode %s: %s", text, strerror(errno));
        close(fd);
    }
    fprintf(stderr, "xnu-vt: on the VT: %ux%u, %d input devices%s%s\n", mode_w, mode_h, ndev, ask ? ", asked for " : "", ask ? ask : "");
}

static void release(void)
{
    if (glide_end && gpu) {
        gpu_hold();
        tracking = 0;
        pthread_mutex_unlock(&gpu_lock);
    }
    glide_end = 0;
    way.on = scroll.on = 0;
    path_timer(0);
    release_keys();
    grab_devices(0);
    if (gpu) {
        gpu_hold();
        vkp_release();
        gpu_on = 0;
        pthread_mutex_unlock(&gpu_lock);
    }
    if (drmDropMaster(drm))
        die("drmDropMaster: %s", strerror(errno));
    active = 0;
    fprintf(stderr, "xnu-vt: left the VT: %lu frames drawn, %lu input records\n", frames, records);
    if (gpu)
        fprintf(stderr, "xnu-vt: %lu surfaces imported, %lu waits for a frame, %lu copies made again, %lu frames shown as they were\n",
                imported, waits, recopies, forced);
}

static void setup_drm(const char *card)
{
    drm = open(card, O_RDWR | O_CLOEXEC);
    if (drm < 0)
        die("%s: %s", card, strerror(errno));
    drmDropMaster(drm);   /* the first opener is made master; it is taken on the VT */
    drmModeRes *res = drmModeGetResources(drm);
    if (!res)
        die("%s: no KMS resources", card);
    drmModeConnector *conn = NULL;
    for (int i = 0; i < res->count_connectors && !conn; i++) {
        drmModeConnector *c = drmModeGetConnector(drm, res->connectors[i]);
        if (c && c->connection == DRM_MODE_CONNECTED && c->count_modes)
            conn = c;
        else if (c)
            drmModeFreeConnector(c);
    }
    if (!conn)
        die("%s: no connected output", card);
    conn_id = conn->connector_id;
    mode = conn->modes[0];
    for (int i = 0; i < conn->count_modes; i++)
        if (conn->modes[i].type & DRM_MODE_TYPE_PREFERRED)
            mode = conn->modes[i];
    mode_w = mode.hdisplay;
    mode_h = mode.vdisplay;
    for (int i = 0; i < conn->count_encoders && !crtc_id; i++) {
        drmModeEncoder *enc = drmModeGetEncoder(drm, conn->encoders[i]);
        for (int c = 0; enc && c < res->count_crtcs && !crtc_id; c++)
            if (enc->possible_crtcs & (1u << c))
                crtc_id = res->crtcs[c];
        drmModeFreeEncoder(enc);
    }
    if (!crtc_id)
        die("%s: no CRTC for the output", card);
    cell = mode_w / 1280 ? mode_w / 1280 : 1;
    struct drm_mode_create_dumb create = {.width = mode_w, .height = mode_h, .bpp = 32};
    if (drmIoctl(drm, DRM_IOCTL_MODE_CREATE_DUMB, &create))
        die("dumb buffer: %s", strerror(errno));
    pitch = create.pitch;
    if (drmModeAddFB(drm, mode_w, mode_h, 24, 32, pitch, create.handle, &fb_id))
        die("drmModeAddFB: %s", strerror(errno));
    struct drm_mode_map_dumb map = {.handle = create.handle};
    if (drmIoctl(drm, DRM_IOCTL_MODE_MAP_DUMB, &map))
        die("dumb buffer map: %s", strerror(errno));
    dst = mmap(NULL, create.size, PROT_READ | PROT_WRITE, MAP_SHARED, drm, map.offset);
    if (dst == MAP_FAILED)
        die("dumb buffer mmap: %s", strerror(errno));
    dst_size = create.size;
    drmModeFreeConnector(conn);
    drmModeFreeResources(res);
}

static void leave_tty(void)
{
    if (tty < 0)
        return;
    struct vt_mode automatic = {.mode = VT_AUTO};
    ioctl(tty, VT_SETMODE, &automatic);
    ioctl(tty, KDSKBMODE, old_kbmode);
    ioctl(tty, KDSETMODE, KD_TEXT);
}

int main(int argc, char **argv)
{
    const char *ttypath = NULL, *fbpath = "/dev/shm/xnu-fb.raw", *inpath = "/var/tmp/xnu-input", *card = "/dev/dri/card0";
    const char *output = "kms";
    /* blocked before any thread is made: the VT's signals are read from a descriptor */
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGUSR1); sigaddset(&mask, SIGUSR2); sigaddset(&mask, SIGTERM); sigaddset(&mask, SIGINT);
    sigprocmask(SIG_BLOCK, &mask, NULL);
    int fps = 60;
    for (int i = 1; i < argc; i += 2) {
        if (i + 1 >= argc)
            die("%s: needs a value", argv[i]);
        if (!strcmp(argv[i], "--tty")) ttypath = argv[i + 1];
        else if (!strcmp(argv[i], "--fb")) fbpath = argv[i + 1];
        else if (!strcmp(argv[i], "--input")) inpath = argv[i + 1];
        else if (!strcmp(argv[i], "--card")) card = argv[i + 1];
        else if (!strcmp(argv[i], "--fps")) fps = atoi(argv[i + 1]);
        else if (!strcmp(argv[i], "--mode")) ask = argv[i + 1];
        else if (!strcmp(argv[i], "--output")) output = argv[i + 1];
        else if (!strcmp(argv[i], "--stats")) stats_s = atoi(argv[i + 1]);
        else die("unknown option %s", argv[i]);
    }
    if (!ttypath || sscanf(ttypath, "/dev/tty%d", &vt_num) != 1 || vt_num < 1)
        die("--tty /dev/tty<n>");
    if (fps < 1 || fps > 240)
        die("--fps 1..240");

    if (strcmp(output, "kms") && strcmp(output, "gpu"))
        die("--output kms|gpu");
    if (!strcmp(output, "gpu")) {
        struct range all = {0, FB_CTL_SIZE};
        FILE *f = fopen("/sys/module/xnu/parameters/fb_pa", "r");
        if (!f || fscanf(f, "%llu", (unsigned long long *)&all.pa) != 1 || !all.pa)
            die("xnu.ko's fb_pa: is the hosted system up, with a display?");
        fclose(f);
        fb_pa = all.pa;
        ctl = foreign(&all, 1, all.len);
        if (ctl->magic != FB_CTL_MAGIC || !ctl->max_width || !ctl->max_height)
            die("%#llx is not the hosted display's memory", (unsigned long long)all.pa);
        room = ((size_t)ctl->max_width * ctl->max_height * 4 + 0x3fff) & ~(size_t)0x3fff;
        munmap((void *)ctl, FB_CTL_SIZE);
        all.len = FB_CTL_SIZE + room;
        ctl = foreign(&all, 1, all.len);
        surfaces[0].map = (void *)ctl;
        surfaces[0].len = all.len;
        gpu = 1;
    } else {
        int fb = open(fbpath, O_RDONLY | O_CLOEXEC);
        struct stat st;
        if (fb < 0 || fstat(fb, &st))
            die("%s: %s", fbpath, strerror(errno));
        if ((size_t)st.st_size <= sizeof *tail)
            die("%s: %lld bytes: is the hosted system up, with xnu.ko fb_dump=%s?", fbpath, (long long)st.st_size, fbpath);
        room = st.st_size - sizeof *tail;
        src = mmap(NULL, st.st_size, PROT_READ, MAP_SHARED, fb, 0);
        if (src == MAP_FAILED)
            die("%s: mmap: %s", fbpath, strerror(errno));
        tail = (const struct fb_tail *)(src + room);
        if (!(prev = calloc(1, room)) || !(frame = malloc(room)))
            die("out of memory");
    }
    input = open(inpath, O_WRONLY | O_APPEND | O_CLOEXEC);
    if (input < 0)
        die("%s: %s", inpath, strerror(errno));
    path_fd = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC | TFD_NONBLOCK);
    if (path_fd < 0)
        die("timerfd: %s", strerror(errno));
    setup_drm(card);
    if (gpu) {
        pthread_t thread;
        vkp_init(drm, conn_id, mode_w, mode_h, (uint32_t)((uint64_t)mode.clock * 1000000 / ((uint64_t)mode.htotal * mode.vtotal)));
        struct range all = {fb_pa, FB_CTL_SIZE + room};
        surfaces[0].dmabuf = foreign_dmabuf(&all, 1);
        vkp_source(0, (void *)ctl, surfaces[0].dmabuf, FB_CTL_SIZE + room);
        if (pthread_create(&thread, NULL, present_main, NULL))
            die("no presenting thread");
        if (stats_s && pthread_create(&thread, NULL, pace_main, NULL))
            die("no thread for --stats");
    }

    tty = open(ttypath, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (tty < 0)
        die("%s: %s", ttypath, strerror(errno));
    int sfd = signalfd(-1, &mask, SFD_CLOEXEC);
    struct vt_mode process = {.mode = VT_PROCESS, .relsig = SIGUSR1, .acqsig = SIGUSR2};
    if (ioctl(tty, KDGKBMODE, &old_kbmode) || ioctl(tty, KDSETMODE, KD_GRAPHICS) || ioctl(tty, KDSKBMODE, K_OFF) ||
        ioctl(tty, VT_SETMODE, &process))
        die("%s: taking the VT: %s", ttypath, strerror(errno));
    atexit(leave_tty);
    atexit(clocks_down);
    struct vt_stat state;
    if (ioctl(tty, VT_GETSTATE, &state))
        die("VT_GETSTATE: %s", strerror(errno));
    /* A device plugged in is a new file there. Not looked for by opening every device again and again: an open and close of one
     * that is not taken (a MacBook has several) can last, and the pointer stands still meanwhile. */
    int plugged = inotify_init1(IN_CLOEXEC);
    if (plugged < 0 || inotify_add_watch(plugged, "/dev/input", IN_CREATE) < 0)
        die("inotify, /dev/input: %s", strerror(errno));
    open_devices();   /* while the desktop still has them open (grab_devices) */
    if (state.v_active == vt_num)
        acquire();

    int tfd = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC);
    struct itimerspec tick = {{0, 1000000000 / fps}, {0, 1000000000 / fps}};
    if (fps == 1)
        tick = (struct itimerspec){{1, 0}, {1, 0}};
    timerfd_settime(tfd, 0, &tick, NULL);
    fprintf(stderr, "xnu-vt: VT %d, %s, %s\n", vt_num, card, fbpath);
    for (;;) {
        struct pollfd p[4 + MAX_DEV] = {{sfd, POLLIN, 0}, {tfd, POLLIN, 0}, {path_fd, POLLIN, 0}, {plugged, POLLIN, 0}};
        int n = active ? ndev : 0;   /* the devices stay open between the VT's turns, unread */
        for (int i = 0; i < n; i++)
            p[4 + i] = (struct pollfd){devs[i].fd, POLLIN, 0};
        if (poll(p, 4 + n, -1) < 0) {
            if (errno == EINTR)
                continue;
            die("poll: %s", strerror(errno));
        }
        if (p[0].revents) {
            struct signalfd_siginfo si;
            if (read(sfd, &si, sizeof si) != sizeof si)
                die("signalfd: %s", strerror(errno));
            if (si.ssi_signo == SIGUSR1) {
                if (active)
                    release();
                if (ioctl(tty, VT_RELDISP, 1))
                    die("VT_RELDISP: %s", strerror(errno));
                continue;
            } else if (si.ssi_signo == SIGUSR2) {
                if (ioctl(tty, VT_RELDISP, VT_ACKACQ))
                    die("VT_RELDISP ack: %s", strerror(errno));
                if (!active)
                    acquire();
                continue;
            } else {
                if (active)
                    release();
                return 0;
            }
        }
        int gone = 0;
        for (int i = 0; i < n && active; i++)
            if (p[4 + i].revents && !read_device(&devs[i])) {
                close(devs[i].fd);
                devs[i].fd = -1;
                gone = 1;
            }
        if (gone && active) {
            int kept = 0;
            for (int i = 0; i < ndev; i++)
                if (devs[i].fd >= 0)
                    devs[kept++] = devs[i];
            ndev = kept;
            nout = 0;
            release_keys();
        }
        if (p[3].revents) {   /* plugged in; while the VT is not the active one, acquire opens it */
            char events[4096];
            if (read(plugged, events, sizeof events) < 0)
                die("inotify: %s", strerror(errno));
            if (active)
                open_devices();
        }
        if (p[2].revents) {   /* after the devices: with their last report */
            uint64_t ticks;
            if (read(path_fd, &ticks, sizeof ticks) == sizeof ticks && active) {   /* (not read: stopped meanwhile) */
                path_tick();
                flush_input();
            }
        }
        if (p[1].revents) {
            uint64_t ticks;
            if (read(tfd, &ticks, sizeof ticks) != sizeof ticks)
                die("timerfd: %s", strerror(errno));
            if (gpu)
                clocks(active && now_us() - __atomic_load_n(&last_change, __ATOMIC_RELAXED) < CLOCKS_US);
            if (active && gpu) {
                int w = ctl->width, h = ctl->height;
                if (w > 0 && h > 0 && (size_t)w * h * 4 <= room && (w != width || h != height)) {
                    gpu_hold();
                    resize(w, h);
                    pthread_mutex_unlock(&gpu_lock);
                }
            } else if (active)
                draw();
        }
    }
}
