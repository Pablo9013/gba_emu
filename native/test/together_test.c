// together_test.c — v2.2 "Together" netplay, S2 step 1: the make-or-break primitive.
//
// run_linked_frame: drive the M1 local lockstep PAIR and prove the live pair can be
// SNAPSHOT, RESTORED, and RE-SIMULATED bit-identically — the foundation Together rests on.
//
// KEY (corrects §16.1): mGBA's lockstep does NOT block inside runLoop. When a core must
// wait for its partner, GBASIOLockstepPlayerSleep sets cpu->nextEvent = 0 so runLoop
// RETURNS; the threaded frontend then parks in user->sleep. So we can drive the pair
// SINGLE-THREADED and cooperatively: run whichever core is awake; when it sleeps, runLoop
// returns and we run the other. The coordinator's invariant (never all-asleep) guarantees
// progress. Single-threaded ⇒ fully deterministic ⇒ the pair is a clean snapshottable unit,
// no threads, no deadlock, no quiescent-barrier needed. Build: -DGBA_BRIDGE_TESTS=ON.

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

// --- one core in the linked pair -------------------------------------------
typedef struct {
	int id;                         // 0 = parent, 1 = child
	struct mCore* core;
	mColor video[SCREEN_W * SCREEN_H];
	struct GBASIOLockstepDriver drv;
	struct mLockstepUser user;
	bool asleep;                    // coordinator parked this core (cooperative: a flag)
} Core;

typedef struct {
	struct GBASIOLockstepCoordinator coord;
	Core c[2];
} Pair;

// Cooperative sleep/wake: just flip a flag — no blocking. runLoop already returns on its
// own (cpu->nextEvent = 0) when the core is put to sleep.
static void coopSleep(struct mLockstepUser* u) { ((Core*) ((char*) u - offsetof(Core, user)))->asleep = true; }
static void coopWake(struct mLockstepUser* u) { ((Core*) ((char*) u - offsetof(Core, user)))->asleep = false; }
static int coopRequestedId(struct mLockstepUser* u) { return ((Core*) ((char*) u - offsetof(Core, user)))->id; }
static void coopIdChanged(struct mLockstepUser* u, int id) { (void) u; (void) id; }

