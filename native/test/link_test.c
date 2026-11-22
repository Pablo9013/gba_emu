// Desktop test for the local link cable (v2.0 M1).
//
// Runs two cores in one process, links them through mGBA's SIO lockstep
// coordinator, and verifies they exchange data correctly over the (virtual)
// link cable for thousands of transfers with no desync, hang, or crash.
//
// The link test ROM (tools/make_test_rom.py --link) enters SIO Multiplayer
// mode, sends (playerId + 1), and paints the screen GREEN once it has received
// the partner's value. So "both screens green" == "the cable works both ways".
//
// Build: cmake -S native -B build -DGBA_BRIDGE_TESTS=ON (see native/test/README).
// Run:   link_test link.gba workdir

#include "../gba_bridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int failures = 0;

#define CHECK(cond, msg) do { \
	if (cond) { printf("  ok   %s\n", msg); } \
	else { printf("  FAIL %s\n", msg); ++failures; } \
} while (0)

static void sleep_ms(long ms) {
	struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
	nanosleep(&ts, NULL);
}

// Center pixel (RGBA8888): 1 green, 0 not, -1 no frame yet.
static int center_is_green(GbaEmu* emu) {
	uint32_t seq = 0;
	const uint32_t* fb = gba_acquire_frame(emu, &seq);
	if (!fb) {
		return -1;
	}
	const uint8_t* p = (const uint8_t*) &fb[80 * GBA_SCREEN_WIDTH + 120];
	return p[1] > 200 && p[0] < 40 && p[2] < 40;
}

// Waits up to timeout_ms for both screens to be green at the same time.
static int wait_both_green(GbaEmu* a, GbaEmu* b, int timeout_ms) {
	for (int i = 0; i < timeout_ms / 10; ++i) {
		if (center_is_green(a) == 1 && center_is_green(b) == 1) {
			return 1;
		}
		sleep_ms(10);
	}
	return 0;
}

static GbaEmu* start_rom(const char* rom, const char* save) {
	GbaEmu* emu = gba_create();
	if (!emu || gba_load_rom(emu, rom) != GBA_OK ||
			gba_load_save(emu, save) != GBA_OK || gba_start(emu) != GBA_OK) {
		return NULL;
	}
	return emu;
}

int main(int argc, char** argv) {
	if (argc < 3) {
		fprintf(stderr, "usage: %s link.gba workdir\n", argv[0]);
		return 2;
	}
	char saveA[1024], saveB[1024];
	snprintf(saveA, sizeof(saveA), "%s/linkA.sav", argv[2]);
	snprintf(saveB, sizeof(saveB), "%s/linkB.sav", argv[2]);

	GbaEmu* a = start_rom(argv[1], saveA);
	GbaEmu* b = start_rom(argv[1], saveB);
	CHECK(a && b, "create + start two linked cores");
	if (!a || !b) {
		return 1;
	}

	// Both run solo first: no partner, so neither goes green.
	sleep_ms(200);
	CHECK(center_is_green(a) != 1 && center_is_green(b) != 1, "solo: not green before linking");
	CHECK(gba_link_player_id(a) == -1, "solo emu reports no link player id");

	// Link them.
	GbaLink* link = gba_link_local_create(a, b);
	CHECK(link != NULL, "create local link");

	// Wait for both sides to attach to the coordinator.
	int players = 0;
	for (int i = 0; i < 200 && players < 2; ++i) {
		players = gba_link_players(link);
		sleep_ms(10);
	}
	CHECK(players == 2, "two players attached to the link");

	// Player ids: a is the clock owner (0), b is the guest (1).
	int idA = -1, idB = -1;
	for (int i = 0; i < 200; ++i) {
		idA = gba_link_player_id(a);
		idB = gba_link_player_id(b);
		if (idA == 0 && idB == 1) {
			break;
		}
		sleep_ms(10);
	}
	CHECK(idA == 0, "player A is the clock owner (id 0)");
	CHECK(idB == 1, "player B is the guest (id 1)");

	// The cable works both ways: both ROMs receive the partner's id -> green.
	CHECK(wait_both_green(a, b, 4000), "both screens turn green (data exchanged both ways)");

	// Sustained play: thousands of transfers with no desync, hang or crash.
	// Both cores must keep producing frames the whole time.
	uint32_t fcA0 = gba_frame_count(a), fcB0 = gba_frame_count(b);
	int green_dropouts = 0;
	for (int i = 0; i < 300; ++i) { // ~3s of linked play
		sleep_ms(10);
		if (center_is_green(a) != 1 || center_is_green(b) != 1) {
			++green_dropouts;
		}
	}
	uint32_t fcA1 = gba_frame_count(a), fcB1 = gba_frame_count(b);
	printf("       frames: A %u->%u (%u), B %u->%u (%u), green dropouts %d/300\n",
			fcA0, fcA1, fcA1 - fcA0, fcB0, fcB1, fcB1 - fcB0, green_dropouts);
	CHECK(fcA1 - fcA0 > 120, "core A keeps running at speed while linked");
	CHECK(fcB1 - fcB0 > 120, "core B keeps running at speed while linked");
	CHECK(green_dropouts == 0, "stays in sync for the whole session (no desync)");

	// Tear the link down: both cores return to solo play and keep running.
	gba_link_destroy(link);
	CHECK(gba_link_player_id(a) == -1, "A back to solo after link destroy");
	CHECK(gba_link_player_id(b) == -1, "B back to solo after link destroy");
	uint32_t fcA2 = gba_frame_count(a);
	sleep_ms(200);
	CHECK(gba_frame_count(a) > fcA2, "A still runs after unlinking");

	gba_destroy(a);
	gba_destroy(b);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
