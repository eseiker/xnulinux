// SPDX-License-Identifier: GPL-2.0-only
// Run by the GNOME Shell under test (tests/gnome/run.py, --automation-script): swipes from one workspace to the next
// through the hosted macOS's desktops, as the Shell's touchpad gesture says them, and where each one went.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as Scripting from 'resource:///org/gnome/shell/ui/scripting.js';

export const METRICS = {};

const LOG = GLib.getenv('SPACES_LOG');	// what the stand-in for macOS was told, a line each
let failed = 0;

function check(what, ok, more = '') {
    print(`${ok ? 'ok   ' : 'FAIL '} ${what}${ok ? '' : `: ${more}`}`);
    failed += !ok;
}

function told() {
    const [, bytes] = GLib.file_get_contents(LOG);
    const lines = new TextDecoder().decode(bytes).split('\n').filter(l => l && l !== 'hello');
    GLib.file_set_contents(LOG, '');
    return lines;
}

async function until(what, condition) {
    for (let i = 0; i < 100; i++) {
        if (condition())
            return;
        await Scripting.sleep(100);
    }
    throw new Error(`${what}: not within 10 seconds`);
}

const active = () => global.workspace_manager.get_active_workspace_index();

// A swipe of so many of a touchpad's units (400: one workspace), in 10 steps
async function swipe(units) {
    const gesture = Main.wm._workspaceAnimation._swipeTracker._touchpadGesture;
    let time = global.get_current_time() || 1000;
    gesture.emit('begin', time, 640, 360);
    for (let i = 0; i < 10; i++) {
        time += 16;
        gesture.emit('update', time, units / 10, 400);
        await Scripting.sleep(16);
    }
    gesture.emit('end', time, 400);
    await Scripting.sleep(700);
}

async function test() {
    const {workspace_manager: workspaces} = global;
    Main.overview.hide();
    await until('the overview hides', () => !Main.overview.visible && !Main.overview.animationInProgress);
    await until('the window of xnu-view.py', () => global.get_window_actors().some(a => a.meta_window.get_wm_class() === 'org.xnulinux.view'));
    const window = global.get_window_actors().map(a => a.meta_window).find(w => w.get_wm_class() === 'org.xnulinux.view');
    while (workspaces.n_workspaces < 3)
        workspaces.append_new_workspace(false, global.get_current_time());
    window.change_workspace_by_index(1, false);
    workspaces.get_workspace_by_index(1).activate_with_focus(window, global.get_current_time());
    await until('the window full screen, with the keyboard', () => global.display.focus_window === window && window.is_fullscreen());
    await Scripting.sleep(500);
    told();

    let lines;
    const at = GLib.getenv('SPACES_STATE');	// where the stand-in's INDEX COUNT is read from
    const say = async text => {
        GLib.file_set_contents(at, text);
        await Scripting.sleep(500);
    };

    await say('0 2');
    await swipe(300);
    lines = told();
    check('on to the next desktop: macOS is told a swipe', lines[0] === 'begin' && lines[1]?.startsWith('move 0.'), lines);
    check('... which goes to the next one', /^end 1 \d/.test(lines.at(-1)), lines.at(-1));
    check('... and the workspace stays', active() === 1, active());

    await say('1 2');
    await swipe(40);
    lines = told();
    check('past the last desktop, slowly and not far: nothing for macOS', lines.length === 0, lines);
    check('... and the workspace stays', active() === 1, active());
    await swipe(-300);
    lines = told();
    check('back from the last desktop: macOS is told', /^end -1 -\d/.test(lines.at(-1)), lines);
    check('... and the workspace stays', active() === 1, active());

    await swipe(300);
    lines = told();
    check('on from the last desktop: nothing for macOS', lines.length === 0, lines);
    check('... and the next workspace', active() === 2, active());
    await swipe(-300);
    check('back into macOS', active() === 1 && told().length === 0, active());
    await until('the window has the keyboard again', () => global.display.focus_window === window);

    await say('0 2');
    await swipe(-300);
    check('back from the first desktop: the workspace before', active() === 0 && told().length === 0, active());
    await swipe(300);
    await until('the window has the keyboard again', () => global.display.focus_window === window);

    await say('1 3');
    await swipe(300);
    check('between two desktops: macOS, onwards', /^end 1 /.test(told().at(-1)) && active() === 1);
    await swipe(-300);
    check('... and backwards', /^end -1 /.test(told().at(-1)) && active() === 1);

    await say('gone');
    await swipe(300);
    check('without xnu-spaces: the Shell\'s swipe', active() === 2 && told().length === 0, active());
    await swipe(-300);
    await say('0 2');

    window.unmake_fullscreen();
    await until('the window not full screen', () => !window.is_fullscreen());
    await swipe(300);
    check('not full screen: the Shell\'s swipe', active() === 2 && told().length === 0, active());
    await swipe(-300);
    window.make_fullscreen();
    await until('full screen again', () => window.is_fullscreen() && global.display.focus_window === window);

    Main.extensionManager.disableExtension('spaces@xnulinux.org');
    await Scripting.sleep(500);
    await swipe(300);
    check('the extension off: the Shell\'s swipe', active() === 2 && told().length === 0, active());
}

export async function run() {
    try {
        await test();
    } catch (e) {
        check('the test runs to its end', false, `${e}\n${e.stack}`);
    }
    print(failed ? `${failed} checks failed` : 'all checks passed');
    Gio.File.new_for_path(GLib.getenv('SPACES_RESULT')).replace_contents(`${failed}`, null, false, 0, null);
    await new Promise(() => {});	// run.py ends the Shell: by itself it may hang on its way out
}
