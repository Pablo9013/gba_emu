// Desktop smoke test for gba_bridge: loads the homebrew test ROM, runs frames,
// checks the screen colour responds to the A button, and round-trips a save state.
//
// Build: see native/test/README.md

#include "../gba_bridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg) do { \
	if (cond) { printf("  ok   %s\n", msg); } \
	else { printf("  FAIL %s\n", msg); ++failures; } \
} while (0)

static void pixel_rgb(GbaEmu* emu, int x, int y, int* r, int* g, int* b) {
	uint32_t p = gba_framebuffer(emu)[y * GBA_SCREEN_WIDTH + x];
	const uint8_t* bytes = (const uint8_t*) &p;  // RGBA8888 byte order
	*r = bytes[0];
	*g = bytes[1];
	*b = bytes[2];
}

static void run(GbaEmu* emu, int frames) {
	for (int i = 0; i < frames; ++i) {
		gba_run_frame(emu);
	}
}

int main(int argc, char** argv) {
	if (argc < 3) {
		fprintf(stderr, "usage: %s test.gba workdir\n", argv[0]);
		return 2;
	}
	char save[1024], state[1024];
	snprintf(save, sizeof(save), "%s/test.sav", argv[2]);
	snprintf(state, sizeof(state), "%s/test.ss1", argv[2]);

	GbaEmu* emu = gba_create();
	CHECK(emu != NULL, "create core");
	if (!emu) {
		return 1;
	}
	CHECK(gba_load_rom(emu, argv[1]) == 1, "load ROM");
	CHECK(gba_load_save(emu, save) == 1, "open battery save");
	gba_reset(emu);
	CHECK(strcmp(gba_game_title(emu), "BRIDGE TEST") == 0, "read title from ROM header");

	run(emu, 10);
	int r, g, b;
	pixel_rgb(emu, 120, 80, &r, &g, &b);
	printf("       centre pixel, A released: %d,%d,%d\n", r, g, b);
	CHECK(r > 200 && g < 40 && b < 40, "screen is red with A released");
	uint32_t alpha = gba_framebuffer(emu)[0] >> 24;
	CHECK(alpha == 0xFF, "pixels are opaque");

	// The test ROM's fill loop runs from slow cartridge ROM and takes about two
	// frames to cover the screen, so give it a few frames after pressing A.
	gba_set_keys(emu, GBA_BTN_A);
	run(emu, 6);
	pixel_rgb(emu, 0, 0, &r, &g, &b);
	printf("       top-left pixel, A held:   %d,%d,%d\n", r, g, b);
	CHECK(g > 200 && r < 40 && b < 40, "screen turns green with A held");
	pixel_rgb(emu, 239, 159, &r, &g, &b);
	CHECK(g > 200, "fill reaches the bottom-right pixel");

	int16_t audio[2048 * 2];
	size_t got = gba_read_audio(emu, audio, 2048);
	printf("       audio: %zu frames at %d Hz\n", got, gba_audio_sample_rate(emu));
	CHECK(gba_audio_sample_rate(emu) > 0, "audio sample rate reported");
	CHECK(got > 0, "audio frames produced");

	uint32_t saved_at = gba_frame_count(emu);
	CHECK(gba_save_state(emu, state) == 1, "write save state");
	gba_set_keys(emu, 0);
	run(emu, 6);
	pixel_rgb(emu, 120, 80, &r, &g, &b);
	CHECK(r > 200, "back to red after releasing A");
	uint32_t after = gba_frame_count(emu);
	CHECK(gba_load_state(emu, state) == 1, "load save state");
	CHECK(gba_frame_count(emu) == saved_at, "frame counter rewinds to the saved frame");
	CHECK(after == saved_at + 6, "frames after the save were discarded");
	run(emu, 6);
	pixel_rgb(emu, 120, 80, &r, &g, &b);
	CHECK(r > 200, "game keeps running after loading the state");

	uint32_t before = gba_frame_count(emu);
	run(emu, 600);
	CHECK(gba_frame_count(emu) - before == 600, "600 frames (10 s of game time) run");

	gba_destroy(emu);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
