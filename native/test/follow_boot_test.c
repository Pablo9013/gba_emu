// follow_boot_test.c — R1 FOLLOW, the architectural-wall test.
//
// §13.9.2 found a child core driven by a *synthetic* schedule never reached GREEN, and
// left open whether that was fundamental (injection can't drive a child) or just the
// synthetic schedule. This resolves it: drive the child with the LEADER's REAL captured
// schedule (per-transfer cycle + word, from rbFrameSchedule), via completion injection
// modelled on the v2.0 guest (netPumpGuest). No speculation yet — pure synchronous
// injection at the leader's real cadence. If the follower reaches GREEN, injection can
// boot a child and R1 proceeds to the speculative engine; if not, that's the wall → STOP.
//
// Leader = rollback.c engine (parent, self-clocks, predict=truth). Follower = a child
// core driven here. Both run the same ROM from reset through boot into the link room, the
// follower replaying the leader's schedule frame-by-frame. Build: -DGBA_BRIDGE_TESTS=ON.

#include "../rollback.h"

#include <mgba/core/core.h>
#include <mgba/core/log.h>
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

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)

static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

// counter truth: the partner word for global transfer gi is gi & 0xFF (what the strict/
// rbvar link ROMs expect — each received word = previous + 1).
static uint16_t truth_counter(void* ctx, uint32_t gi) { (void) ctx; return gi & 0xFF; }
static uint16_t predict_truth(void* ctx, uint32_t gi, uint16_t own) { (void) ctx; (void) own; return gi & 0xFF; }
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

// mode-3 centre pixel GREEN (BGR555 0x03E0) via the bus — same oracle as rollback_test.
static int core_green(struct mCore* core) {
	uint32_t px = 0x06000000u + (80u * SCREEN_W + 120u) * 2u;
	return core->busRead16(core, px) == 0x03E0;
}

// --- follower: a child core driven by injected completions ------------------
typedef struct {
	struct GBASIODriver sio;
	uint16_t recvWord;      // leader's word for the current transfer
	uint32_t count;         // transfers completed this frame
} Follower;
#define FO(d) ((Follower*) ((char*) (d) - offsetof(Follower, sio)))

static bool foInit(struct GBASIODriver* d) { (void) d; return true; }
static void foDeinit(struct GBASIODriver* d) { (void) d; }
static void foReset(struct GBASIODriver* d) { (void) d; }
static uint32_t foId(const struct GBASIODriver* d) { (void) d; return 0x316F6C46u; } // 'Flo1'
static void foSetMode(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; }
static bool foHandles(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; return true; }
static int foConnected(struct GBASIODriver* d) { (void) d; return 1; }
static int foDevId(struct GBASIODriver* d) { (void) d; return 1; } // child = player 1
static uint16_t foWriteSIOCNT(struct GBASIODriver* d, uint16_t value) {
	if (d->p->mode == GBA_SIO_MULTI) {
		value = GBASIOMultiplayerSetReady(value, 1);
		d->p->rcnt = GBASIORegisterRCNTSetSd(d->p->rcnt, 1);
		// child: keep the slave bit (the leader is the parent) — do NOT clear it.
	}
	return value;
}
static uint16_t foWriteRCNT(struct GBASIODriver* d, uint16_t value) { (void) d; return value; }
static bool foStart(struct GBASIODriver* d) { (void) d; return false; } // a child never clocks
static void foFinishMulti(struct GBASIODriver* d, uint16_t data[4]) {
	Follower* f = FO(d);
	uint16_t me = (uint16_t) d->p->p->memory.io[GBA_REG(SIOMLT_SEND)];
	data[0] = f->recvWord; // SIOMULTI0 = parent (leader)
	data[1] = me;          // SIOMULTI1 = child (us)
	data[2] = 0xFFFF; data[3] = 0xFFFF;
	f->count++;
}
static uint8_t foFinishN8(struct GBASIODriver* d) { FO(d)->count++; return (uint8_t) FO(d)->recvWord; }
static uint32_t foFinishN32(struct GBASIODriver* d) { FO(d)->count++; return FO(d)->recvWord; }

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

// Drive the follower core through ONE frame, injecting `n` completions at the leader's
// intra-frame cycles cyc[i] feeding leader word word[i]. Mirrors netPumpGuest + the
// guest frame-slicing in runOneFrame. Returns transfers actually completed.
static int drive_frame(Follower* f, struct mCore* core, int n, const uint16_t* word, const uint32_t* cyc) {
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
			int32_t when = (int32_t) (target - now);
			if (when < 1) when = 1;
			f->recvWord = word[i];
			sio->siocnt |= 0x80; // Busy; cleared by the completion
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

static void run(const char* rom, uint32_t frames) {
	printf("--- FOLLOW boot-via-injection: %s, %u frames ---\n", rom, frames);
	static mColor vL[SCREEN_W * SCREEN_H], vF[SCREEN_W * SCREEN_H];
	struct mCore* lead = make_core(rom, vL);
	struct mCore* foll = make_core(rom, vF);
	if (!lead || !foll) { CHECK(0, "create leader + follower cores"); return; }

	// Leader: pure truth run (L=0 → every frame commits = max schedule fidelity), warmup=0
	// so frame 0 starts at reset and the captured schedule includes boot → the link room.
	RollbackEngine* e = rbCreate(lead, 12, 0, 0, predict_truth, truth_counter, commit_noop, NULL);
	if (!e) { CHECK(0, "create leader engine"); return; }
	Follower f; memset(&f, 0, sizeof(f));
	fo_install(&f, foll);

	uint32_t totalLeadTf = 0, totalFollTf = 0, mismatchTf = 0, leadGreenFrame = 0, follGreenFrame = 0;
	for (uint32_t F = 0; F < frames; ++F) {
		rbStep(e); // simulate leader frame F (== head, committed since L=0)
		const uint16_t* words; const uint32_t* cycs;
		int n = rbFrameSchedule(e, F, &words, &cycs);
		if (n < 0) n = 0;
		totalLeadTf += (uint32_t) n;
		int got = drive_frame(&f, foll, n, words, cycs);
		totalFollTf += (uint32_t) got;
		if (got != n) mismatchTf++;
		if (!leadGreenFrame && core_green(lead)) leadGreenFrame = F;
		if (!follGreenFrame && core_green(foll)) follGreenFrame = F;
	}

	int lg = core_green(lead), fg = core_green(foll);
	printf("       leader transfers %u (green@frame %u); follower transfers %u (green@frame %u); "
			"frames where follower count != leader count: %u\n",
			totalLeadTf, leadGreenFrame, totalFollTf, follGreenFrame, mismatchTf);
	CHECK(totalLeadTf > 0, "leader clocked transfers (ROM reached the link room)");
	CHECK(lg, "leader is GREEN");
	CHECK(fg, "FOLLOWER reaches GREEN via injected completions (the §13.9.2 wall)");
	CHECK(fg && mismatchTf == 0,
			"follower completed exactly the leader's transfer count every frame");

	rbDestroy(e);
	foll->setPeripheral(foll, mPERIPH_GBA_LINK_PORT, NULL);
	lead->deinit(lead); foll->deinit(foll);
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s strict.gba [rbvar.gba] [frames]\n", argv[0]); return 2; }
	uint32_t frames = argc >= 4 ? (uint32_t) strtoul(argv[3], NULL, 10) : 400;
	run(argv[1], frames);
	if (argc >= 3) run(argv[2], frames);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
