// SPDX-License-Identifier: APSL-2.0
// XnuBalloon: the hosted system's memory, grown and lent back: the host hands it over page by page, and has what the
// system does not need.
//
// Once a second it asks the host how much it wants lent (linux64_balloon, LINUX64_BALLOON_TARGET: xnu.ko's balloon_mb),
// telling it what the system has spare (spare(): xnu.ko's balloon_spare_mb, for the host to size the balloon by),
// and moves towards it by at most kStep a second: to lend, it wires a chunk of the system's memory (kChunk, in one
// physical run where the system has one, else in whatever runs it gets) and lends each run (LINUX64_BALLOON_GIVE); to
// take back, the host gives the runs of the last chunk lent back (LINUX64_BALLOON_TAKE, zeroed) and the chunk is freed. A
// chunk with something in it that the host cannot move now waits behind the others.
// The pages the host had not handed over when the system started (it could not spare them, or the target was to have them)
// are lent from the first moment: they are taken when no chunk is left (linux64_mem_grow), and once handed over they are
// memory like the rest. The host may have pages there that it can never give up: a round that gets nothing rests kRest seconds.
// The chunks' memory is not touched while it is lent: the system sees it as wired. A host that takes no memory (a carve-out,
// which is no memory of Linux's) or could not give a chunk back answers -EOPNOTSUPP, and the driver lends nothing after that.
//
// The system's own need comes first, whatever the host asks: while its memory pressure (the kernel's own level, the one
// Activity Monitor shows) is above normal it takes chunks back, and it lends only while the pressure is normal and kQuiet
// seconds have passed since it last took memory back for its need (so that lending does not undo at once what the need
// took).
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <kern/thread.h>
#include <mach/kmod.h>

extern "C" long linux64_balloon(uint64_t op, uint64_t pa, uint64_t len);
extern "C" uint64_t linux64_mem_absent(void);	// osfmk/vm/vm_resident.c: the bytes never handed over so far
extern "C" int64_t linux64_mem_grow(void);	// a piece of them, 32 MiB at most: its bytes, a negative errno, or 0 at the end of a round
// The kernel's own measures (osfmk/vm/vm_resident.c; bsd/kern/kern_memorystatus_notify.c, a vm_pressure_level_t)
extern "C" unsigned int vm_page_free_count, vm_page_inactive_count, vm_page_speculative_count;
extern "C" int memorystatus_vm_pressure_level;

namespace {
enum : uint64_t { kTarget = 0, kGive = 1, kTake = 2 };	// linux64/linux64_abi.h's enum linux64_balloon_op
enum : int64_t { kEINVAL = 22, kEOPNOTSUPP = 95, kEBUSY = 16, kENXIO = 6 };	// Linux's errno values
constexpr uint64_t kChunk = 2ULL << 20;		// what is wired and lent at a time
constexpr uint64_t kStep = 256ULL << 20;	// at most this much lent or taken back a second
constexpr unsigned kQuiet = 30;			// seconds without lending after the system took memory back for itself
constexpr unsigned kMisses = 16;		// chunks the host is asked for in vain in a second
constexpr unsigned kRest = 30;			// seconds without asking for pages of which the host just gave none up
enum : int { kPressureNormal = 0 };		// bsd/sys/event_private.h's kVMPressureNormal

// The system's pages that hold no process's live memory: what lending a chunk takes from first
uint64_t spare() { return ((uint64_t)vm_page_free_count + vm_page_inactive_count + vm_page_speculative_count) * page_size; }

// A chunk lent: its memory, and its runs (in getPhysicalSegment's order) the host has: from the taken-th to the lent-th.
struct Chunk {
	Chunk *next;
	IOBufferMemoryDescriptor *md;
	uint32_t taken, lent;
};
}

class XnuBalloon : public IOService {
	OSDeclareDefaultStructors(XnuBalloon)
public:
	bool start(IOService *provider) override;
private:
	static void run(void *self, wait_result_t);
	bool lend();				// one chunk more; false when nothing was lent
	bool takeBack();			// the first chunk back; false when it is not all back yet, and the last one then
	bool grow();				// a piece never handed over so far; false when there is none to ask for now
	bool more();				// either
	uint64_t lent() { return fLent + linux64_mem_absent(); }
	long runs(Chunk *c, uint64_t op);
	Chunk *fChunks = nullptr;		// the last lent first, those the host could not give back last
	uint64_t fLent = 0;			// the chunks' memory
	uint64_t fMoved = 0;			// lent and taken back this second
	uint64_t fRound = 0;			// what this round of grow() has got
	unsigned fQuiet = 0;			// seconds left without lending
	unsigned fRest = 0;			// seconds left without grow()
	unsigned fMisses = 0;			// chunks that did not come back this second
	bool fOff = false;
};

OSDefineMetaClassAndStructors(XnuBalloon, IOService)

bool XnuBalloon::start(IOService *provider)
{
	if (!IOService::start(provider)) return false;
	long target = linux64_balloon(kTarget, spare(), 0);
	if (target == -kENXIO) { IOLog("XnuBalloon: not on a host that borrows memory\n"); return false; }
	thread_t thread;
	if (kernel_thread_start(run, this, &thread) != KERN_SUCCESS) return false;
	thread_deallocate(thread);
	registerService();
	IOLog("XnuBalloon: lends the host what it asks for (now %ld MiB) while the memory pressure is normal, %llu MiB a "
	    "second at most; %llu MiB of the memory are not handed over yet\n", target >> 20, kStep >> 20, linux64_mem_absent() >> 20);
	return true;
}

