// follow_couple_test.c — R1 FOLLOW, the coupled speculative follower (the real test).
//
// Session-1/2 finding: a child driven by a SOLO-booted leader's replayed schedule slips,
// because the leader booted against a fictional (counter) child, so its boot cadence/words
// don't match a real coupled boot. The faithful model couples the two cores: each frame
// the follower SPECULATES (predict the leader's schedule = last confirmed frame's), the
// leader runs the SAME frame fed the follower's REAL words (truth), then the follower
// CONFIRMS against the leader's real schedule and ROLLS BACK on a timing-or-value
// mispredict. This is the speculative follower the gate needs. L=0 bring-up first
// (sustained GREEN on strict + rbvar); add lag + adversary only if that holds.
//
// Leader = rollback.c (parent, self-clocks, truth = the follower's recorded words).
// Follower = a child core driven by injected completions, with snapshot/rollback here.
// Build: -DGBA_BRIDGE_TESTS=ON.

#include "../rollback.h"

#include <mgba/core/core.h>
#include <mgba/core/log.h>
#include <mgba/core/serialize.h>
#include <mgba/core/timing.h>
#include <mgba/gba/core.h>
#include <mgba/internal/gba/gba.h>
#include <mgba/internal/gba/io.h>
#include <mgba/internal/gba/sio.h>
#include <mgba-util/vfs.h>

#include <fcntl.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SCREEN_W 240
#define SCREEN_H 160
#define MAXK 64              // transfers/frame cap (rbvar<=4, strict small)
#define RB_FLAGS (SAVESTATE_SAVEDATA | SAVESTATE_RTC)

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)

static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

// --- leader truth: the follower's recorded sent word for global transfer gi ---
#define FWORDS 1u << 20
static uint16_t* g_fword;       // follower's sent word per global gi (filled as it runs)
static uint8_t* g_fwordSet;     // whether g_fword[gi] has been written this frame
static uint16_t truth_follower(void* ctx, uint32_t gi) {
	(void) ctx;
	return g_fwordSet[gi & (FWORDS - 1)] ? g_fword[gi & (FWORDS - 1)] : (uint16_t) (gi & 0xFF);
}
static uint16_t predict_counter(void* ctx, uint32_t gi, uint16_t own) { (void) ctx; (void) own; return gi & 0xFF; }
static void commit_noop(void* ctx, uint32_t f, uint64_t h) { (void) ctx; (void) f; (void) h; }

static struct mCore* make_core(const char* rom, mColor* video) {
	struct mCore* core = GBACoreCreate();
	if (!core || !core->init(core)) return NULL;
	mCoreInitConfig(core, NULL);
	struct VFile* vf = VFileOpen(rom, O_RDONLY);
	if (!vf || !core->loadROM(core, vf)) return NULL;
	core->setVideoBuffer(core, video, SCREEN_W);
	core->reset(core);
	return core;
}
static int core_green(struct mCore* core) {
	uint32_t px = 0x06000000u + (80u * SCREEN_W + 120u) * 2u;
	return core->busRead16(core, px) == 0x03E0;
}
static void snap(struct mCore* core, uint8_t** buf, size_t* cap, size_t* len) {
	struct VFile* vf = VFileMemChunk(NULL, 0);
	mCoreSaveStateNamed(core, vf, RB_FLAGS);
	ssize_t sz = vf->size(vf);
	if ((size_t) sz > *cap) { *buf = realloc(*buf, (size_t) sz); *cap = (size_t) sz; }
	vf->seek(vf, 0, SEEK_SET); vf->read(vf, *buf, (size_t) sz); vf->close(vf);
	*len = (size_t) sz;
}
static void unsnap(struct mCore* core, const uint8_t* buf, size_t len) {
	struct VFile* vf = VFileFromConstMemory(buf, len);
	mCoreLoadStateNamed(core, vf, SAVESTATE_RTC);
	vf->close(vf);
}

// --- follower child core + injection -----------------------------------------
typedef struct {
	struct GBASIODriver sio;
	uint16_t recvWord;
	uint32_t count;
	uint32_t curGi;          // global index of the transfer being completed
} Follower;
#define FO(d) ((Follower*) ((char*) (d) - offsetof(Follower, sio)))

