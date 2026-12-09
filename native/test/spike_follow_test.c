// spike_follow_test.c — v2.1 rollback FOLLOW spike, part 2 (the decisive test).
//
// Question (§13.9.1): does pacing the FOLLOWER to the LEADER's transfer schedule —
// while the follower SPECULATES on the leader's timing and rolls back to re-align when
// its timing guess is wrong — eliminate the variable-cadence two-peer desync, with zero
// desync at realistic RTT?  Part 1 showed the single-core engine already reconstructs
// variable-cadence play perfectly; the ONLY failure was the two peers disagreeing on
// the per-transfer index once cadence diverged. This test builds the fix and measures it.
//
// Model:
//   LEADER  = a parent core run once to CAPTURE an authoritative schedule S: per frame,
//             the number of transfers and the intra-frame cycle of each (the cadence the
//             leader owns). Transfer values are the counter the link ROM expects: the
//             word for global transfer g is (g & 0xFF).
//   FOLLOWER = a CHILD core (deviceId 1, never clocks; completion scheduled externally at
//             the leader's mapped cycle — exactly the v2.0 cycle-exact guest, §5). It is
//             driven two ways and the committed per-frame state hashes are compared:
//       (a) GROUND TRUTH: driven by the TRUE schedule S, no speculation.
//       (b) SPECULATIVE : each frame it PREDICTS the schedule = the previous confirmed
//           frame's (same transfer count + same slot cycles) and predicts the leader's
//           words, runs L frames ahead, and when S for a frame finally "arrives" (lag L)
//           rolls back to the confirmed line + re-drives with the TRUE schedule whenever
//           the guess (count / slot shift / drop / add, or a word) was wrong.
//   Zero desync  <=>  (b)'s committed hashes == (a)'s, over the whole run.
//
// Pass criteria (all required for GO):
//   1. rbvar follower: speculative == ground truth (zero desync) at 0 / 20 / 50 ms RTT.
//   2. forced timing mispredicts (shift / drop / add a transfer in the prediction) are
//      recovered with zero desync.
//   3. fixed-cadence (strict) control still passes.
//
// Desktop-only, single-threaded, deterministic. Branch spike/rollback-follow.
// Build: -DGBA_BRIDGE_TESTS=ON ; run: spike_follow_test rbvar.gba strict.gba [frames]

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
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SCREEN_W 240
#define SCREEN_H 160
#define MAX_TF 64            // transfers/frame cap (rbvar<=4, strict small) — plenty
#define WARMUP 200           // frames past boot into the steady SIO loop
#define RB_FLAGS (SAVESTATE_SAVEDATA | SAVESTATE_RTC)

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)

