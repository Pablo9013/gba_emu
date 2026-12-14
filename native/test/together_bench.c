// together_bench.c — v2.2 Together netplay, Phase I1: on-device PERF measurement.
//
// Measures the wall-clock cost of the production real-time loop: run BOTH cores one frame
// (the local lockstep pair, §16.4), snapshot the pair into the rollback ring, and — when a
// late remote input arrives mispredicted — restore + silently re-sim (§16.5). No network and
// no per-frame hashing here (those aren't in the hot path); the remote input is simulated
// locally with a fixed delay D and mispredict rate, so this isolates the CPU question:
// can the phone sustain ~59.7 fps with two cores + occasional resim, and how bad is the
// worst (rollback) frame? Cross-compiled for arm64 and run on the A35 via `adb shell`.
//
// Build (desktop): -DGBA_BRIDGE_TESTS=ON. Run: together_bench keylink.gba [seconds] [delayD] [mispredict%]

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
#include <time.h>

#define SCREEN_W 240
#define SCREEN_H 160
#define RB_FLAGS (SAVESTATE_SAVEDATA | SAVESTATE_RTC)
#define RING 24
#define FPS 59.727

static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

static double now_ms(void) {
	struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double) ts.tv_sec * 1000.0 + (double) ts.tv_nsec / 1e6;
}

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
		if (++guard > 50000000L) break;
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
static void save(struct mCore* core, uint8_t** buf, size_t* cap, size_t* len) {
	struct VFile* vf = VFileMemChunk(NULL, 0);
	mCoreSaveStateNamed(core, vf, RB_FLAGS);
	ssize_t sz = vf->size(vf);
	if ((size_t) sz > *cap) { *buf = realloc(*buf, (size_t) sz); *cap = (size_t) sz; }
	vf->seek(vf, 0, SEEK_SET); vf->read(vf, *buf, (size_t) sz); vf->close(vf);
	*len = (size_t) sz;
}
static void load(struct mCore* core, const uint8_t* buf, size_t len) {
	struct VFile* vf = VFileFromConstMemory(buf, len);
	mCoreLoadStateNamed(core, vf, SAVESTATE_RTC);
	vf->close(vf);
}
// WORKAROUND for an mGBA lockstep bug: its save/load serialization leaks one event from
// each player's free-list per cycle (GBASIOLockstepPlayerSleep/LoadState), so under
// sustained rollback the free-list drains to NULL and _enqueueEvent SEGVs (lockstep.c:887).
// We never edit mGBA. Instead, because the coordinator + player structs live at STABLE
// addresses for the whole session (attached once; events live in player->buffer[], and all
// freeList/queue/next pointers are intra-player), we raw-snapshot/restore the live lockstep
// state ourselves and overwrite whatever mGBA's (buggy) deserialize did after each load.
typedef struct {
	uint8_t coord[sizeof(struct GBASIOLockstepCoordinator)];
	uint8_t pl[2][sizeof(struct GBASIOLockstepPlayer)];
} LockRaw;
static struct GBASIOLockstepCoordinator* g_coord;
static struct GBASIOLockstepPlayer* g_pl[2];
static void lock_capture(LockRaw* r) {
	memcpy(r->coord, g_coord, sizeof(*g_coord));
	memcpy(r->pl[0], g_pl[0], sizeof(struct GBASIOLockstepPlayer));
	memcpy(r->pl[1], g_pl[1], sizeof(struct GBASIOLockstepPlayer));
}
static void lock_restore(const LockRaw* r) {
	memcpy(g_coord, r->coord, sizeof(*g_coord));
	memcpy(g_pl[0], r->pl[0], sizeof(struct GBASIOLockstepPlayer));
	memcpy(g_pl[1], r->pl[1], sizeof(struct GBASIOLockstepPlayer));
}

typedef struct { uint8_t* s0; size_t cap0, len0; uint8_t* s1; size_t cap1, len1; LockRaw lk; } Slot;
static void slot_save(Slot* r, Pair* p) {
	save(p->c[0].core, &r->s0, &r->cap0, &r->len0);
	save(p->c[1].core, &r->s1, &r->cap1, &r->len1);
	lock_capture(&r->lk);
}
static void slot_load(Slot* r, Pair* p) {
	load(p->c[0].core, r->s0, r->len0);
	load(p->c[1].core, r->s1, r->len1);
	lock_restore(&r->lk); // undo mGBA's lossy lockstep deserialize with our exact copy
}