static bool foInit(struct GBASIODriver* d) { (void) d; return true; }
static void foDeinit(struct GBASIODriver* d) { (void) d; }
static void foReset(struct GBASIODriver* d) { (void) d; }
static uint32_t foId(const struct GBASIODriver* d) { (void) d; return 0x316F6C46u; }
static void foSetMode(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; }
static bool foHandles(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; return true; }
static int foConnected(struct GBASIODriver* d) { (void) d; return 1; }
static int foDevId(struct GBASIODriver* d) { (void) d; return 1; }
static uint16_t foWriteSIOCNT(struct GBASIODriver* d, uint16_t value) {
	if (d->p->mode == GBA_SIO_MULTI) {
		value = GBASIOMultiplayerSetReady(value, 1);
		d->p->rcnt = GBASIORegisterRCNTSetSd(d->p->rcnt, 1);
	}
	return value;
}
static uint16_t foWriteRCNT(struct GBASIODriver* d, uint16_t value) { (void) d; return value; }
static bool foStart(struct GBASIODriver* d) { (void) d; return false; }
static void foRecord(Follower* f, struct GBASIO* sio) {
	uint16_t me = (uint16_t) sio->p->memory.io[GBA_REG(SIOMLT_SEND)];
	// Record the follower's sent word at this global gi (truth for the leader).
	g_fword[f->curGi & (FWORDS - 1)] = me;
	g_fwordSet[f->curGi & (FWORDS - 1)] = 1;
	f->count++;
}
static void foFinishMulti(struct GBASIODriver* d, uint16_t data[4]) {
	Follower* f = FO(d);
	uint16_t me = (uint16_t) d->p->p->memory.io[GBA_REG(SIOMLT_SEND)];
	foRecord(f, d->p);
	data[0] = f->recvWord; data[1] = me; data[2] = 0xFFFF; data[3] = 0xFFFF;
}
static uint8_t foFinishN8(struct GBASIODriver* d) { Follower* f = FO(d); foRecord(f, d->p); return (uint8_t) f->recvWord; }
static uint32_t foFinishN32(struct GBASIODriver* d) { Follower* f = FO(d); foRecord(f, d->p); return f->recvWord; }
static void fo_install(Follower* f, struct mCore* core) {
	memset(&f->sio, 0, sizeof(f->sio));
	f->sio.init = foInit; f->sio.deinit = foDeinit; f->sio.reset = foReset;
	f->sio.driverId = foId; f->sio.setMode = foSetMode; f->sio.handlesMode = foHandles;
	f->sio.connectedDevices = foConnected; f->sio.deviceId = foDevId;
	f->sio.writeSIOCNT = foWriteSIOCNT; f->sio.writeRCNT = foWriteRCNT; f->sio.start = foStart;
	f->sio.finishMultiplayer = foFinishMulti;
	f->sio.finishNormal8 = foFinishN8; f->sio.finishNormal32 = foFinishN32;
	core->setPeripheral(core, mPERIPH_GBA_LINK_PORT, &f->sio);
}

// Drive the follower one frame, injecting `n` completions at cyc[i] with word[i] from
// global index startGi. Returns transfers completed.
static int drive_frame(Follower* f, struct mCore* core, int n, const uint16_t* word,
		const uint32_t* cyc, uint32_t startGi) {
	struct GBASIO* sio = f->sio.p;
	struct mTiming* timing = &sio->p->timing;
	uint32_t gframe = core->frameCounter(core);
	uint32_t frameStart = (uint32_t) mTimingCurrentTime(timing);
	f->count = 0;
	int i = 0, guard = 0;
	while (core->frameCounter(core) == gframe) {
		if (!mTimingIsScheduled(timing, &sio->completeEvent) && i < n) {
			uint32_t target = frameStart + cyc[i];
			uint32_t now = (uint32_t) mTimingCurrentTime(timing);
			int32_t when = (int32_t) (target - now); if (when < 1) when = 1;
			f->recvWord = word[i];
			f->curGi = startGi + (uint32_t) i;
			sio->siocnt |= 0x80;
			mTimingDeschedule(timing, &sio->completeEvent);
			mTimingSchedule(timing, &sio->completeEvent, when);
			i++;
		}
		core->runLoop(core);
		if (++guard > 4000000) break;
	}
	if (mTimingIsScheduled(timing, &sio->completeEvent)) mTimingDeschedule(timing, &sio->completeEvent);
	return (int) f->count;
}

// A predicted schedule for a frame (follower's guess of the leader's cadence/words).
typedef struct { int n; uint32_t cyc[MAXK]; uint16_t word[MAXK]; uint32_t firstGi; } Sched;