static void silent_log(struct mLogger* l, int cat, enum mLogLevel lv, const char* f, va_list a) {
	(void) l; (void) cat; (void) lv; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

static uint64_t fnv1a(const uint8_t* p, size_t n) {
	uint64_t h = 1469598103934665603ULL;
	for (size_t i = 0; i < n; ++i) { h ^= p[i]; h *= 1099511628211ULL; }
	return h;
}

// --- snapshot / restore (full machine state, like rollback.c) ---------------
static void snap(struct mCore* core, uint8_t** buf, size_t* cap, size_t* len) {
	struct VFile* vf = VFileMemChunk(NULL, 0);
	mCoreSaveStateNamed(core, vf, RB_FLAGS);
	ssize_t sz = vf->size(vf);
	if ((size_t) sz > *cap) { *buf = realloc(*buf, (size_t) sz); *cap = (size_t) sz; }
	vf->seek(vf, 0, SEEK_SET);
	vf->read(vf, *buf, (size_t) sz);
	vf->close(vf);
	*len = (size_t) sz;
}
static void unsnap(struct mCore* core, const uint8_t* buf, size_t len) {
	struct VFile* vf = VFileFromConstMemory(buf, len);
	mCoreLoadStateNamed(core, vf, SAVESTATE_RTC);
	vf->close(vf);
}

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

static int center_is_green(const mColor* video) {
	const uint8_t* p = (const uint8_t*) &video[80 * SCREEN_W + 120];
	return p[1] > 200 && p[0] < 40 && p[2] < 40;
}

// =====================================================================================
// LEADER capture: a parent core, counter partner word, records the schedule it clocks.
// =====================================================================================
typedef struct { uint16_t count; uint32_t cyc[MAX_TF]; } Sched;

typedef struct {
	struct GBASIODriver sio;
	uint32_t gXfer;          // global transfer counter (leader word = g & 0xFF)
	uint32_t frameStart;     // cycle at the start of the current frame
	Sched* cur;              // schedule slot being filled
} Capture;
#define CAP_FROM(d) ((Capture*) ((char*) (d) - offsetof(Capture, sio)))

static bool capInit(struct GBASIODriver* d) { (void) d; return true; }
static void capDeinit(struct GBASIODriver* d) { (void) d; }
static void capReset(struct GBASIODriver* d) { (void) d; }
static uint32_t capId(const struct GBASIODriver* d) { (void) d; return 0x30444C52u; }
static void capSetMode(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; }
static bool capHandles(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; return true; }
static int capConnected(struct GBASIODriver* d) { (void) d; return 1; }
static int capDevId(struct GBASIODriver* d) { (void) d; return 0; } // parent = player 0
static uint16_t capWriteSIOCNT(struct GBASIODriver* d, uint16_t value) {
	if (d->p->mode == GBA_SIO_MULTI) {
		value = GBASIOMultiplayerSetReady(value, 1);
		d->p->rcnt = GBASIORegisterRCNTSetSd(d->p->rcnt, 1);
		value = GBASIOMultiplayerClearSlave(value);
	}
	return value;
}
static uint16_t capWriteRCNT(struct GBASIODriver* d, uint16_t value) { (void) d; return value; }
static bool capStart(struct GBASIODriver* d) { (void) d; return true; }

static uint16_t capRemote(Capture* c, struct GBASIO* sio) {
	uint32_t g = c->gXfer++;
	uint32_t now = (uint32_t) mTimingCurrentTime(&sio->p->timing);
	if (c->cur->count < MAX_TF) c->cur->cyc[c->cur->count] = now - c->frameStart;
	c->cur->count++;
	return (uint16_t) (g & 0xFF); // the counter the link ROM expects from the partner
}
static void capFinishMulti(struct GBASIODriver* d, uint16_t data[4]) {
	Capture* c = CAP_FROM(d);
	uint16_t me = (uint16_t) d->p->p->memory.io[GBA_REG(SIOMLT_SEND)];
	uint16_t peer = capRemote(c, d->p);
	data[0] = me; data[1] = peer; data[2] = 0xFFFF; data[3] = 0xFFFF;
}
static uint8_t capFinishN8(struct GBASIODriver* d) { return (uint8_t) capRemote(CAP_FROM(d), d->p); }
static uint32_t capFinishN32(struct GBASIODriver* d) { return capRemote(CAP_FROM(d), d->p); }

static void cap_install(Capture* c, struct mCore* core) {
	memset(&c->sio, 0, sizeof(c->sio));
	c->sio.init = capInit; c->sio.deinit = capDeinit; c->sio.reset = capReset;
	c->sio.driverId = capId; c->sio.setMode = capSetMode; c->sio.handlesMode = capHandles;
	c->sio.connectedDevices = capConnected; c->sio.deviceId = capDevId;
	c->sio.writeSIOCNT = capWriteSIOCNT; c->sio.writeRCNT = capWriteRCNT; c->sio.start = capStart;
	c->sio.finishMultiplayer = capFinishMulti;
	c->sio.finishNormal8 = capFinishN8; c->sio.finishNormal32 = capFinishN32;
	core->setPeripheral(core, mPERIPH_GBA_LINK_PORT, &c->sio);
}

// Capture `nFrames` of schedule (after WARMUP). sched[] must hold nFrames entries.
static int capture_schedule(const char* rom, mColor* video, Sched* sched, uint32_t nFrames) {
	struct mCore* core = make_core(rom, video);
	if (!core) return 0;
	Capture c; memset(&c, 0, sizeof(c));
	cap_install(&c, core);
	Sched scratch;
	for (int i = 0; i < WARMUP; ++i) {
		c.cur = &scratch; scratch.count = 0;
		c.frameStart = (uint32_t) mTimingCurrentTime(&c.sio.p->p->timing);
		core->runFrame(core);
	}
	for (uint32_t f = 0; f < nFrames; ++f) {
		c.cur = &sched[f]; sched[f].count = 0;
		c.frameStart = (uint32_t) mTimingCurrentTime(&c.sio.p->p->timing);
		core->runFrame(core);
	}
	int green = center_is_green(video);
	core->setPeripheral(core, mPERIPH_GBA_LINK_PORT, NULL);
	core->deinit(core);
	return green;
}

// =====================================================================================
// FOLLOWER: a child core, paced to a schedule; drives completions at the leader's cycle.
// =====================================================================================
typedef struct {
	struct GBASIODriver sio;
	uint16_t recvWord;       // leader word delivered for the current transfer
	uint16_t curInFrame;     // transfers completed so far this frame
	uint16_t usedW[MAX_TF];  // leader word used for each transfer (for the confirm check)
} Follower;
#define FO_FROM(d) ((Follower*) ((char*) (d) - offsetof(Follower, sio)))

static bool foInit(struct GBASIODriver* d) { (void) d; return true; }
static void foDeinit(struct GBASIODriver* d) { (void) d; }
static void foReset(struct GBASIODriver* d) { (void) d; }
static uint32_t foId(const struct GBASIODriver* d) { (void) d; return 0x31444C52u; }
static void foSetMode(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; }
static bool foHandles(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; return true; }
static int foConnected(struct GBASIODriver* d) { (void) d; return 1; }
static int foDevId(struct GBASIODriver* d) { (void) d; return 1; } // child = player 1
static uint16_t foWriteSIOCNT(struct GBASIODriver* d, uint16_t value) {
	if (d->p->mode == GBA_SIO_MULTI) {
		value = GBASIOMultiplayerSetReady(value, 1);
		d->p->rcnt = GBASIORegisterRCNTSetSd(d->p->rcnt, 1);
		// child: DO NOT clear the slave bit — the leader is the parent.
	}
	return value;
}
static uint16_t foWriteRCNT(struct GBASIODriver* d, uint16_t value) { (void) d; return value; }
static bool foStart(struct GBASIODriver* d) { (void) d; return false; } // a child never clocks

static void foRecord(Follower* fo, struct GBASIO* sio) {
	uint16_t me = (uint16_t) sio->p->memory.io[GBA_REG(SIOMLT_SEND)];
	(void) me; // the follower's own word; state carries it, not needed for the oracle
	if (fo->curInFrame < MAX_TF) fo->usedW[fo->curInFrame] = fo->recvWord;
	fo->curInFrame++;
}
static void foFinishMulti(struct GBASIODriver* d, uint16_t data[4]) {
	Follower* fo = FO_FROM(d);
	uint16_t me = (uint16_t) d->p->p->memory.io[GBA_REG(SIOMLT_SEND)];
	foRecord(fo, d->p);
	data[0] = fo->recvWord; // SIOMULTI0 = player 0 = leader
	data[1] = me;           // SIOMULTI1 = player 1 = follower
	data[2] = 0xFFFF; data[3] = 0xFFFF;
}
static uint8_t foFinishN8(struct GBASIODriver* d) {
	Follower* fo = FO_FROM(d); foRecord(fo, d->p); return (uint8_t) fo->recvWord;
}
static uint32_t foFinishN32(struct GBASIODriver* d) {
	Follower* fo = FO_FROM(d); foRecord(fo, d->p); return fo->recvWord;
}
static void fo_install(Follower* fo, struct mCore* core) {
	memset(&fo->sio, 0, sizeof(fo->sio));
	fo->sio.init = foInit; fo->sio.deinit = foDeinit; fo->sio.reset = foReset;
	fo->sio.driverId = foId; fo->sio.setMode = foSetMode; fo->sio.handlesMode = foHandles;
	fo->sio.connectedDevices = foConnected; fo->sio.deviceId = foDevId;
	fo->sio.writeSIOCNT = foWriteSIOCNT; fo->sio.writeRCNT = foWriteRCNT; fo->sio.start = foStart;
	fo->sio.finishMultiplayer = foFinishMulti;
	fo->sio.finishNormal8 = foFinishN8; fo->sio.finishNormal32 = foFinishN32;
	core->setPeripheral(core, mPERIPH_GBA_LINK_PORT, &fo->sio);
}

// Drive the follower core through ONE frame, completing `count` transfers at the given
// intra-frame cycles, feeding leader word (startGi+i)&0xFF. Mirrors the v2.0 guest
// (netPumpGuest + runOneFrame slicing): set Busy, schedule completeEvent at the mapped
// cycle, run until it fires. Returns the number of transfers actually completed.
static int drive_frame(Follower* fo, struct mCore* core, const uint32_t* cyc, int count,
		uint32_t startGi) {
	struct GBASIO* sio = fo->sio.p;
	struct mTiming* timing = &sio->p->timing;
	uint32_t gframe = core->frameCounter(core);
	uint32_t frameStart = (uint32_t) mTimingCurrentTime(timing);
	fo->curInFrame = 0;
	int i = 0, guard = 0;
	while (core->frameCounter(core) == gframe) {
		if (!mTimingIsScheduled(timing, &sio->completeEvent) && i < count) {
			uint32_t target = frameStart + cyc[i];
			uint32_t now = (uint32_t) mTimingCurrentTime(timing);
			int32_t when = (int32_t) (target - now);
			if (when < 1) when = 1;
			fo->recvWord = (uint16_t) ((startGi + (uint32_t) i) & 0xFF);
			sio->siocnt |= 0x80; // Busy (cleared by the completion)
			mTimingDeschedule(timing, &sio->completeEvent);
			mTimingSchedule(timing, &sio->completeEvent, when);
			++i;
		}
		core->runLoop(core);
		if (++guard > 4000000) break; // safety: never spin forever
	}
	if (mTimingIsScheduled(timing, &sio->completeEvent)) {
		mTimingDeschedule(timing, &sio->completeEvent);
	}
	return (int) fo->curInFrame;
}

// =====================================================================================
// Rollback harness around the follower: predict schedule = previous confirmed frame's.
// =====================================================================================
typedef struct {
	uint8_t* state; size_t cap, len; uint64_t hash;
	Sched used;          // the schedule actually driven for this (speculative) frame
	uint32_t firstGi;    // global index of this frame's first transfer (speculative)
} Slot;

// Perturbation of the PREDICTED schedule, to force timing mispredicts (truth unchanged).
enum { PERT_NONE = 0, PERT_DROP, PERT_ADD, PERT_SHIFT };

// Run the follower with rollback at confirm-lag L; compare committed hashes to truth[].
// `pert` forces a timing mispredict on ~1/`pertEvery` frames. Returns mismatches.
static void run_follower(const char* rom, mColor* video, const Sched* sched, uint32_t N,
		const uint64_t* truth, int L, int pert, int pertEvery, const char* label,
		uint32_t* outCommits, uint32_t* outRollbacks, uint32_t* outMismatch, int* outGreen) {
	struct mCore* core = make_core(rom, video);
	if (!core) { CHECK(0, "follower: create core"); return; }
	Follower fo; memset(&fo, 0, sizeof(fo));
	fo_install(&fo, core);

	int R = L + 3;
	Slot* ring = calloc((size_t) R, sizeof(Slot));
	uint8_t* conf = NULL; size_t confCap = 0, confLen = 0;
	uint32_t confGi = 0;                 // global transfer count at the confirmed line

	// Warmup: drive the TRUE schedule's warmup-equivalent — here we simply advance the
	// child with the leader's steady cadence using sched[0]'s shape until it is GREEN.
	// (The capture already skipped WARMUP; sched[0..] is steady, so drive sched like
	// truth for a short prime so the child reaches the same committed baseline.)
	uint32_t primeGi = 0;
	for (int i = 0; i < WARMUP; ++i) {
		const Sched* s = &sched[i % 8]; // steady region; shape is periodic enough to prime
		drive_frame(&fo, core, s->cyc, s->count, primeGi);
		primeGi += s->count;
	}
	snap(core, &conf, &confCap, &confLen);
	confGi = 0; // reset the authoritative index at the confirmed baseline

	int64_t head = -1;
	uint32_t confirmed = 0;
	uint32_t commits = 0, rollbacks = 0, mismatch = 0;

	// Predicted schedule for frame F = the last CONFIRMED frame's true schedule.
	// (Before anything is confirmed, predict sched[0].)
	for (uint32_t step = 0; step < N; ++step) {
		uint32_t F = (uint32_t) (++head);
		Slot* sl = &ring[F % R];
		// Build the predicted schedule from the last confirmed frame.
		Sched pred;
		uint32_t predBase = (confirmed == 0) ? 0 : (confirmed - 1);
		pred = sched[predBase];
		if (pert && pertEvery && (F % (uint32_t) pertEvery) == 0 && pred.count > 0) {
			if (pert == PERT_DROP && pred.count > 1) pred.count--;
			else if (pert == PERT_ADD && pred.count < MAX_TF) { pred.cyc[pred.count] = pred.cyc[pred.count - 1] + 50; pred.count++; }
			else if (pert == PERT_SHIFT) pred.cyc[0] += 37;
		}
		// Speculatively drive frame F with the predicted schedule, from the current gi.
		uint32_t startGi = (F == (uint32_t) (confirmed)) ? confGi
				: ring[(F - 1) % R].firstGi + ring[(F - 1) % R].used.count;
		sl->used = pred;
		sl->firstGi = startGi;
		drive_frame(&fo, core, pred.cyc, pred.count, startGi);
		sl->used.count = fo.curInFrame; // what actually got driven
		snap(core, &sl->state, &sl->cap, &sl->len);
		sl->hash = fnv1a(sl->state, sl->len);

		// Confirm frame C = F - L against the TRUE schedule.
		if ((int64_t) F >= L) {
			uint32_t C = F - (uint32_t) L;
			Slot* cs = &ring[C % R];
			const Sched* trueS = &sched[C];
			// Mispredict iff the driven (count, cycles) differs from the true schedule,
			// OR the leader words differ (global index shift). Compare against truth.
			// Wrong iff the driven schedule (count, slot cycles) or the global index
			// start (→ the leader words, which are (gi & 0xFF)) differs from truth.
			bool wrong = (cs->used.count != trueS->count) || (cs->firstGi != confGi);
			for (int j = 0; !wrong && j < (int) trueS->count; ++j) {
				if (cs->used.cyc[j] != trueS->cyc[j]) wrong = true;
			}
			if (wrong) {
				rollbacks++;
				unsnap(core, conf, confLen);
				// Re-drive C with TRUTH, then C+1..head with predictions (rebuild line).
				uint32_t gi = confGi;
				for (uint32_t G = C; G <= F; ++G) {
					Slot* gs = &ring[G % R];
					Sched use;
					if (G == C) {
						use = *trueS;
					} else {
						uint32_t pb = (confirmed == 0 && G == 0) ? 0 : C - 1 + (G - C);
						// predict each rebuilt frame from its predecessor's (now truth for C)
						use = sched[(G - 1)]; // steady predictor during rebuild
					}
					gs->used = use;
					gs->firstGi = gi;
					drive_frame(&fo, core, use.cyc, use.count, gi);
					gs->used.count = fo.curInFrame;
					gi += fo.curInFrame;
					snap(core, &gs->state, &gs->cap, &gs->len);
					gs->hash = fnv1a(gs->state, gs->len);
				}
				cs = &ring[C % R];
			}
			// Commit C: advance the confirmed line + authoritative index.
			if (cs->len > confCap) { conf = realloc(conf, cs->len); confCap = cs->len; }
			memcpy(conf, cs->state, cs->len); confLen = cs->len;
			confGi += trueS->count;
			if (truth && cs->hash != truth[C]) mismatch++;
			commits++;
			confirmed = C + 1;
		}
	}

	unsnap(core, conf, confLen);
	int green = center_is_green(video);
	*outCommits = commits; *outRollbacks = rollbacks; *outMismatch = mismatch; *outGreen = green;
	printf("       %s: %u commits, %u rollbacks, %u hash-mismatch, committed %s\n",
			label, commits, rollbacks, mismatch, green ? "GREEN" : "NOT-GREEN");
	for (int i = 0; i < R; ++i) free(ring[i].state);
	free(ring); free(conf);
	core->setPeripheral(core, mPERIPH_GBA_LINK_PORT, NULL);
	core->deinit(core);
}

// Ground truth: drive the follower by the TRUE schedule, no speculation (lag 0 implicit).
static void run_truth(const char* rom, mColor* video, const Sched* sched, uint32_t N,
		uint64_t* truth, int* green) {
	struct mCore* core = make_core(rom, video);
	if (!core) { CHECK(0, "truth: create core"); return; }
	Follower fo; memset(&fo, 0, sizeof(fo));
	fo_install(&fo, core);
	uint32_t primeGi = 0;
	for (int i = 0; i < WARMUP; ++i) {
		const Sched* s = &sched[i % 8];
		drive_frame(&fo, core, s->cyc, s->count, primeGi);
		primeGi += s->count;
	}
	uint8_t* buf = NULL; size_t cap = 0, len = 0;
	uint32_t gi = 0;
	for (uint32_t f = 0; f < N; ++f) {
		drive_frame(&fo, core, sched[f].cyc, sched[f].count, gi);
		gi += sched[f].count;
		snap(core, &buf, &cap, &len);
		truth[f] = fnv1a(buf, len);
	}
	*green = center_is_green(video);
	free(buf);
	core->setPeripheral(core, mPERIPH_GBA_LINK_PORT, NULL);
	core->deinit(core);
}

static int lag_for_rtt(int rttMs) { int d = (int) (rttMs / 2.0 / 16.74 + 0.5); return d + 2; }

static void scenario(const char* rom, const char* name, uint32_t N) {
	static mColor vcap[SCREEN_W * SCREEN_H], vtruth[SCREEN_W * SCREEN_H], vspec[SCREEN_W * SCREEN_H];
	printf("==================== %s (%s, %u frames) ====================\n", name, rom, N);
	Sched* sched = calloc(N, sizeof(Sched));
	int capGreen = capture_schedule(rom, vcap, sched, N);
	// cadence stats
	uint32_t minK = 999, maxK = 0, sumK = 0;
	for (uint32_t f = 0; f < N; ++f) { uint32_t k = sched[f].count; if (k < minK) minK = k; if (k > maxK) maxK = k; sumK += k; }
	printf("       captured schedule: K/frame min %u max %u avg %.2f; leader GREEN=%d\n",
			minK, maxK, (double) sumK / N, capGreen);
	CHECK(capGreen, "leader capture reaches GREEN (valid schedule)");
	CHECK(maxK > 0, "leader actually clocks transfers");

	uint64_t* truth = calloc(N, sizeof(uint64_t));
	int truthGreen = 0;
	run_truth(rom, vtruth, sched, N, truth, &truthGreen);
	printf("       ground-truth follower: committed %s\n", truthGreen ? "GREEN" : "NOT-GREEN");
	CHECK(truthGreen, "follower paced to the leader schedule reaches GREEN (pacing works)");

	uint32_t commits, rolls, mm; int green;
	int rtts[3] = { 0, 20, 50 };
	for (int r = 0; r < 3; ++r) {
		int L = lag_for_rtt(rtts[r]);
		char lab[64]; snprintf(lab, sizeof(lab), "spec RTT %dms (lag %d)", rtts[r], L);
		run_follower(rom, vspec, sched, N, truth, L, PERT_NONE, 0, lab, &commits, &rolls, &mm, &green);
		char m1[96]; snprintf(m1, sizeof(m1), "%s: speculative == ground truth (zero desync)", lab);
		CHECK(mm == 0 && green, m1);
	}
	// Forced timing mispredicts at mid RTT: drop / add / shift a transfer in the prediction.
	int Lm = lag_for_rtt(20);
	const char* pnames[3] = { "DROP", "ADD", "SHIFT" };
	int pkinds[3] = { PERT_DROP, PERT_ADD, PERT_SHIFT };
	for (int p = 0; p < 3; ++p) {
		char lab[64]; snprintf(lab, sizeof(lab), "forced %s mispredict (lag %d)", pnames[p], Lm);
		run_follower(rom, vspec, sched, N, truth, Lm, pkinds[p], 7, lab, &commits, &rolls, &mm, &green);
		char m1[96]; snprintf(m1, sizeof(m1), "%s: recovered with zero desync", lab);
		CHECK(mm == 0 && green, m1);
	}
	free(sched); free(truth);
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s rbvar.gba [strict.gba] [frames]\n", argv[0]); return 2; }
	uint32_t N = argc >= 4 ? (uint32_t) strtoul(argv[3], NULL, 10) : 1500;
	scenario(argv[1], "VARIABLE-CADENCE (decisive)", N);
	if (argc >= 3) scenario(argv[2], "FIXED-CADENCE (control)", N);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
