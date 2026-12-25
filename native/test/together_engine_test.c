// together_engine_test.c — v2.2 I2.1: exercise the gba_together bridge engine as two peers.
//
// Two GbaTogether instances (localPlayer 0 and 1) run the same two consoles, exchanging
// per-frame inputs with a simulated network lag (remote input arrives L frames late, so the
// engine predicts + rolls back). Verifies they stay bit-identical (committed EWRAM+IWRAM
// hash) every confirmed frame, with rollbacks actually exercised. Uses the keylink ROM
// (folds input into RAM, so mispredicts genuinely diverge — a real desync oracle).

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

static void run(const char* rom, int N, int D, int lag, int ratePct) {
	printf("--- engine two-peer: N=%d delay=%d netlag=%d mispredict~%d%% ---\n", N, D, lag, ratePct);
	GbaTogether* A = gba_together_create(rom, NULL, rom, NULL, 0, D);
	GbaTogether* B = gba_together_create(rom, NULL, rom, NULL, 1, D);
	if (!A || !B) { CHECK(0, "create both engine peers"); return; }

	uint16_t* inA = malloc(sizeof(uint16_t) * N);
	uint16_t* inB = malloc(sizeof(uint16_t) * N);
	uint32_t r1 = 0x1234, r2 = 0x9abc; uint16_t ca = 0, cb = 0;
	for (int i = 0; i < N; ++i) {
		if ((int) (lcg(&r1) % 100) < ratePct) ca = (uint16_t) (lcg(&r1) & 0x3FF);
		if ((int) (lcg(&r2) % 100) < ratePct) cb = (uint16_t) (lcg(&r2) & 0x3FF);
		inA[i] = ca; inB[i] = cb;
	}

	int delA = 0, delB = 0, checks = 0, mism = 0, stalls = 0;
	for (int t = 0; t < N; ++t) {
		int upto = t - lag;
		while (delA <= upto) { gba_together_add_remote_input(A, (uint32_t) delA, inB[delA]); delA++; }
		while (delB <= upto) { gba_together_add_remote_input(B, (uint32_t) delB, inA[delB]); delB++; }
		if (gba_together_step(A, inA[t]) < 0) stalls++;
		if (gba_together_step(B, inB[t]) < 0) stalls++;
		uint32_t fa = gba_together_confirmed_frame(A), fb = gba_together_confirmed_frame(B);
		if (fa == fb && fa > 0) {
			checks++;
			if (gba_together_committed_hash(A) != gba_together_committed_hash(B)) mism++;
		}
	}
	printf("       rollbacks A=%u B=%u; resim A=%llu B=%llu; checks=%d mism=%d stalls=%d\n",
			gba_together_rollbacks(A), gba_together_rollbacks(B),
			(unsigned long long) gba_together_resim_frames(A), (unsigned long long) gba_together_resim_frames(B),
			checks, mism, stalls);
	CHECK(checks > 0, "confirmed frames compared");
	CHECK(mism == 0, "two peers bit-identical at every confirmed frame");
	CHECK(gba_together_rollbacks(A) > 0 || ratePct == 0, "rollbacks exercised (mispredicts occurred)");
	CHECK(stalls == 0, "no stalls (delay covers the net lag)");

	free(inA); free(inB);
	gba_together_destroy(A); gba_together_destroy(B);
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s keylink.gba [N]\n", argv[0]); return 2; }
	int N = argc >= 3 ? atoi(argv[2]) : 120;
	printf("=== Together I2.1: gba_together engine, two peers ===\n");
	run(argv[1], N, 3, 2, 0); // control: no mispredict (isolates ROM nondeterminism from rollback bugs)
	run(argv[1], N, 3, 2, 5);
	run(argv[1], N, 3, 2, 20);
	run(argv[1], N, 4, 3, 50);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
