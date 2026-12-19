// SPDX-License-Identifier: APSL-2.0
// XnuBalloon: memory of the hosted system lent to the host while the system does not need it.
//
// Once a second it asks the host how much it wants lent (linux64_balloon, LINUX64_BALLOON_TARGET: xnu.ko's balloon_mb)
// and moves towards it by at most kStep a second: to lend, it wires a chunk of the system's memory (kChunk, in one
// physical run where the system has one, else in whatever runs it gets) and lends each run (LINUX64_BALLOON_GIVE); to
// take back, the host gives the runs of the last chunk lent back (LINUX64_BALLOON_TAKE, zeroed) and the chunk is freed.
// The chunks' memory is not touched while it is lent: the system sees it as wired. A host that cannot take memory back
// (no reservation of fki's) answers -EOPNOTSUPP, and the driver lends nothing after that.
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <kern/thread.h>
#include <mach/kmod.h>

extern "C" long linux64_balloon(uint64_t op, uint64_t pa, uint64_t len);

namespace {
enum : uint64_t { kTarget = 0, kGive = 1, kTake = 2 };	// linux64/linux64_abi.h's enum linux64_balloon_op
enum : int64_t { kEINVAL = 22, kEOPNOTSUPP = 95, kEBUSY = 16, kENXIO = 6 };	// Linux's errno values
constexpr uint64_t kChunk = 2ULL << 20;		// what is wired and lent at a time
constexpr uint64_t kStep = 256ULL << 20;	// at most this much lent or taken back a second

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
	bool takeBack();			// the last chunk back; false when it is not all back yet
	long runs(Chunk *c, uint64_t op);
	Chunk *fChunks = nullptr;		// the last lent first
	uint64_t fLent = 0;
	bool fOff = false;
};

OSDefineMetaClassAndStructors(XnuBalloon, IOService)

bool XnuBalloon::start(IOService *provider)
{
	if (!IOService::start(provider)) return false;
	long target = linux64_balloon(kTarget, 0, 0);
	if (target == -kENXIO) { IOLog("XnuBalloon: not on a host that borrows memory\n"); return false; }
	thread_t thread;
	if (kernel_thread_start(run, this, &thread) != KERN_SUCCESS) return false;
	thread_deallocate(thread);
	registerService();
	IOLog("XnuBalloon: lends the host what it asks for (now %ld MiB), %llu MiB a second at most\n", target >> 20,
	    kStep >> 20);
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
			IOLog("XnuBalloon: the host cannot take memory back (no reservation): lending nothing\n");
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
		return false;		// again next second
	}
	fChunks = c->next; fLent -= kChunk;
	c->md->release(); IODelete(c, Chunk, 1);
	return true;
}

void XnuBalloon::run(void *self, wait_result_t)
{
	XnuBalloon *b = static_cast<XnuBalloon *>(self);
	for (;;) {
		IOSleep(1000);
		long target = linux64_balloon(kTarget, 0, 0);
		if (target < 0) continue;
		for (uint64_t moved = 0; moved < kStep; moved += kChunk) {
			if (b->fLent + kChunk <= (uint64_t)target && !b->fOff) {
				if (!b->lend()) break;
			} else if (b->fLent > (uint64_t)target && b->fChunks) {
				if (!b->takeBack()) break;
			} else
				break;
		}
	}
}

extern "C" {
kern_return_t native_kext_start(kmod_info_t *, void *) { return KERN_SUCCESS; }
kern_return_t native_kext_stop(kmod_info_t *, void *) { return KERN_SUCCESS; }
}
