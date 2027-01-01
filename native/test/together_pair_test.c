// together_pair_test.c — regression check for a REAL two-different-ROM pair (FireRed console A
// + LeafGreen console B), fresh saves, idle input. Every other desktop test so far has used the
// SAME rom for both A and B slots; this directly matches tonight's live two-device scenario
// (found 2026-12-18: 100% immediate desync, fresh saves, RTC fix in place, title screen idle)
// to see if it reproduces on desktop where it can actually be inspected.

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

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 3) { fprintf(stderr, "usage: %s fireRed.gba leafGreen.gba [N]\n", argv[0]); return 2; }
	const char* romA = argv[1];
	const char* romB = argv[2];
	int N = argc >= 4 ? atoi(argv[3]) : 180;

	printf("=== Together pair test: REAL two-different-ROM pair, fresh saves, idle ===\n");
	printf("    romA (console A/host)=%s  romB (console B/join)=%s  N=%d\n", romA, romB, N);

	// Two peers, same pair of DIFFERENT ROMs, fresh saves, zero input (matches "both fresh,
	// title screen idle" from the live run).
	GbaTogether* H = gba_together_create(romA, NULL, romB, NULL, 0, 2);
	GbaTogether* J = gba_together_create(romA, NULL, romB, NULL, 1, 2);
	if (!H || !J) { CHECK(0, "create both engine peers"); return 1; }

	int checks = 0, mism = 0, firstMismatch = -1;
	for (int i = 0; i < N; ++i) {
		gba_together_add_remote_input(H, (uint32_t) i, 0);
		gba_together_add_remote_input(J, (uint32_t) i, 0);
		gba_together_step(H, 0);
		gba_together_step(J, 0);
		uint32_t fh = gba_together_confirmed_frame(H), fj = gba_together_confirmed_frame(J);
		if (fh == fj && fh > 0) {
			checks++;
			uint64_t hh = gba_together_committed_hash(H), hj = gba_together_committed_hash(J);
			if (hh != hj) { mism++; if (firstMismatch < 0) firstMismatch = (int) fh; }
		}
	}
	printf("    checks=%d mism=%d first_mismatch_at_confirmed_frame=%d\n", checks, mism, firstMismatch);
	CHECK(checks > 0, "confirmed frames compared");
	CHECK(mism == 0, "two peers bit-identical with a REAL two-different-ROM pair");

	gba_together_destroy(H); gba_together_destroy(J);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
