// together_fingerprint.c — offline determinism fingerprint for ONE device.
//
// Runs the Together engine (gba_together.c — same warmup, same frozen RTC, same cores the real
// app uses) entirely locally: both consoles, zero input, remote-input = 0 every frame. Prints
// the committed EWRAM+IWRAM hash at a cadence. Run the SAME build on two devices and diff the
// output: identical hashes => the engine is bit-identical across those devices; a divergence
// point => the emulation itself is non-deterministic between them (no network/save-sync/timing
// involved, so those are excluded). Built for arm64 (bench_android) + desktop.
//
//   together_fingerprint <romA> <romB> [frames]

#include "../gba_together.h"
#include <mgba/core/log.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 3) { fprintf(stderr, "usage: %s <romA> <romB> [frames] [localPlayer]\n", argv[0]); return 2; }
	const char* romA = argv[1];
	const char* romB = argv[2];
	int N = argc >= 4 ? atoi(argv[3]) : 240;
	int localPlayer = argc >= 5 ? atoi(argv[4]) : 0;
	const char* saveA = argc >= 6 && argv[5][0] ? argv[5] : NULL;
	const char* saveB = argc >= 7 && argv[6][0] ? argv[6] : NULL;

	GbaTogether* e = gba_together_create(romA, saveA, romB, saveB, localPlayer, 2);
	if (!e) { fprintf(stderr, "create failed\n"); return 2; }

	printf("=== fingerprint romA=%s romB=%s frames=%d localPlayer=%d ===\n", romA, romB, N, localPlayer);
	for (int i = 0; i < N; ++i) {
		gba_together_add_remote_input(e, (uint32_t) i, 0);
		gba_together_step(e, 0);
		uint32_t conf = gba_together_confirmed_frame(e);
		if (conf > 0 && (conf - 1) % 30 == 0) {
			// print each newly-reached 30-frame checkpoint once
			static int lastPrinted = -1;
			int cf = (int) conf - 1;
			if (cf > lastPrinted) {
				lastPrinted = cf;
				printf("frame %4d  hash %016llx\n", cf,
						(unsigned long long) gba_together_committed_hash(e));
			}
		}
	}
	gba_together_destroy(e);
	printf("done\n");
	return 0;
}
