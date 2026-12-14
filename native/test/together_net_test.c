// together_net_test.c — v2.2 "Together" netplay, S2 steps 2+3.
//
// Composes the proven rollback ring with run_linked_frame (§16.4) over the INPUT stream:
// each peer runs BOTH consoles on the local lockstep cable and syncs only per-frame
// controller inputs. Input delay D; predict partner input = repeat-last; a ring of
// whole-pair snapshots; on a mismatched late input, restore + silently re-sim. The desync
// oracle is the EWRAM+IWRAM hash (NOT the raw savestate — §16.4).
//
// ROM: keylink (links like multi, but folds KEYINPUT into EWRAM each frame) so mispredicted
// inputs actually diverge the sim. Checks per scenario (delay D × mispredict rate):
//   step 2  — committed(rollback) == reference(non-speculative true inputs); and a
//             no-correct CONTROL run DIVERGES (proves inputs matter / test is non-vacuous).
//   step 3  — two peers (player0 predicts inputB, player1 predicts inputA, different delays)
//             agree bit-identically at every confirmed frame; no hang.
// Build: -DGBA_BRIDGE_TESTS=ON. Run: together_net_test keylink.gba

#include <mgba/core/core.h>
#include <mgba/core/log.h>
#include <mgba/core/serialize.h>
#include <mgba/gba/core.h>
#include <mgba/core/lockstep.h>
#include <mgba/internal/gba/sio/lockstep.h>
#include <mgba-util/vfs.h>

#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SCREEN_W 240
#define SCREEN_H 160
#define RB_FLAGS (SAVESTATE_SAVEDATA | SAVESTATE_RTC)
#define RING 24                 // snapshot ring depth (> max delay + resim window)
#define MAXN 320                // frames per scenario

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)

static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

static uint64_t fnv1a(const uint8_t* p, size_t n) {
	uint64_t h = 1469598103934665603ULL;
	for (size_t i = 0; i < n; ++i) { h ^= p[i]; h *= 1099511628211ULL; }
	return h;
}

// --- the linked pair (single-threaded cooperative, §16.1) -------------------
typedef struct {
	int id;
	struct mCore* core;
	mColor video[SCREEN_W * SCREEN_H];
	struct GBASIOLockstepDriver drv;
	struct mLockstepUser user;
	bool asleep;
} Core;
typedef struct { struct GBASIOLockstepCoordinator coord; Core c[2]; } Pair;

static void coopSleep(struct mLockstepUser* u) { ((Core*) ((char*) u - offsetof(Core, user)))->asleep = true; }
static void coopWake(struct mLockstepUser* u) { ((Core*) ((char*) u - offsetof(Core, user)))->asleep = false; }
static int coopRequestedId(struct mLockstepUser* u) { return ((Core*) ((char*) u - offsetof(Core, user)))->id; }
static void coopIdChanged(struct mLockstepUser* u, int id) { (void) u; (void) id; }