// Advance the linked pair until BOTH cores have advanced `frames` from their current
// frameCounter. Cooperative + deterministic: run any awake core (even one already past
// target, to service a partner still below it — the overshoot is a pure function of the
// sim, so it reproduces exactly on a re-run).
static void run_to(Pair* p, uint32_t frames, uint32_t keys0, uint32_t keys1) {
	uint32_t base0 = p->c[0].core->frameCounter(p->c[0].core);
	uint32_t base1 = p->c[1].core->frameCounter(p->c[1].core);
	p->c[0].core->setKeys(p->c[0].core, keys0 & 0x3FF);
	p->c[1].core->setKeys(p->c[1].core, keys1 & 0x3FF);
	long guard = 0;
	for (;;) {
		bool below0 = p->c[0].core->frameCounter(p->c[0].core) - base0 < frames;
		bool below1 = p->c[1].core->frameCounter(p->c[1].core) - base1 < frames;
		if (!below0 && !below1) break;
		bool ran = false;
		for (int i = 0; i < 2; ++i) {
			if (!p->c[i].asleep) { p->c[i].core->runLoop(p->c[i].core); ran = true; }
		}
		if (!ran) { // both marked asleep (shouldn't happen) — force the parent to recover
			p->c[0].core->runLoop(p->c[0].core);
		}
		if (++guard > 200000000L) { fprintf(stderr, "[guard] run_to stuck\n"); break; }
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
	uint32_t px = 0x06000000u + (80u * SCREEN_W + 120u) * 2u;
	return core->busRead16(core, px) == 0x03E0;
}
static uint8_t* snap(struct mCore* core, size_t* len) {
	struct VFile* vf = VFileMemChunk(NULL, 0);
	mCoreSaveStateNamed(core, vf, RB_FLAGS);
	ssize_t sz = vf->size(vf);
	uint8_t* buf = malloc((size_t) sz);
	vf->seek(vf, 0, SEEK_SET); vf->read(vf, buf, (size_t) sz); vf->close(vf);
	*len = (size_t) sz;
	return buf;
}
static void unsnap(struct mCore* core, const uint8_t* buf, size_t len) {
	struct VFile* vf = VFileFromConstMemory(buf, len);
	mCoreLoadStateNamed(core, vf, SAVESTATE_RTC);
	vf->close(vf);
}
static uint64_t hash_core(struct mCore* core) {
	size_t len; uint8_t* b = snap(core, &len);
	uint64_t h = fnv1a(b, len); free(b); return h;
}
// Game-RAM hash (EWRAM 256K + IWRAM 32K) via the bus — the real desync oracle, free of the
// lockstep serialization's non-idempotent save/load bytes.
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

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s multi.gba [warmup] [window]\n", argv[0]); return 2; }
	uint32_t warmup = argc >= 3 ? (uint32_t) strtoul(argv[2], NULL, 10) : 240;
	uint32_t window = argc >= 4 ? (uint32_t) strtoul(argv[3], NULL, 10) : 120;

	printf("--- Together S2.1: linked-pair snapshot/restore/resim bit-identical ---\n");
	Pair* p = calloc(1, sizeof(*p));
	GBASIOLockstepCoordinatorInit(&p->coord);
	for (int i = 0; i < 2; ++i) {
		Core* c = &p->c[i];
		c->id = i;
		c->core = make_core(argv[1], c->video);
		if (!c->core) { CHECK(0, "create core"); return 2; }
		c->user.sleep = coopSleep; c->user.wake = coopWake;
		c->user.requestedId = coopRequestedId; c->user.playerIdChanged = coopIdChanged;
		GBASIOLockstepDriverCreate(&c->drv, &c->user);
		GBASIOLockstepCoordinatorAttach(&p->coord, &c->drv);
		c->core->setPeripheral(c->core, mPERIPH_GBA_LINK_PORT, &c->drv.d);
	}

	// 1. Warm up: run the linked pair until both cores are GREEN (cable works).
	run_to(p, warmup, 0, 0);
	int g0 = core_green(p->c[0].core), g1 = core_green(p->c[1].core);
	printf("       after %u frames: core0 green=%d (frame %u), core1 green=%d (frame %u)\n",
			warmup, g0, p->c[0].core->frameCounter(p->c[0].core),
			g1, p->c[1].core->frameCounter(p->c[1].core));
	CHECK(g0 && g1, "linked pair reaches GREEN (local lockstep cable works)");

	// 2. Snapshot both cores (single-threaded ⇒ this is a quiescent, consistent point).
	size_t l0, l1;
	uint8_t* s0 = snap(p->c[0].core, &l0);
	uint8_t* s1 = snap(p->c[1].core, &l1);
	printf("       snapshot sizes: core0 %zu B, core1 %zu B\n", l0, l1);

	// 3. Reference forward run over the window → end hashes (savestate + game RAM).
	run_to(p, window, 0, 0);
	uint64_t h0a = hash_core(p->c[0].core), h1a = hash_core(p->c[1].core);
	uint64_t r0a = hash_ram(p->c[0].core), r1a = hash_ram(p->c[1].core);

	// 4. Restore both + re-run the SAME window → end hashes again.
	unsnap(p->c[0].core, s0, l0);
	unsnap(p->c[1].core, s1, l1);
	run_to(p, window, 0, 0);
	uint64_t h0b = hash_core(p->c[0].core), h1b = hash_core(p->c[1].core);
	uint64_t r0b = hash_ram(p->c[0].core), r1b = hash_ram(p->c[1].core);

	printf("       savestate core0: %016llx vs %016llx\n", (unsigned long long) h0a, (unsigned long long) h0b);
	printf("       savestate core1: %016llx vs %016llx\n", (unsigned long long) h1a, (unsigned long long) h1b);
	printf("       game-RAM   core0: %016llx vs %016llx\n", (unsigned long long) r0a, (unsigned long long) r0b);
	printf("       game-RAM   core1: %016llx vs %016llx\n", (unsigned long long) r1a, (unsigned long long) r1b);
	CHECK(r0a == r0b, "core0: game RAM after resim is BIT-IDENTICAL");
	CHECK(r1a == r1b, "core1: game RAM after resim is BIT-IDENTICAL");
	CHECK(core_green(p->c[0].core) && core_green(p->c[1].core), "both cores still GREEN after resim");

	free(s0); free(s1);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
