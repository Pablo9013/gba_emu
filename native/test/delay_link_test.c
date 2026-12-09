// delay_link_test.c — v2.x fixed-delay link spike, Phase A (branch spike/delay-link).
//
// Does a deterministic, symmetric, no-speculation link survive a fixed input-delay D
// (each side receives the partner's word from D transfers earlier)? This runs the real
// local link (two cores, mGBA lockstep coordinator) with gba_link_set_delay(D) on both
// sides and reports, per ROM and per D, whether the link reaches/holds phase and keeps
// both cores running. It is the desktop half of Phase A (step 2); the on-phone real-game
// test (step 3) uses the SAME gba_link_set_delay mechanism.
//
// Oracles:
//   multi.gba  — plain link ROM: paints GREEN once it has received ANY partner word. It
//                does NOT check counter continuity, so it tolerates a delayed stream — a
//                LIVENESS oracle (is the mechanism delivering real data + keeping the link
//                alive under delay, no hang/stall?).
//   strict.gba, rbvar.gba — counter-verify ROMs: seed on the first received word, then
//                require every later word == prev+1, latching RED forever on any break. In
//                STEADY STATE a delayed counter is still +1-continuous, but the one-time
//                ramp-in at transfer D is a discontinuity these ROMs cannot absorb (they
//                have no "neutral input" concept a real game's handshake provides). So
//                these are reported as a strict in-phase oracle, startup included.
//
// Build: -DGBA_BRIDGE_TESTS=ON ; run: delay_link_test strict.gba rbvar.gba workdir [multi.gba]

#include "../gba_bridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)

static void sleep_ms(long ms) { struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L }; nanosleep(&ts, NULL); }

static int center_is_green(GbaEmu* emu) {
	uint32_t seq = 0;
	const uint32_t* fb = gba_acquire_frame(emu, &seq);
	if (!fb) return -1;
	const uint8_t* p = (const uint8_t*) &fb[80 * GBA_SCREEN_WIDTH + 120];
	return p[1] > 200 && p[0] < 40 && p[2] < 40;
}
static int wait_both_green(GbaEmu* a, GbaEmu* b, int timeout_ms) {
	for (int i = 0; i < timeout_ms / 10; ++i) {
		if (center_is_green(a) == 1 && center_is_green(b) == 1) return 1;
		sleep_ms(10);
	}
	return 0;
}
static GbaEmu* start_rom(const char* rom, const char* save) {
	GbaEmu* emu = gba_create();
	if (!emu || gba_load_rom(emu, rom) != GBA_OK ||
			gba_load_save(emu, save) != GBA_OK || gba_start(emu) != GBA_OK) return NULL;
	return emu;
}

// One (ROM, D) cell: link two cores with delay D on both; report reached-green,
// green dropouts over a soak, and that both cores keep running. Returns 1 if the cell
// is "in phase" (reached green and zero dropouts).
#define ATTEMPTS 3
static int run_cell(const char* label, const char* rom, const char* workdir, int D) {
	char saveA[1024], saveB[1024];
	snprintf(saveA, sizeof(saveA), "%s/delay_%s_%d_A.sav", workdir, label, D);
	snprintf(saveB, sizeof(saveB), "%s/delay_%s_%d_B.sav", workdir, label, D);

	GbaEmu *a = NULL, *b = NULL; GbaLink* link = NULL;
	int green = 0, attempt = 0;
	for (; attempt < ATTEMPTS && !green; ++attempt) {
		a = start_rom(rom, saveA); b = start_rom(rom, saveB);
		if (!a || !b) { printf("  FAIL %s D=%d: create cores\n", label, D); ++failures; return 0; }
		gba_link_set_delay(a, D); // active from the first transfer; buffer reset at attach
		gba_link_set_delay(b, D);
		link = gba_link_local_create(a, b);
		int players = 0;
		for (int i = 0; link && i < 300 && players < 2; ++i) { players = gba_link_players(link); sleep_ms(10); }
		green = link && players == 2 && wait_both_green(a, b, 5000);
		if (!green) {
			if (link) gba_link_destroy(link);
			gba_destroy(a); gba_destroy(b); a = b = NULL; link = NULL;
		}
	}
	int dropouts = 0; uint32_t fA0 = 0, fB0 = 0, fA1 = 0, fB1 = 0;
	if (green) {
		fA0 = gba_frame_count(a); fB0 = gba_frame_count(b);
		for (int i = 0; i < 300; ++i) { // ~3s soak
			sleep_ms(10);
			if (center_is_green(a) != 1 || center_is_green(b) != 1) ++dropouts;
		}
		fA1 = gba_frame_count(a); fB1 = gba_frame_count(b);
	}
	int running = green && (fA1 - fA0 > 120) && (fB1 - fB0 > 120);
	printf("    D=%-3d | delay set %d/%d | %-10s | dropouts %3d/300 | frames A+%u B+%u\n",
			D, gba_link_delay(a ? a : b), D, green ? (dropouts == 0 ? "GREEN" : "GREEN(dips)") : "NO-GREEN",
			green ? dropouts : 0, green ? (fA1 - fA0) : 0, green ? (fB1 - fB0) : 0);
	if (link) gba_link_destroy(link);
	if (a) gba_destroy(a); if (b) gba_destroy(b);
	return green && dropouts == 0 && running;
}

static void run_rom(const char* label, const char* rom, const char* workdir, int isLiveness) {
	printf("==================== %s (%s) ====================\n", label, rom);
	int Ds[4] = { 0, 9, 18, 27 };
	int pass[4];
	for (int i = 0; i < 4; ++i) pass[i] = run_cell(label, rom, workdir, Ds[i]);
	// D=0 is the control: it MUST be in phase (this is just the shipped link).
	CHECK(pass[0], "D=0 control: link reaches and holds phase (shipped behaviour)");
	// For D>0 we assert nothing hard here (the pass/fail table above is the deliverable);
	// a liveness ROM should additionally hold green at every D (mechanism keeps delivering).
	if (isLiveness) {
		CHECK(pass[1] && pass[2] && pass[3],
				"liveness ROM holds phase at D=9/18/27 (delayed real words keep flowing)");
	}
	printf("       summary %s: D0=%s D9=%s D18=%s D27=%s\n", label,
			pass[0] ? "PASS" : "fail", pass[1] ? "PASS" : "fail",
			pass[2] ? "PASS" : "fail", pass[3] ? "PASS" : "fail");
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	if (argc < 4) {
		fprintf(stderr, "usage: %s strict.gba rbvar.gba workdir [multi.gba]\n", argv[0]);
		return 2;
	}
	const char* strict = argv[1];
	const char* rbvar = argv[2];
	const char* workdir = argv[3];
	const char* multi = argc >= 5 ? argv[4] : NULL;
	if (multi) run_rom("multi(liveness)", multi, workdir, 1);
	run_rom("strict", strict, workdir, 0);
	run_rom("rbvar", rbvar, workdir, 0);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
