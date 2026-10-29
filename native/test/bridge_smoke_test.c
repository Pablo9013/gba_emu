// Desktop smoke test for the threaded gba_bridge (v0.5).
//
// Exercises the full threaded API against the homebrew test ROM, with the null
// audio backend driving timing: create, load, start, read video frames, change
// keys, save/load state (via the command queue + event poll), reset, pause,
// resume, stop, destroy — with no leaks or deadlocks. Designed to be run under
// AddressSanitizer and ThreadSanitizer. Build: see native/test/README.md
//
// The homebrew ROM paints the screen red, green while A is held. We verify the
// colour responds to input through the whole threaded + triple-buffer path.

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

// Grabs the newest frame and reads one pixel's RGB (RGBA8888 byte order).
static int center_is_red(GbaEmu* emu) {
	uint32_t seq = 0;
	const uint32_t* fb = gba_acquire_frame(emu, &seq);
	if (!fb) {
		return -1;
	}
	const uint8_t* p = (const uint8_t*) &fb[80 * GBA_SCREEN_WIDTH + 120];
	return p[0] > 200 && p[1] < 40 && p[2] < 40;
}

static int center_is_green(GbaEmu* emu) {
	uint32_t seq = 0;
	const uint32_t* fb = gba_acquire_frame(emu, &seq);
	if (!fb) {
		return -1;
	}
	const uint8_t* p = (const uint8_t*) &fb[80 * GBA_SCREEN_WIDTH + 120];
	return p[1] > 200 && p[0] < 40 && p[2] < 40;
}

// Waits up to timeout_ms for a completed command with the given id. value_out
// may be NULL (used only by PEEK).
static int wait_event(GbaEmu* emu, uint32_t id, int* ok_out, uint32_t* value_out) {
	for (int i = 0; i < 200; ++i) {
		GbaEvent ev;
		while (gba_poll_event(emu, &ev)) {
			if (ev.id == id) {
				*ok_out = ev.ok;
				if (value_out) {
					*value_out = ev.value;
				}
				return 1;
			}
		}
		sleep_ms(5);
	}
	return 0;
}

// Cheat/memory helpers over the command queue. Each uses a unique id and waits
// for its ack so the sequence is deterministic. Return 1 on success.
static uint32_t g_reqId = 100;

static int set_cheats(GbaEmu* emu, const char* payload) {
	uint32_t id = ++g_reqId;
	int ok = 0;
	return gba_request(emu, GBA_CMD_SET_CHEATS, payload, id) == GBA_OK &&
		wait_event(emu, id, &ok, NULL) && ok;
}

static int poke(GbaEmu* emu, const char* arg) {
	uint32_t id = ++g_reqId;
	int ok = 0;
	return gba_request(emu, GBA_CMD_POKE, arg, id) == GBA_OK &&
		wait_event(emu, id, &ok, NULL) && ok;
}

// Reads memory after letting a few frames run, so any per-frame cheat has
// re-applied. Returns the value, or 0xFFFFFFFF on failure.
static uint32_t peek_after_frames(GbaEmu* emu, const char* arg) {
	sleep_ms(50); // ~3 frames: cheats apply at frame end
	uint32_t id = ++g_reqId, value = 0xFFFFFFFFu;
	int ok = 0;
	if (gba_request(emu, GBA_CMD_PEEK, arg, id) != GBA_OK ||
			!wait_event(emu, id, &ok, &value) || !ok) {
		return 0xFFFFFFFFu;
	}
	return value;
}

// Waits until the frame counter advances past `from`, or times out.
static uint32_t wait_frames_past(GbaEmu* emu, uint32_t from, int timeout_ms) {
	for (int i = 0; i < timeout_ms / 5; ++i) {
		uint32_t fc = gba_frame_count(emu);
		if (fc > from) {
			return fc;
		}
		sleep_ms(5);
	}
	return gba_frame_count(emu);
}