// The chunk's runs not lent yet lent (kGive), or its lent runs back (kTake); the first error of the host's, or 0.
long XnuBalloon::runs(Chunk *c, uint64_t op)
{
	IOByteCount off = 0;
	uint32_t from = op == kGive ? c->lent : c->taken, to = op == kGive ? 0xffffffffu : c->lent;
	for (uint32_t i = 0; off < c->md->getLength() && i < to; i++) {
		IOByteCount len = 0;
		addr64_t pa = c->md->getPhysicalSegment(off, &len, kIOMemoryMapperNone);
		if (!pa || !len) return -kEINVAL;
		if (len > c->md->getLength() - off) len = c->md->getLength() - off;
		if (i >= from) {
			long err = linux64_balloon(op, pa, len);
			if (err) return err;
			if (op == kGive) c->lent = i + 1;
			else c->taken = i + 1;
		}
		off += len;
	}
	return 0;
}

bool XnuBalloon::lend()
{
	IOOptionBits contiguous = kIODirectionInOut;	// (the two flags are of different enums: one at a time)
	contiguous |= kIOMemoryPhysicallyContiguous;
	IOBufferMemoryDescriptor *md = IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task, contiguous, kChunk, kChunk);
	if (!md) md = IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task, kIODirectionInOut, kChunk, page_size);
	if (!md) return false;		// the system has none to spare now
	Chunk *c = IONew(Chunk, 1);
	if (!c) { md->release(); return false; }
	*c = Chunk{nullptr, md, 0, 0};
	long err = runs(c, kGive);
	if (err) {
		if (err == -kEOPNOTSUPP) {
			IOLog("XnuBalloon: the host can take no memory (a carve-out, or a Linux without movablecore=): lending nothing\n");
			fOff = true;
		} else if (err != -kEBUSY)
			IOLog("XnuBalloon: the host refused a run of a chunk lent: %ld\n", err);
		long back = runs(c, kTake);
		if (back) {	// lent runs the host will not give back now: kept as a chunk, taken back with the others
			IOLog("XnuBalloon: %u runs of a refused chunk not back (%ld)\n", c->lent - c->taken, back);
			c->next = fChunks; fChunks = c; fLent += kChunk;
			return false;
		}
		md->release(); IODelete(c, Chunk, 1);
		return false;
	}
	c->next = fChunks; fChunks = c; fLent += kChunk;
	return true;
}

bool XnuBalloon::takeBack()
{
	Chunk *c = fChunks;
	long err = runs(c, kTake);
	if (err) {
		if (err != -kEBUSY) IOLog("XnuBalloon: the host did not give a run back: %ld\n", err);
		Chunk **end = &c->next;
		while (*end) end = &(*end)->next;
		*end = c; fChunks = c->next; c->next = nullptr;
		return false;
	}
	fChunks = c->next; fLent -= kChunk;
	c->md->release(); IODelete(c, Chunk, 1);
	return true;
}

bool XnuBalloon::grow()
{
	if (fRest || !linux64_mem_absent()) return false;
	int64_t got = linux64_mem_grow();
	if (got > 0) {
		fRound += got;
		fMoved += got;
	}
	else if (got == 0) {
		if (!fRound) fRest = kRest;
		fRound = 0;
		return false;
	} else if (got != -kEBUSY) {
		IOLog("XnuBalloon: the host did not hand memory over: %lld\n", got);
		fRest = kRest;
		return false;
	}
	return true;			// (a piece refused: the next one)
}

bool XnuBalloon::more()
{
	for (; fChunks && fMisses < kMisses; fMisses++)
		if (takeBack()) return true;
	return grow();
}

void XnuBalloon::run(void *self, wait_result_t)
{
	XnuBalloon *b = static_cast<XnuBalloon *>(self);
	bool needed = false;			// the last second took memory back for the system's own need
	for (;;) {
		IOSleep(1000);
		if (b->fQuiet) b->fQuiet--;
		if (b->fRest) b->fRest--;
		b->fMisses = 0;
		long target = linux64_balloon(kTarget, spare(), 0);
		if (target < 0) continue;
		for (b->fMoved = 0; b->fMoved < kStep; b->fMoved += kChunk) {
			bool need = memorystatus_vm_pressure_level != kPressureNormal;
			if (!need) needed = false;
			uint64_t lent = b->lent();
			if (need && lent) {
				if (!needed) IOLog("XnuBalloon: the system needs its memory (pressure %d, %llu MiB spare): "
				    "taking back from %llu MiB lent\n", memorystatus_vm_pressure_level, spare() >> 20, lent >> 20);
				needed = true; b->fQuiet = kQuiet;
				if (!b->more()) break;
			} else if (!need && !b->fQuiet && lent + kChunk <= (uint64_t)target && !b->fOff) {
				if (!b->lend()) break;
			} else if (lent > (uint64_t)target) {
				if (!b->more()) break;
			} else
				break;
		}
	}
}

extern "C" {
kern_return_t native_kext_start(kmod_info_t *, void *) { return KERN_SUCCESS; }
kern_return_t native_kext_stop(kmod_info_t *, void *) { return KERN_SUCCESS; }
}
