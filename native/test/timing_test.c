// Verifies audio-driven 1.0x timing is rate-independent: with the null backend
// draining at 48 kHz and at 44.1 kHz, the core must run ~59.73 frames/second
// (597 ± 3 over 10 real seconds) regardless of the device sample rate.
//
// Build: cmake -S native -B build -DGBA_BRIDGE_TESTS=ON && build the target.
// Run:   ./bridge_timing_test test.gba

#include "../gba_bridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static int failures = 0;

static void sleep_ms(long ms) {
	struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
	nanosleep(&ts, NULL);
}

static double now_s(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double) ts.tv_sec + (double) ts.tv_nsec / 1e9;
}

// Runs the ROM at the given device rate for 10 s and checks the frame count.
static void check_rate(const char* rom, int rate) {
	char buf[32];
	snprintf(buf, sizeof(buf), "%d", rate);
	setenv("GBA_NULL_RATE", buf, 1);

	GbaEmu* emu = gba_create();
	if (!emu || gba_load_rom(emu, rom) != GBA_OK || gba_start(emu) != GBA_OK) {
		printf("  FAIL %dHz: could not start\n", rate);
		++failures;
		if (emu) gba_destroy(emu);
		return;
	}

	sleep_ms(500); // let audio pacing settle
	uint32_t f0 = gba_frame_count(emu);
	double t0 = now_s();
	sleep_ms(10000); // 10 seconds
	uint32_t f1 = gba_frame_count(emu);
	double elapsed = now_s() - t0;

	int dev = gba_audio_sample_rate(emu);
	int underruns = gba_audio_underruns(emu);
	int computeUs = gba_frame_micros(emu);
	gba_stop(emu);
	gba_destroy(emu);

	int frames = (int) (f1 - f0);
	double fps = frames / elapsed;
	int ok = frames >= 594 && frames <= 600; // 597 ± 3
	if (!ok) ++failures;
	printf("  %s rate=%dHz (dev=%dHz): %d frames in %.2fs = %.2f fps "
			"(want 597+/-3), underruns=%d, compute=%dus/frame\n",
			ok ? "ok  " : "FAIL", rate, dev, frames, elapsed, fps, underruns, computeUs);
}

int main(int argc, char** argv) {
	if (argc < 2) {
		fprintf(stderr, "usage: %s test.gba\n", argv[0]);
		return 2;
	}
	check_rate(argv[1], 48000);
	check_rate(argv[1], 44100);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