// Writes a minimal IPS patch that overwrites `len` bytes at `offset`.
static int write_ips(const char* path, uint32_t offset, const uint8_t* data, uint16_t len) {
	FILE* f = fopen(path, "wb");
	if (!f) {
		return 0;
	}
	fwrite("PATCH", 1, 5, f);
	uint8_t rec[5] = {
		(offset >> 16) & 0xFF, (offset >> 8) & 0xFF, offset & 0xFF,
		(len >> 8) & 0xFF, len & 0xFF,
	};
	fwrite(rec, 1, 5, f);
	fwrite(data, 1, len, f);
	fwrite("EOF", 1, 3, f);
	fclose(f);
	return 1;
}

// One byte at `offset` from a file, or -1 on error.
static int file_byte(const char* path, long offset) {
	FILE* f = fopen(path, "rb");
	if (!f) {
		return -1;
	}
	int c = -1;
	if (fseek(f, offset, SEEK_SET) == 0) {
		int v = fgetc(f);
		if (v != EOF) {
			c = v;
		}
	}
	fclose(f);
	return c;
}

static long file_size(const char* path) {
	FILE* f = fopen(path, "rb");
	if (!f) {
		return -1;
	}
	fseek(f, 0, SEEK_END);
	long n = ftell(f);
	fclose(f);
	return n;
}

// Reads a whole file into malloc'd memory (caller frees); sets *size.
static uint8_t* read_file(const char* path, size_t* size) {
	FILE* f = fopen(path, "rb");
	if (!f) {
		return NULL;
	}
	fseek(f, 0, SEEK_END);
	long n = ftell(f);
	fseek(f, 0, SEEK_SET);
	uint8_t* buf = malloc(n > 0 ? (size_t) n : 1);
	if (buf && n >= 0 && fread(buf, 1, (size_t) n, f) == (size_t) n) {
		*size = (size_t) n;
	} else {
		free(buf);
		buf = NULL;
	}
	fclose(f);
	return buf;
}

static int write_file(const char* path, const uint8_t* buf, size_t len) {
	FILE* f = fopen(path, "wb");
	if (!f) {
		return 0;
	}
	int ok = fwrite(buf, 1, len, f) == len;
	fclose(f);
	return ok;
}

// Standard (zlib) CRC32 — matches mGBA's doCrc32 over a whole buffer, so the
// footers we craft below pass mGBA's checks.
static uint32_t test_crc32(const uint8_t* buf, size_t len) {
	uint32_t crc = 0xFFFFFFFFu;
	for (size_t i = 0; i < len; ++i) {
		crc ^= buf[i];
		for (int k = 0; k < 8; ++k) {
			if (crc & 1u) {
				crc = (crc >> 1) ^ 0xEDB88320u; // reversed CRC-32 polynomial
			} else {
				crc >>= 1;
			}
		}
	}
	return crc ^ 0xFFFFFFFFu;
}

// UPS/BPS variable-length number encoder (inverse of mGBA's _decodeLength).
static void enc_len(uint8_t* buf, size_t* pos, uint64_t value) {
	for (;;) {
		uint8_t x = value & 0x7f;
		value >>= 7;
		if (!value) {
			buf[(*pos)++] = 0x80 | x;
			break;
		}
		buf[(*pos)++] = x;
		--value;
	}
}

// Appends the (source, target, patch) CRC32 footer; returns the full length.
static size_t finish_crc_patch(uint8_t* out, size_t pos, const uint8_t* src,
		const uint8_t* tgt, size_t size) {
	uint32_t inCrc = test_crc32(src, size);
	uint32_t outCrc = test_crc32(tgt, size);
	memcpy(out + pos, &inCrc, 4);
	pos += 4;
	memcpy(out + pos, &outCrc, 4);
	pos += 4;
	uint32_t patchCrc = test_crc32(out, pos); // over everything before this field
	memcpy(out + pos, &patchCrc, 4);
	pos += 4;
	return pos;
}

