// v2.1 rollback feasibility — step (c): prove snapshot + resimulate is
// bit-identical (docs/link-protocol.md §12).
//
// GGPO-style rollback snapshots state every frame and, on a misprediction,
// restores a snapshot and re-runs the SAME N frames applying the corrected
// input. That is only sound if (1) the core is deterministic and (2) the
// save-state captures enough state to resume identically. This test checks both
// at once: at many checkpoints it snapshots, runs K frames (→ state T1), restores
// the snapshot, runs the SAME K frames (→ state T2), and asserts T1 == T2
// byte-for-byte. A single mismatch means rollback would diverge — a hard no-go.
//
// Uses the mGBA core API directly (not the threaded bridge) for frame-exact
// control. Build: cmake -S native -B build -DGBA_BRIDGE_TESTS=ON
// Run:   determinism_test test.gba

#include <mgba/core/core.h>
#include <mgba/core/serialize.h>
#include <mgba/gba/core.h>
#include <mgba-util/vfs.h>

#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define SCREEN_W 240
#define SCREEN_H 160
// No SAVESTATE_METADATA: it embeds a creation timestamp + screenshot that differ
// between two snapshots of the identical emulator state. We compare the actual
// machine state (CPU/RAM/IO/scheduler) + save data + RTC — what rollback restores.
#define STATE_FLAGS (SAVESTATE_SAVEDATA | SAVESTATE_RTC)

static int failures = 0;
#define CHECK(cond, msg) do { \
	if (cond) { printf("  ok   %s\n", msg); } \
	else { printf("  FAIL %s\n", msg); ++failures; } \
} while (0)

// Full-core snapshot into a malloc'd buffer (caller frees); *outLen = size.
static uint8_t* snapshot(struct mCore* core, size_t* outLen) {
	struct VFile* vf = VFileMemChunk(NULL, 0);
	if (!mCoreSaveStateNamed(core, vf, STATE_FLAGS)) {
		vf->close(vf);
		*outLen = 0;
		return NULL;
	}
	ssize_t sz = vf->size(vf);
	uint8_t* buf = malloc((size_t) sz);
	vf->seek(vf, 0, SEEK_SET);
	vf->read(vf, buf, (size_t) sz);
	vf->close(vf);
	*outLen = (size_t) sz;
	return buf;
}

static void restore(struct mCore* core, const uint8_t* buf, size_t len) {
	struct VFile* vf = VFileFromConstMemory(buf, len);
	mCoreLoadStateNamed(core, vf, SAVESTATE_RTC);
	vf->close(vf);
}

static void runFrames(struct mCore* core, int n) {
	for (int i = 0; i < n; ++i) {
		core->runFrame(core);
	}
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	if (argc < 2) {
		fprintf(stderr, "usage: %s rom.gba\n", argv[0]);
		return 2;
	}
	struct mCore* core = GBACoreCreate();
	if (!core || !core->init(core)) {
		fprintf(stderr, "core init failed\n");
		return 2;
	}
	mCoreInitConfig(core, NULL);
	struct VFile* rom = VFileOpen(argv[1], O_RDONLY);
	if (!rom || !core->loadROM(core, rom)) {
		fprintf(stderr, "load ROM failed\n");
		return 2;
	}
	static mColor video[SCREEN_W * SCREEN_H];
	core->setVideoBuffer(core, video, SCREEN_W);
	core->reset(core);
	runFrames(core, 300); // past boot

	const int depths[] = { 1, 2, 4 }; // candidate rollback depths (frames)
	const int CHECKPOINTS = 40;
	int mismatches = 0, checks = 0;
	for (int c = 0; c < CHECKPOINTS; ++c) {
		int k = depths[c % 3];
		size_t sLen;
		uint8_t* s = snapshot(core, &sLen);
		if (!s) { CHECK(0, "snapshot"); break; }
		runFrames(core, k);
		size_t t1Len;
		uint8_t* t1 = snapshot(core, &t1Len);
		restore(core, s, sLen);     // roll back to the snapshot
		runFrames(core, k);         // resimulate the SAME k frames
		size_t t2Len;
		uint8_t* t2 = snapshot(core, &t2Len);
		++checks;
		if (t1Len != t2Len || (t1 && t2 && memcmp(t1, t2, t1Len) != 0)) {
			++mismatches;
		}
		free(s);
		free(t1);
		free(t2);
		runFrames(core, 11); // advance the timeline before the next checkpoint
	}
	printf("       %d/%d checkpoints bit-identical (rollback depths 1/2/4 frames)\n",
			checks - mismatches, checks);
	CHECK(mismatches == 0,
			"snapshot + resimulate is bit-identical — core is deterministic & "
			"save-state is rollback-complete");

	// Rough cost reference for the §12(d) rollback budget (desktop, not the A35;
	// the on-device number is the user's measurement). Times a snapshot and a
	// single resimulated frame — the per-misprediction cost is ~1 snapshot + depth
	// frames.
	size_t snapLen = 0;
	const int ITERS = 240;
	struct timespec a, b;
	clock_gettime(CLOCK_MONOTONIC, &a);
	for (int i = 0; i < ITERS; ++i) {
		uint8_t* s = snapshot(core, &snapLen);
		free(s);
	}
	clock_gettime(CLOCK_MONOTONIC, &b);
	double snapUs = ((b.tv_sec - a.tv_sec) * 1e6 + (b.tv_nsec - a.tv_nsec) / 1e3) / ITERS;
	clock_gettime(CLOCK_MONOTONIC, &a);
	runFrames(core, ITERS);
	clock_gettime(CLOCK_MONOTONIC, &b);
	double frameUs = ((b.tv_sec - a.tv_sec) * 1e6 + (b.tv_nsec - a.tv_nsec) / 1e3) / ITERS;
	printf("       snapshot: %zu bytes, %.0f us/snap (desktop); resim: %.0f us/frame "
			"(desktop)\n", snapLen, snapUs, frameUs);

	core->deinit(core);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