static uint32_t lcg(uint32_t* s) { *s = *s * 1664525u + 1013904223u; return *s; }
static void gen_inputs(uint16_t* in, int N, int ratePct, uint32_t* rng) {
	uint16_t cur = 0;
	for (int i = 0; i < N; ++i) {
		if ((int) (lcg(rng) % 100) < ratePct) cur = (uint16_t) (lcg(rng) & 0x3FF);
		in[i] = cur;
	}
}
static int cmp_d(const void* a, const void* b) {
	double x = *(const double*) a, y = *(const double*) b;
	return x < y ? -1 : x > y ? 1 : 0;
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s keylink.gba [seconds] [delayD] [mispredict%%]\n", argv[0]); return 2; }
	int seconds = argc >= 3 ? atoi(argv[2]) : 60;
	int D = argc >= 4 ? atoi(argv[3]) : 3;
	int ratePct = argc >= 5 ? atoi(argv[4]) : 15;
	int N = (int) (seconds * FPS);
	if (N < 1) N = 1;

	printf("=== Together Phase I1 perf: two cores + rollback ===\n");
	printf("    rom=%s  seconds=%d (N=%d frames)  delay=%d fr  mispredict~%d%%\n",
			argv[1], seconds, N, D, ratePct);

	Pair* p = calloc(1, sizeof(*p));
	GBASIOLockstepCoordinatorInit(&p->coord);
	for (int i = 0; i < 2; ++i) {
		Core* c = &p->c[i]; c->id = i;
		c->core = make_core(argv[1], c->video);
		if (!c->core) { fprintf(stderr, "core %d load failed\n", i); return 2; }
		c->user.sleep = coopSleep; c->user.wake = coopWake;
		c->user.requestedId = coopRequestedId; c->user.playerIdChanged = coopIdChanged;
		GBASIOLockstepDriverCreate(&c->drv, &c->user);
		GBASIOLockstepCoordinatorAttach(&p->coord, &c->drv);
		c->core->setPeripheral(c->core, mPERIPH_GBA_LINK_PORT, &c->drv.d);
	}
	// Stable handles for the raw lockstep snapshot/restore workaround.
	g_coord = &p->coord;
	for (int i = 0; i < 2; ++i) g_pl[i] = TableLookup(&p->coord.players, p->c[i].drv.lockstepId);
	if (!g_pl[0] || !g_pl[1]) { fprintf(stderr, "lockstep player lookup failed\n"); return 2; }

	for (int f = 0; f < 180; ++f) run_one(p, 0, 0);
	// GREEN is the keylink link ROM's "linked" signal; a real game shows its title/intro
	// instead, so this is informational only — the perf measurement runs regardless.
	if (!(core_green(p->c[0].core) && core_green(p->c[1].core)))
		fprintf(stderr, "note: not GREEN after warmup (normal for a real game; continuing)\n");
	uint8_t *w0 = NULL, *w1 = NULL; size_t wc0 = 0, wl0 = 0, wc1 = 0, wl1 = 0;
	save(p->c[0].core, &w0, &wc0, &wl0); save(p->c[1].core, &w1, &wc1, &wl1);
	LockRaw wlk; lock_capture(&wlk); // lockstep baseline for the f==0 rollback

	uint16_t* localIn = malloc(sizeof(uint16_t) * N);
	uint16_t* remoteIn = malloc(sizeof(uint16_t) * N);
	uint16_t* used = malloc(sizeof(uint16_t) * N);
	double* frameMs = malloc(sizeof(double) * N);
	static Slot ring[RING];
	uint32_t rng = 0xBEEF1234u;
	gen_inputs(localIn, N, ratePct, &rng);
	gen_inputs(remoteIn, N, ratePct, &rng);

	// Production real-time loop. Head stays D frames ahead of the confirmed frontier;
	// each displayed frame = advance head 1 (+snapshot), then confirm frame (t-D),
	// rolling back + re-simming t-D..t on a mispredict. We time the whole per-frame job.
	int confirmedRemote = 0;
	uint32_t rollbacks = 0; uint64_t resimFrames = 0;
	double worst = 0; int worstAt = -1;
	for (int t = 0; t < N; ++t) {
		double t0 = now_ms();
		uint16_t pred = confirmedRemote > 0 ? remoteIn[confirmedRemote - 1] : 0;
		run_one(p, localIn[t], pred);
		slot_save(&ring[t % RING], p);
		used[t] = pred;
		int f = t - D;
		if (f >= 0) {
			if (used[f] != remoteIn[f]) {
				rollbacks++;
				if (f == 0) { load(p->c[0].core, w0, wl0); load(p->c[1].core, w1, wl1); lock_restore(&wlk); }
				else slot_load(&ring[(f - 1) % RING], p);
				for (int h = f; h <= t; ++h) {
					uint16_t r = remoteIn[f]; // f confirmed; f+1..t re-predict = repeat-last-confirmed
					run_one(p, localIn[h], r);
					slot_save(&ring[h % RING], p);
					used[h] = r;
					resimFrames++;
				}
			}
			confirmedRemote = f + 1;
		}
		double dt = now_ms() - t0;
		frameMs[t] = dt;
		if (dt > worst) { worst = dt; worstAt = t; }
	}

	// Stats.
	double sum = 0; for (int t = 0; t < N; ++t) sum += frameMs[t];
	double avg = sum / N;
	double* sorted = malloc(sizeof(double) * N);
	memcpy(sorted, frameMs, sizeof(double) * N);
	qsort(sorted, N, sizeof(double), cmp_d);
	double med = sorted[N / 2], p95 = sorted[(int) (N * 0.95)], p99 = sorted[(int) (N * 0.99)];
	int over = 0; for (int t = 0; t < N; ++t) if (frameMs[t] > 16.7) over++;

	printf("\n--- RESULT (%d frames @ delay %d, mispredict~%d%%) ---\n", N, D, ratePct);
	printf("  per-frame ms: avg %.2f  median %.2f  p95 %.2f  p99 %.2f  worst %.2f (frame %d)\n",
			avg, med, p95, p99, worst, worstAt);
	printf("  sustainable fps (1000/avg, capped): %.1f / %.1f\n",
			avg > 0 && 1000.0 / avg < FPS ? 1000.0 / avg : FPS, FPS);
	printf("  frames over 16.7ms budget: %d / %d (%.1f%%)\n", over, N, 100.0 * over / N);
	printf("  rollbacks: %u (%.1f%% of frames); total resim frames: %llu (avg depth %.2f)\n",
			rollbacks, 100.0 * rollbacks / N, (unsigned long long) resimFrames,
			rollbacks ? (double) resimFrames / rollbacks : 0.0);
	printf("  snapshot size: core0 %zu B, core1 %zu B (ring %d => %.1f MB)\n",
			wl0, wl1, RING, (double) (wl0 + wl1) * RING / (1024 * 1024));

	free(w0); free(w1); free(localIn); free(remoteIn); free(used); free(frameMs); free(sorted);
	printf("\ndone\n");
	return 0;
}