// Crafts a UPS patch: src[size] -> tgt[size] (same size), XOR diff blocks.
static size_t craft_ups(uint8_t* out, const uint8_t* src, const uint8_t* tgt, size_t size) {
	size_t pos = 0;
	memcpy(out, "UPS1", 4);
	pos = 4;
	enc_len(out, &pos, size); // input size
	enc_len(out, &pos, size); // output size
	size_t lastEnd = 0;
	for (size_t i = 0; i < size; ++i) {
		if (src[i] != tgt[i]) {
			enc_len(out, &pos, i - lastEnd); // relative offset
			out[pos++] = src[i] ^ tgt[i];    // XOR delta (nonzero)
			out[pos++] = 0x00;               // end of diff block
			lastEnd = i + 1;
		}
	}
	return finish_crc_patch(out, pos, src, tgt, size);
}

// Crafts a BPS patch: a single TargetRead covering the whole target.
static size_t craft_bps(uint8_t* out, const uint8_t* src, const uint8_t* tgt, size_t size) {
	size_t pos = 0;
	memcpy(out, "BPS1", 4);
	pos = 4;
	enc_len(out, &pos, size); // source size
	enc_len(out, &pos, size); // target size
	enc_len(out, &pos, 0);    // metadata size
	enc_len(out, &pos, ((uint64_t) (size - 1) << 2) | 0x1); // TargetRead, len=size
	memcpy(out + pos, tgt, size);
	pos += size;
	return finish_crc_patch(out, pos, src, tgt, size);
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

	CHECK(gba_load_rom(emu, argv[1]) == GBA_OK, "load ROM");
	CHECK(gba_load_save(emu, save) == GBA_OK, "open battery save");
	CHECK(strcmp(gba_game_title(emu), "BRIDGE TEST") == 0, "read title from ROM header");

	// Loading is rejected once running (state machine).
	CHECK(gba_start(emu) == GBA_OK, "start emulation thread");
	CHECK(gba_load_rom(emu, argv[1]) == GBA_ERR_BADSTATE, "load ROM rejected while running");

	// The emulation thread should be producing frames.
	uint32_t fc = wait_frames_past(emu, 0, 2000);
	CHECK(fc > 0, "frames are being produced");
	CHECK(gba_audio_sample_rate(emu) > 0, "null audio backend reports a rate");

	// Screen starts red with no keys held.
	sleep_ms(100);
	CHECK(center_is_red(emu) == 1, "screen is red with no keys");

	// Hold A -> turns green (give the ROM's slow fill a few frames).
	gba_set_keys(emu, GBA_BTN_A);
	sleep_ms(200);
	CHECK(center_is_green(emu) == 1, "screen turns green with A held");

	// seq advances while running.
	uint32_t seq1 = 0, seq2 = 0;
	gba_acquire_frame(emu, &seq1);
	sleep_ms(100);
	gba_acquire_frame(emu, &seq2);
	CHECK(seq2 != seq1, "frame sequence advances");

	// Save state mid-green via the command queue.
	int ok = 0;
	CHECK(gba_request(emu, GBA_CMD_SAVE_STATE, state, 1) == GBA_OK, "queue save state");
	CHECK(wait_event(emu, 1, &ok, NULL) && ok, "save state completes ok");

	// Release A -> back to red.
	gba_set_keys(emu, 0);
	sleep_ms(200);
	CHECK(center_is_red(emu) == 1, "back to red after releasing A");

	// Load the (green) state back. We held A at save time, so after loading and
	// a few frames with A still released, the saved input state is restored.
	CHECK(gba_request(emu, GBA_CMD_LOAD_STATE, state, 2) == GBA_OK, "queue load state");
	CHECK(wait_event(emu, 2, &ok, NULL) && ok, "load state completes ok");

	// Reset command.
	CHECK(gba_request(emu, GBA_CMD_RESET, NULL, 3) == GBA_OK, "queue reset");
	CHECK(wait_event(emu, 3, &ok, NULL) && ok, "reset completes ok");

	// --- cheats -------------------------------------------------------------
	// Use a VBA direct-write code on a byte of EWRAM the ROM never touches
	// (0x02000000). It's hook-less, so it re-applies every frame while enabled.
	const char* addr = "02000000 1"; // "ADDR WIDTH" for PEEK
	// Establish a known baseline (don't assume reset zeroes EWRAM).
	CHECK(poke(emu, "02000000 1 00"), "poke cheat target to 0 (baseline)");
	CHECK(peek_after_frames(emu, addr) == 0x00, "baseline reads back 0");

	CHECK(set_cheats(emu, "02000000:42"), "enable cheat (VBA 02000000:42)");
	CHECK(peek_after_frames(emu, addr) == 0x42, "cheat writes 0x42 to memory");

	// It isn't a one-shot: overwrite the byte, and the cheat restores it.
	CHECK(poke(emu, "02000000 1 00"), "poke the cheated byte back to 0");
	CHECK(peek_after_frames(emu, addr) == 0x42, "cheat re-applies every frame");

	// Disable all cheats: the write stops, so a poke now sticks.
	CHECK(set_cheats(emu, ""), "disable cheats (empty payload)");
	CHECK(poke(emu, "02000000 1 00"), "poke the byte back to 0 again");
	CHECK(peek_after_frames(emu, addr) == 0x00, "disabled cheat stops writing");

	// Fast-forward (clock-timed, audio muted) runs more frames per wall second.
	gba_set_speed(emu, 1.0f);
	sleep_ms(50);
	uint32_t base = gba_frame_count(emu);
	sleep_ms(300);
	uint32_t at1x = gba_frame_count(emu) - base;
	gba_set_unthrottled(emu, 1);
	base = gba_frame_count(emu);
	sleep_ms(300);
	uint32_t atMax = gba_frame_count(emu) - base;
	printf("       1x: %u frames / 300ms, unthrottled: %u frames / 300ms\n", at1x, atMax);
	CHECK(atMax > at1x, "unthrottled runs faster than 1x");
	gba_set_unthrottled(emu, 0);

	// Pause / resume.
	CHECK(gba_pause(emu) == GBA_OK, "pause");
	sleep_ms(50);
	uint32_t paused_fc = gba_frame_count(emu);
	sleep_ms(150);
	CHECK(gba_frame_count(emu) == paused_fc, "frame counter frozen while paused");
	CHECK(gba_resume(emu) == GBA_OK, "resume");
	uint32_t after_resume = wait_frames_past(emu, paused_fc, 2000);
	CHECK(after_resume > paused_fc, "frames resume after unpause");

	// --- M3: cartridge hardware ---------------------------------------------
	// Drive every peripheral with a fake source; the game must keep running.
	gba_set_rtc_override(emu, 1000000000); // a fixed Unix time
	gba_set_tilt(emu, 0x100000, -0x100000);
	gba_set_gyro(emu, 0x20000000);
	gba_set_luminance(emu, 120);
	uint32_t hwFc = gba_frame_count(emu);
	sleep_ms(100);
	CHECK(gba_frame_count(emu) > hwFc, "keeps running with fake sensors set");
	int amp = gba_rumble_amplitude(emu);
	CHECK(amp >= 0 && amp <= 255, "rumble amplitude readable (0..255)");

	// Hardware detection via mGBA's override database (by 4-char game code).
	CHECK(gba_override_hw("U3IE") == (GBA_HW_RTC | GBA_HW_LIGHT), "Boktai: RTC + solar");
	CHECK(gba_override_hw("RZWE") == (GBA_HW_RUMBLE | GBA_HW_GYRO),
			"WarioWare Twisted: rumble + gyro");
	CHECK(gba_override_hw("KYGE") == GBA_HW_TILT, "Yoshi (Universal Gravitation): tilt");
	CHECK((gba_override_hw("U3IE") & GBA_HW_RTC) != 0, "RTC bit set for an RTC game");
	CHECK(gba_override_hw("ZZZZ") == 0, "unknown game: no detected hardware");

	CHECK(gba_stop(emu) == GBA_OK, "stop (drain + flush + join)");
	// After stop we can load again (restartable).
	CHECK(gba_load_rom(emu, argv[1]) == GBA_OK, "load ROM allowed again after stop");

	// --- ROM patching (standalone; no running core) -------------------------
	char patch[1024], patched[1024];
	snprintf(patch, sizeof(patch), "%s/test.ips", argv[2]);
	snprintf(patched, sizeof(patched), "%s/patched.gba", argv[2]);
	const uint8_t newBytes[4] = { 0xDE, 0xAD, 0xBE, 0xEF };
	const uint32_t patchOffset = 0x200; // past the header + code, in padding
	CHECK(write_ips(patch, patchOffset, newBytes, 4), "write a test IPS patch");

	long origSize = file_size(argv[1]);
	int origByte = file_byte(argv[1], patchOffset);
	CHECK(gba_apply_patch(argv[1], patch, patched) == GBA_OK, "apply IPS patch");
	CHECK(file_size(patched) == origSize, "patched ROM keeps the original size");
	CHECK(origByte != 0xDE, "sanity: original byte differs from the patch");
	CHECK(file_byte(patched, patchOffset) == 0xDE, "patched byte changed");
	CHECK(file_byte(patched, patchOffset + 3) == 0xEF, "patch bytes written in full");
	CHECK(file_byte(patched, 0) == file_byte(argv[1], 0), "unpatched bytes preserved");
	// The original ROM is untouched (non-destructive).
	CHECK(file_byte(argv[1], patchOffset) == origByte, "source ROM left unchanged");
	// Argument / IO errors are reported, not crashed.
	CHECK(gba_apply_patch(NULL, patch, patched) == GBA_ERR_ARG, "null args rejected");
	CHECK(gba_apply_patch(argv[1], "/no/such/file.ips", patched) == GBA_ERR_IO,
			"missing patch file rejected");

	// --- UPS / BPS patching (checksummed: wrong-ROM detection) --------------
	size_t romSize = 0;
	uint8_t* src = read_file(argv[1], &romSize);
	CHECK(src != NULL && romSize > 0x210, "read source ROM for UPS/BPS tests");
	if (src && romSize > 0x210) {
		uint8_t* tgt = malloc(romSize);
		memcpy(tgt, src, romSize);
		tgt[0x208] ^= 0x5A; // flip a padding byte -> known target

		uint8_t* pbuf = malloc(romSize * 2 + 64);
		char ups[1024], bps[1024], other[1024], pout[1024];
		snprintf(ups, sizeof(ups), "%s/test.ups", argv[2]);
		snprintf(bps, sizeof(bps), "%s/test.bps", argv[2]);
		snprintf(other, sizeof(other), "%s/other.gba", argv[2]);
		snprintf(pout, sizeof(pout), "%s/checksummed_out.gba", argv[2]);

		// BPS: craft, apply to the correct ROM, verify output bytes.
		size_t bpsLen = craft_bps(pbuf, src, tgt, romSize);
		CHECK(write_file(bps, pbuf, bpsLen), "write a test BPS patch");
		CHECK(gba_apply_patch(argv[1], bps, pout) == GBA_OK, "apply BPS patch");
		CHECK(file_size(pout) == (long) romSize, "BPS output keeps the size");
		CHECK(file_byte(pout, 0x208) == tgt[0x208], "BPS changed the target byte");
		CHECK(file_byte(pout, 0) == src[0], "BPS preserved an unpatched byte");

		// UPS: craft, apply to the correct ROM (matching source CRC) -> ok.
		size_t upsLen = craft_ups(pbuf, src, tgt, romSize);
		CHECK(write_file(ups, pbuf, upsLen), "write a test UPS patch");
		CHECK(gba_apply_patch(argv[1], ups, pout) == GBA_OK, "apply UPS patch (matching ROM)");
		CHECK(file_byte(pout, 0x208) == tgt[0x208], "UPS changed the target byte");

		// UPS on a same-size but different ROM -> rejected as a mismatch.
		uint8_t* diff = malloc(romSize);
		memcpy(diff, src, romSize);
		diff[0x100] ^= 0xFF; // different source CRC
		CHECK(write_file(other, diff, romSize), "write a different same-size ROM");
		CHECK(gba_apply_patch(other, ups, pout) == GBA_ERR_PATCH_MISMATCH,
				"UPS on the wrong ROM is a mismatch");

		free(tgt);
		free(pbuf);
		free(diff);
	}
	free(src);

	gba_destroy(emu);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
