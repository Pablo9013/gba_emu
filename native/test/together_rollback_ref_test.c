// together_rollback_ref_test.c — localize the input-dependent-transfer rollback desync.
// Two engines, SAME localPlayer (0), SAME inputs. REF gets remote input with 0 lag (never
// speculates, never rolls back) = ground truth. SPEC gets it L frames late (speculates +
// rolls back). If their committed hashes ever differ, the rollback resim is wrong (not just a
// two-peer artifact). Prints the FIRST diverging confirmed frame. Use keylinkdata (cable
// payload depends on input) to trip it.

#include "../gba_together.h"
#include <mgba/core/log.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static void sl(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = sl };
static uint32_t lcg(uint32_t* s) { *s = *s * 1664525u + 1013904223u; return *s; }
extern void gba_together_committed_probe(GbaTogether*, uint64_t[6]);

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s rom [N] [lag] [ratePct]\n", argv[0]); return 2; }
	const char* rom = argv[1];
	int N = argc > 2 ? atoi(argv[2]) : 1000;
	int lag = argc > 3 ? atoi(argv[3]) : 2;
	int rate = argc > 4 ? atoi(argv[4]) : 20;
	int D = lag + 1;

	GbaTogether* REF = gba_together_create(rom, NULL, rom, NULL, 0, D);
	GbaTogether* SPEC = gba_together_create(rom, NULL, rom, NULL, 0, D);
	GbaTogether* CTRL = gba_together_create(rom, NULL, rom, NULL, 0, D); // 0-lag, NEVER probed mid-run
	if (!REF || !SPEC || !CTRL) { printf("create failed\n"); return 2; }

	uint16_t* inL = malloc(sizeof(uint16_t) * N); // local (player 0) input
	uint16_t* inR = malloc(sizeof(uint16_t) * N); // remote (player 1) input
	uint32_t r1 = 0x1234, r2 = 0x9abc; uint16_t ca = 0, cb = 0;
	for (int i = 0; i < N; ++i) {
		if ((int) (lcg(&r1) % 100) < rate) ca = (uint16_t) (lcg(&r1) & 0x3FF);
		if ((int) (lcg(&r2) % 100) < rate) cb = (uint16_t) (lcg(&r2) & 0x3FF);
		inL[i] = ca; inR[i] = cb;
	}

	// committed_hash() hashes each engine's OWN lastConfirmed frame, and the two engines confirm
	// at different rates — so record REF's hash keyed by frame, then compare SPEC against the SAME
	// frame. refHash[f] = REF's committed state at frame f (ground truth, no speculation).
	uint64_t (*refP)[6] = calloc(N, sizeof(*refP));
	char* refHave = calloc(N, 1);
	int refDel = 0, specDel = 0, firstBad = -1, checks = 0, mism = 0;
	int refLast = -1, specLast = -1;
	for (int t = 0; t < N; ++t) {
		while (refDel <= t) {
			gba_together_add_remote_input(REF, (uint32_t) refDel, inR[refDel]);
			gba_together_add_remote_input(CTRL, (uint32_t) refDel, inR[refDel]);
			refDel++;
		}
		int upto = t - lag;
		while (specDel <= upto) { gba_together_add_remote_input(SPEC, (uint32_t) specDel, inR[specDel]); specDel++; }
		gba_together_step(REF, inL[t]);
		gba_together_step(CTRL, inL[t]);
		gba_together_step(SPEC, inL[t]);
		int rc = (int) gba_together_confirmed_frame(REF) - 1;
		if (rc > refLast && rc >= 0 && rc < N) { refLast = rc; gba_together_committed_probe(REF, refP[rc]); refHave[rc] = 1; }
		int sc = (int) gba_together_confirmed_frame(SPEC) - 1;
		if (sc > specLast && sc >= 0 && sc < N && refHave[sc]) {
			specLast = sc; checks++;
			uint64_t sp[6]; gba_together_committed_probe(SPEC, sp);
			int bad = 0; for (int i = 0; i < 4; ++i) if (sp[i] != refP[sc][i]) bad = 1;
			if (bad) {
				mism++;
				if (firstBad < 0) {
					firstBad = sc;
					static const char* nm[4] = { "c0.EWRAM", "c0.IWRAM", "c1.EWRAM", "c1.IWRAM" };
					printf("  FIRST DIVERGENCE at confirmed frame %d:\n", sc);
					for (int i = 0; i < 4; ++i)
						printf("    %-9s ref=%016llx spec=%016llx %s\n", nm[i],
								(unsigned long long) refP[sc][i], (unsigned long long) sp[i],
								sp[i] != refP[sc][i] ? "<-- DIFF" : "ok");
					printf("    acc c0 ref=%08llx spec=%08llx ; acc c1 ref=%08llx spec=%08llx\n",
							(unsigned long long) refP[sc][4], (unsigned long long) sp[4],
							(unsigned long long) refP[sc][5], (unsigned long long) sp[5]);
				}
			}
		}
	}
	free(refP); free(refHave);

	// Idempotency control: REF was probed (slot_load round-trip) every frame; CTRL never was.
	// If committed_probe perturbs the engine, REF's final state != CTRL's.
	uint64_t rp[6], cp[6];
	gba_together_committed_probe(REF, rp);
	gba_together_committed_probe(CTRL, cp);
	int ctrlDiff = 0; for (int i = 0; i < 4; ++i) if (rp[i] != cp[i]) ctrlDiff = 1;
	printf("  idempotency: REF(probed-every-frame) vs CTRL(probed-once) final %s\n",
			ctrlDiff ? "DIFFER <-- committed_probe/slot_load is NOT idempotent" : "match (restore is idempotent)");
	gba_together_destroy(CTRL);
	printf("rom=%s N=%d lag=%d rate=%d%%: SPEC rollbacks=%u resim=%llu; checks=%d mism=%d firstBadFrame=%d\n",
			rom, N, lag, rate, gba_together_rollbacks(SPEC),
			(unsigned long long) gba_together_resim_frames(SPEC), checks, mism, firstBad);
	free(inL); free(inR);
	gba_together_destroy(REF); gba_together_destroy(SPEC);
	return mism ? 1 : 0;
}