static void run(const char* rom, uint32_t frames) {
	printf("--- FOLLOW coupled speculative (L=0): %s, %u frames ---\n", rom, frames);
	static mColor vL[SCREEN_W * SCREEN_H], vF[SCREEN_W * SCREEN_H];
	struct mCore* lead = make_core(rom, vL);
	struct mCore* foll = make_core(rom, vF);
	if (!lead || !foll) { CHECK(0, "create cores"); return; }

	RollbackEngine* e = rbCreate(lead, 12, 0, 0, predict_counter, truth_follower, commit_noop, NULL);
	if (!e) { CHECK(0, "create leader engine"); return; }
	Follower f; memset(&f, 0, sizeof(f));
	fo_install(&f, foll);

	uint8_t* fsnap = NULL; size_t fcap = 0, flen = 0;

	Sched pred; pred.n = 0; pred.firstGi = 0; // first frame: predict nothing
	uint32_t rollbacks = 0, firstGreen = 0, lastGreen = 0;
	int everGreen = 0, greenRun = 0, bestRun = 0, finalGreen = 0, slipAfter = -1;
	uint32_t leadGi = 0; // running global transfer index (this run only)

	for (uint32_t F = 0; F < frames; ++F) {
		// 1. snapshot follower, run it speculatively with the predicted schedule.
		snap(foll, &fsnap, &fcap, &flen);
		drive_frame(&f, foll, pred.n, pred.word, pred.cyc, pred.firstGi);

		// 2. leader runs the SAME frame fed the follower's real words (truth_follower
		//    reads g_fword, just populated by the follower's run for this frame's gis).
		rbStep(e);
		const uint16_t* lwords; const uint32_t* lcyc;
		int ln = rbFrameSchedule(e, F, &lwords, &lcyc);
		if (ln < 0) ln = 0;
		uint32_t lfirst = leadGi; // leader gi base for this frame

		// 3. did the follower mispredict the leader's schedule (count / cycle / word)?
		int wrong = (pred.n != ln) || (pred.firstGi != lfirst);
		for (int i = 0; !wrong && i < ln; ++i) {
			if (pred.cyc[i] != lcyc[i] || pred.word[i] != lwords[i]) wrong = true;
		}
		if (wrong) {
			rollbacks++;
			// roll back the follower and re-drive with the leader's REAL schedule.
			// clear this frame's follower word records (they'll be rewritten).
			unsnap(foll, fsnap, flen);
			drive_frame(&f, foll, ln, lwords, lcyc, lfirst);
		}
		leadGi += (uint32_t) ln;

		// 4. commit frame F; the follower is now in its confirmed state. Track green.
		int g = core_green(foll);
		if (g) {
			if (!everGreen) { everGreen = 1; firstGreen = F; }
			lastGreen = F; greenRun++; if (greenRun > bestRun) bestRun = greenRun;
		} else {
			if (everGreen && slipAfter < 0) slipAfter = (int) F;
			greenRun = 0;
		}
		finalGreen = g;

		// 5. next frame's prediction = this frame's REAL schedule (same slots).
		pred.n = ln > MAXK ? MAXK : ln;
		pred.firstGi = leadGi; // next frame starts after this frame's transfers
		for (int i = 0; i < pred.n; ++i) { pred.cyc[i] = lcyc[i]; pred.word[i] = lwords[i]; }
	}

	int lg = core_green(lead);
	printf("       leader green=%d; follower: everGreen=%d first@%u last@%u bestRun=%d slipAfter=%d "
			"final=%d rollbacks=%u\n",
			lg, everGreen, firstGreen, lastGreen, bestRun, slipAfter, finalGreen, rollbacks);
	CHECK(lg, "leader is GREEN");
	CHECK(finalGreen, "follower SUSTAINS GREEN at the end (coupled speculation works)");
	CHECK(bestRun > (int) (frames / 2), "follower holds green for the majority of the run");

	rbDestroy(e);
	foll->setPeripheral(foll, mPERIPH_GBA_LINK_PORT, NULL);
	lead->deinit(lead); foll->deinit(foll);
	free(fsnap);
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s strict.gba [rbvar.gba] [frames]\n", argv[0]); return 2; }
	g_fword = calloc(FWORDS, sizeof(uint16_t));
	g_fwordSet = calloc(FWORDS, 1);
	uint32_t frames = argc >= 4 ? (uint32_t) strtoul(argv[3], NULL, 10) : 400;
	run(argv[1], frames);
	if (argc >= 3) run(argv[2], frames);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