// Advance both cores one frame with the given per-console key masks (run_linked_frame).
static void run_one(Pair* p, uint32_t kA, uint32_t kB) {
	uint32_t b0 = p->c[0].core->frameCounter(p->c[0].core);
	uint32_t b1 = p->c[1].core->frameCounter(p->c[1].core);
	p->c[0].core->setKeys(p->c[0].core, kA & 0x3FF);
	p->c[1].core->setKeys(p->c[1].core, kB & 0x3FF);
	long guard = 0;
	for (;;) {
		bool lo0 = p->c[0].core->frameCounter(p->c[0].core) - b0 < 1;
		bool lo1 = p->c[1].core->frameCounter(p->c[1].core) - b1 < 1;
		if (!lo0 && !lo1) break;
		bool ran = false;
		for (int i = 0; i < 2; ++i) if (!p->c[i].asleep) { p->c[i].core->runLoop(p->c[i].core); ran = true; }
		if (!ran) p->c[0].core->runLoop(p->c[0].core);
		if (++guard > 50000000L) { fprintf(stderr, "[guard] run_one stuck\n"); break; }
	}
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
static int core_green(struct mCore* core) {
	return core->busRead16(core, 0x06000000u + (80u * SCREEN_W + 120u) * 2u) == 0x03E0;
}
static uint8_t* save(struct mCore* core, uint8_t** buf, size_t* cap, size_t* len) {
	struct VFile* vf = VFileMemChunk(NULL, 0);
	mCoreSaveStateNamed(core, vf, RB_FLAGS);
	ssize_t sz = vf->size(vf);
	if ((size_t) sz > *cap) { *buf = realloc(*buf, (size_t) sz); *cap = (size_t) sz; }
	vf->seek(vf, 0, SEEK_SET); vf->read(vf, *buf, (size_t) sz); vf->close(vf);
	*len = (size_t) sz; return *buf;
}
static void load(struct mCore* core, const uint8_t* buf, size_t len) {
	struct VFile* vf = VFileFromConstMemory(buf, len);
	mCoreLoadStateNamed(core, vf, SAVESTATE_RTC);
	vf->close(vf);
}
// Game-RAM desync oracle: EWRAM(256K) + IWRAM(32K).
static uint64_t hash_ram(struct mCore* core) {
	uint64_t h = 1469598103934665603ULL;
	for (uint32_t a = 0x02000000u; a < 0x02040000u; a += 4) {
		uint32_t v = core->busRead32(core, a);
		for (int k = 0; k < 4; ++k) { h ^= (v >> (8 * k)) & 0xFF; h *= 1099511628211ULL; }
	}
	for (uint32_t a = 0x03000000u; a < 0x03008000u; a += 4) {
		uint32_t v = core->busRead32(core, a);
		for (int k = 0; k < 4; ++k) { h ^= (v >> (8 * k)) & 0xFF; h *= 1099511628211ULL; }
	}
	return h;
}

// --- snapshot ring of the whole pair ----------------------------------------
typedef struct { uint8_t* s0; size_t cap0, len0; uint8_t* s1; size_t cap1, len1; } Slot;
static void slot_save(Slot* r, Pair* p) {
	save(p->c[0].core, &r->s0, &r->cap0, &r->len0);
	save(p->c[1].core, &r->s1, &r->cap1, &r->len1);
}
static void slot_load(Slot* r, Pair* p) {
	load(p->c[0].core, r->s0, r->len0);
	load(p->c[1].core, r->s1, r->len1);
}

static Pair* pair_create(const char* rom) {
	Pair* p = calloc(1, sizeof(*p));
	GBASIOLockstepCoordinatorInit(&p->coord);
	for (int i = 0; i < 2; ++i) {
		Core* c = &p->c[i];
		c->id = i;
		c->core = make_core(rom, c->video);
		if (!c->core) return NULL;
		c->user.sleep = coopSleep; c->user.wake = coopWake;
		c->user.requestedId = coopRequestedId; c->user.playerIdChanged = coopIdChanged;
		GBASIOLockstepDriverCreate(&c->drv, &c->user);
		GBASIOLockstepCoordinatorAttach(&p->coord, &c->drv);
		c->core->setPeripheral(c->core, mPERIPH_GBA_LINK_PORT, &c->drv.d);
	}
	return p;
}

// --- GGPO-style input rollback for one peer ---------------------------------
// This peer knows localIn[] immediately; remoteIn[] arrives D frames late (predicted =
// repeat-last until then). Produces the committed per-frame RAM hashes (consoleA, consoleB)
// and the rollback count. `correct`=false models a no-rollback control (keeps predictions,
// never re-sims) — used to prove inputs actually diverge the sim.
// localIsA: true if this peer's local player drives console A (so remote drives B).
typedef struct { uint64_t a[MAXN]; uint64_t b[MAXN]; uint32_t rollbacks; } Committed;

static void peer_run(Pair* p, const uint8_t* warm0, size_t wl0, const uint8_t* warm1, size_t wl1,
		const uint16_t* localIn, const uint16_t* remoteIn, int N, int D, bool localIsA,
		bool correct, Committed* out) {
	load(p->c[0].core, warm0, wl0);
	load(p->c[1].core, warm1, wl1);
	static Slot ring[RING];
	static uint16_t usedRemote[MAXN];
	memset(out, 0, sizeof(*out));
	int H = 0, R = 0; // head (frames simulated), R = remote inputs received/confirmed

	while (R < N) {
		// Phase 1: advance the head to at least R+1 (so frame R is simulated before we
		// confirm it) and at most R+D ahead (the speculation window). Predict the remote
		// input (repeat the last received) for frames not yet confirmed.
		int limit = R + D + 1; if (limit > N) limit = N;
		while (H < limit) {
			uint16_t rem = (H < R) ? remoteIn[H] : (R > 0 ? remoteIn[R - 1] : 0);
			uint16_t kA = localIsA ? localIn[H] : rem;
			uint16_t kB = localIsA ? rem : localIn[H];
			run_one(p, kA, kB);
			slot_save(&ring[H % RING], p);
			usedRemote[H] = rem;
			H++;
		}
		// Phase 2: the real remote input for frame R arrives now. If we mispredicted it,
		// roll back to R and silently re-sim R..H-1 with the corrected input.
		int f = R;
		if (correct && f < H && usedRemote[f] != remoteIn[f]) {
			out->rollbacks++;
			if (f == 0) { load(p->c[0].core, warm0, wl0); load(p->c[1].core, warm1, wl1); }
			else slot_load(&ring[(f - 1) % RING], p);
			int oldH = H; H = f;
			while (H < oldH) {
				uint16_t rem = (H <= f) ? remoteIn[H] : remoteIn[f]; // f known now; predict rest
				uint16_t kA = localIsA ? localIn[H] : rem;
				uint16_t kB = localIsA ? rem : localIn[H];
				run_one(p, kA, kB);
				slot_save(&ring[H % RING], p);
				usedRemote[H] = rem;
				H++;
			}
		}
		// Frame f is now confirmed. Record its committed RAM state (the only point state is
		// final), then restore the pair to the speculative head for the next phase.
		slot_load(&ring[f % RING], p);
		out->a[f] = hash_ram(p->c[0].core);
		out->b[f] = hash_ram(p->c[1].core);
		slot_load(&ring[(H - 1) % RING], p);
		R++;
	}
}

// Reference: non-speculative, both inputs true, from warmup.
static void reference_run(Pair* p, const uint8_t* w0, size_t wl0, const uint8_t* w1, size_t wl1,
		const uint16_t* inA, const uint16_t* inB, int N, uint64_t* refA, uint64_t* refB) {
	load(p->c[0].core, w0, wl0); load(p->c[1].core, w1, wl1);
	for (int f = 0; f < N; ++f) {
		run_one(p, inA[f], inB[f]);
		refA[f] = hash_ram(p->c[0].core);
		refB[f] = hash_ram(p->c[1].core);
	}
}

static uint32_t lcg(uint32_t* s) { *s = *s * 1664525u + 1013904223u; return *s; }
// Generate an input stream that changes on ~rate% of frames (drives the mispredict rate,
// since predict=repeat-last only misses when the input changes within the delay window).
static void gen_inputs(uint16_t* in, int N, int ratePct, uint32_t* rng) {
	uint16_t cur = 0;
	for (int f = 0; f < N; ++f) {
		if ((int) (lcg(rng) % 100) < ratePct) cur = (uint16_t) (lcg(rng) & 0x3FF);
		in[f] = cur;
	}
}

static int all_eq(const uint64_t* x, const uint64_t* y, int n) {
	for (int i = 0; i < n; ++i) if (x[i] != y[i]) return 0;
	return 1;
}

static void scenario(Pair* p, const uint8_t* w0, size_t wl0, const uint8_t* w1, size_t wl1,
		int N, int D0, int D1, int ratePct) {
	printf("--- scenario: N=%d, delays D0=%d D1=%d frames, mispredict~%d%% ---\n", N, D0, D1, ratePct);
	static uint16_t inA[MAXN], inB[MAXN];
	static uint64_t refA[MAXN], refB[MAXN];
	uint32_t rng = 0xC0FFEEu + (uint32_t) (ratePct * 131 + D0 * 17 + D1);
	gen_inputs(inA, N, ratePct, &rng);
	gen_inputs(inB, N, ratePct, &rng);

	reference_run(p, w0, wl0, w1, wl1, inA, inB, N, refA, refB);

	// Peer 0 = player 0: local drives console A, remote (predicted) drives console B.
	static Committed c0; peer_run(p, w0, wl0, w1, wl1, inA, inB, N, D0, true, true, &c0);
	// Peer 1 = player 1: local drives console B, remote (predicted) drives console A.
	static Committed c1; peer_run(p, w0, wl0, w1, wl1, inB, inA, N, D1, false, true, &c1);

	int p0ok = all_eq(c0.a, refA, N) && all_eq(c0.b, refB, N);
	int p1ok = all_eq(c1.a, refA, N) && all_eq(c1.b, refB, N);
	int agree = all_eq(c0.a, c1.a, N) && all_eq(c0.b, c1.b, N);
	printf("       peer0 rollbacks=%u, peer1 rollbacks=%u\n", c0.rollbacks, c1.rollbacks);
	CHECK(p0ok, "peer0 committed == non-speculative reference");
	CHECK(p1ok, "peer1 committed == non-speculative reference");
	CHECK(agree, "two peers agree bit-identically (EWRAM+IWRAM) at every confirmed frame");

	// Control (only meaningful when prediction is used and inputs change): a no-correct run
	// must DIVERGE from reference — otherwise inputs don't affect the sim and the test is
	// vacuous.
	if (D0 > 0 && ratePct > 0) {
		static Committed blind; peer_run(p, w0, wl0, w1, wl1, inA, inB, N, D0, true, false, &blind);
		int diverged = !(all_eq(blind.a, refA, N) && all_eq(blind.b, refB, N));
		CHECK(diverged, "no-correct control DIVERGES (inputs genuinely affect the sim)");
		CHECK(c0.rollbacks > 0, "rollbacks actually occurred (mispredicts were exercised)");
	}
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s keylink.gba [warmup] [N]\n", argv[0]); return 2; }
	uint32_t warmup = argc >= 3 ? (uint32_t) strtoul(argv[2], NULL, 10) : 180;
	int N = argc >= 4 ? atoi(argv[3]) : 200;
	if (N > MAXN) N = MAXN;

	printf("=== Together S2 steps 2+3: input rollback over run_linked_frame ===\n");
	Pair* p = pair_create(argv[1]);
	if (!p) { CHECK(0, "create pair"); return 2; }
	// Warm up to GREEN, snapshot the baseline both consoles start every run from.
	for (uint32_t f = 0; f < warmup; ++f) run_one(p, 0, 0);
	CHECK(core_green(p->c[0].core) && core_green(p->c[1].core), "pair GREEN after warmup");
	uint8_t *w0 = NULL, *w1 = NULL; size_t wc0 = 0, wl0 = 0, wc1 = 0, wl1 = 0;
	save(p->c[0].core, &w0, &wc0, &wl0);
	save(p->c[1].core, &w1, &wc1, &wl1);

	// delays: 0ms=0fr, 20ms≈1fr, 50ms≈3fr. mispredict rates 5/20/50%.
	scenario(p, w0, wl0, w1, wl1, N, 0, 0, 0);    // 0ms, no change: trivial baseline
	scenario(p, w0, wl0, w1, wl1, N, 1, 1, 5);    // 20ms, 5%
	scenario(p, w0, wl0, w1, wl1, N, 1, 3, 20);   // asymmetric delay, 20%
	scenario(p, w0, wl0, w1, wl1, N, 3, 3, 50);   // 50ms, 50%

	free(w0); free(w1);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
