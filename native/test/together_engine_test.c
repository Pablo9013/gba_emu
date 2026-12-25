// together_engine_test.c — v2.2 I2: exercise the gba_together engine (FIXED INPUT DELAY) as two
// peers. Peer A (localPlayer 0) and peer B (localPlayer 1) each run both consoles locally and
// exchange only per-frame inputs over a simulated network with `lag` frames of delay: each step's
// gba_together_pending_send() is delivered to the other peer `lag` ticks later (exactly how the
// real bridge forwards it). They must stay BIT-IDENTICAL (committed EWRAM+IWRAM hash) at every
// frame both have simulated. Uses keylinkdata (cable payload depends on input — the case that
// broke rollback) AND keylink; a mispredict/rollback can no longer exist, so input-dependent
// transfers are now safe by construction.

#include "../gba_together.h"
#include <mgba/core/log.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)
static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };
static uint32_t lcg(uint32_t* s) { *s = *s * 1664525u + 1013904223u; return *s; }

// A simple delayed-delivery FIFO: a message sent at tick T is delivered at tick T+lag.
struct Wire { int dt[8192]; uint32_t f[8192]; uint16_t k[8192]; int head, tail; };
static void wire_push(struct Wire* w, int dt, uint32_t f, uint16_t k) {
	w->dt[w->tail] = dt; w->f[w->tail] = f; w->k[w->tail] = k; w->tail = (w->tail + 1) % 8192;
}

static void run(const char* rom, int N, int D, int lag, int ratePct) {
	printf("--- engine two-peer (fixed delay): N=%d D=%d netlag=%d live-input~%d%% ---\n", N, D, lag, ratePct);
	GbaTogether* A = gba_together_create(rom, NULL, rom, NULL, 0, D);
	GbaTogether* B = gba_together_create(rom, NULL, rom, NULL, 1, D);
	if (!A || !B) { CHECK(0, "create both engine peers"); return; }

	uint16_t* liveA = malloc(sizeof(uint16_t) * N);
	uint16_t* liveB = malloc(sizeof(uint16_t) * N);
	uint32_t r1 = 0x1234, r2 = 0x9abc; uint16_t ca = 0, cb = 0;
	for (int i = 0; i < N; ++i) {
		if ((int) (lcg(&r1) % 100) < ratePct) ca = (uint16_t) (lcg(&r1) & 0x3FF);
		if ((int) (lcg(&r2) % 100) < ratePct) cb = (uint16_t) (lcg(&r2) & 0x3FF);
		liveA[i] = ca; liveB[i] = cb;
	}

	uint64_t* hA = calloc(N + 64, sizeof(uint64_t)); char* gotA = calloc(N + 64, 1);
	uint64_t* hB = calloc(N + 64, sizeof(uint64_t)); char* gotB = calloc(N + 64, 1);
	static struct Wire toA, toB; // static: big; zero-init
	toA.head = toA.tail = toB.head = toB.tail = 0;

	int stalls = 0;
	for (int t = 0; t < N; ++t) {
		// deliver inputs that have arrived by tick t.
		while (toA.head != toA.tail && toA.dt[toA.head] <= t) {
			gba_together_add_remote_input(A, toA.f[toA.head], toA.k[toA.head]); toA.head = (toA.head + 1) % 8192;
		}
		while (toB.head != toB.tail && toB.dt[toB.head] <= t) {
			gba_together_add_remote_input(B, toB.f[toB.head], toB.k[toB.head]); toB.head = (toB.head + 1) % 8192;
		}
		uint16_t ia = liveA[t < N ? t : N - 1], ib = liveB[t < N ? t : N - 1];
		int ra = gba_together_step(A, ia);
		int rb = gba_together_step(B, ib);
		if (ra < 0 || rb < 0) stalls++;
		if (ra >= 0) {
			uint32_t f; uint16_t k; gba_together_pending_send(A, &f, &k); wire_push(&toB, t + lag, f, k);
			if (ra < N + 64) { hA[ra] = gba_together_committed_hash(A); gotA[ra] = 1; }
		}
		if (rb >= 0) {
			uint32_t f; uint16_t k; gba_together_pending_send(B, &f, &k); wire_push(&toA, t + lag, f, k);
			if (rb < N + 64) { hB[rb] = gba_together_committed_hash(B); gotB[rb] = 1; }
		}
	}

	int checks = 0, mism = 0, firstBad = -1;
	for (int f = 0; f < N + 64; ++f) {
		if (gotA[f] && gotB[f]) { checks++; if (hA[f] != hB[f]) { mism++; if (firstBad < 0) firstBad = f; } }
	}
	printf("       frames A=%u B=%u; checks=%d mism=%d firstBad=%d stalls=%d\n",
			gba_together_head_frame(A), gba_together_head_frame(B), checks, mism, firstBad, stalls);
	CHECK(checks > 0, "frames compared");
	CHECK(mism == 0, "two peers bit-identical at every common frame");

	free(liveA); free(liveB); free(hA); free(gotA); free(hB); free(gotB);
	gba_together_destroy(A); gba_together_destroy(B);
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s rom [N]\n", argv[0]); return 2; }
	int N = argc >= 3 ? atoi(argv[2]) : 1200;
	printf("=== Together I2: gba_together engine (fixed input delay), two peers ===\n");
	run(argv[1], N, 2, 0, 20);  // no net lag
	run(argv[1], N, 2, 1, 20);  // 1-frame lag
	run(argv[1], N, 3, 2, 50);  // 2-frame lag, heavy input churn
	run(argv[1], N, 4, 3, 50);  // 3-frame lag
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
