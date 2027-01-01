// together_rtc_race_test.c — targeted regression for the RTC wall-clock desync (found on a
// real two-device run, 2026-12-18; docs §17 I2.5). Before the fix, each console's RTC chip
// (mGBA gpio.c _rtcUpdateClock) fell back to time(0) — the HOST's real wall clock — whenever
// no custom mRTCSource was registered. Two engine peers created back-to-back in the SAME
// process (as every other desktop test does) almost always land in the same wall-clock
// SECOND, masking the bug; two physically separate devices never have that luck.
//
// This test creates peer A, sleeps across a real wall-clock second boundary, THEN creates
// peer B — directly reproducing "two devices with different real-time clocks" within a single
// process. Confirms the fixed RTC (gba_together.c TOGETHER_FIXED_EPOCH) holds both peers
// bit-identical despite the deliberate timing gap; would very likely have failed before the fix.

#include "../gba_together.h"
#include <mgba/core/log.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)
static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

static void sleep_ms(int ms) { struct timespec t = { ms / 1000, (long) (ms % 1000) * 1000000L }; nanosleep(&t, NULL); }

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s realRTCgame.gba [N]\n", argv[0]); return 2; }
	const char* rom = argv[1];
	int N = argc >= 3 ? atoi(argv[2]) : 120;

	printf("=== RTC wall-clock race regression (deliberate cross-second gap) ===\n");
	time_t t0 = time(NULL);
	GbaTogether* A = gba_together_create(rom, NULL, rom, NULL, 0, 3);
	// Sleep across at least one real wall-clock second boundary — reproduces two physically
	// separate devices creating their engines at genuinely different real moments.
	sleep_ms(1600);
	GbaTogether* B = gba_together_create(rom, NULL, rom, NULL, 1, 3);
	time_t t1 = time(NULL);
	printf("    peer A created at t=%lld, peer B at t=%lld (gap %llds, real wall clock)\n",
			(long long) t0, (long long) t1, (long long) (t1 - t0));
	if (!A || !B) { CHECK(0, "create both engine peers"); return 1; }

	int checks = 0, mism = 0;
	for (int i = 0; i < N; ++i) {
		gba_together_add_remote_input(A, (uint32_t) i, 0);
		gba_together_add_remote_input(B, (uint32_t) i, 0);
		gba_together_step(A, 0);
		gba_together_step(B, 0);
		uint32_t fa = gba_together_confirmed_frame(A), fb = gba_together_confirmed_frame(B);
		if (fa == fb && fa > 0) {
			checks++;
			if (gba_together_committed_hash(A) != gba_together_committed_hash(B)) mism++;
		}
	}
	printf("    checks=%d mism=%d\n", checks, mism);
	CHECK(checks > 0, "confirmed frames compared");
	CHECK(mism == 0, "two peers bit-identical DESPITE being created at different real wall-clock moments");

	gba_together_destroy(A); gba_together_destroy(B);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
