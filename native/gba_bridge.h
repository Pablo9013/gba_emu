// gba_bridge.h — a small, FFI-friendly C API over the mGBA core.
//
// Flutter talks to this through dart:ffi (see lib/emulator/gba_core.dart).
// Keep every function here plain C with simple types so the Dart bindings
// stay trivial and the same file works on Android (NDK) and iOS.

#ifndef GBA_BRIDGE_H
#define GBA_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#define GBA_API __declspec(dllexport)
#else
#define GBA_API __attribute__((visibility("default"))) __attribute__((used))
#endif

#define GBA_SCREEN_WIDTH 240
#define GBA_SCREEN_HEIGHT 160

// Button bits for gba_set_keys(). Same order as the GBA KEYINPUT register.
enum {
	GBA_BTN_A      = 1 << 0,
	GBA_BTN_B      = 1 << 1,
	GBA_BTN_SELECT = 1 << 2,
	GBA_BTN_START  = 1 << 3,
	GBA_BTN_RIGHT  = 1 << 4,
	GBA_BTN_LEFT   = 1 << 5,
	GBA_BTN_UP     = 1 << 6,
	GBA_BTN_DOWN   = 1 << 7,
	GBA_BTN_R      = 1 << 8,
	GBA_BTN_L      = 1 << 9,
};

typedef struct GbaEmu GbaEmu;

// Lifecycle
GBA_API GbaEmu* gba_create(void);
GBA_API void gba_destroy(GbaEmu* emu);

// Loading. Return 1 on success, 0 on failure.
// Load the ROM first, then the battery save, then call gba_reset().
GBA_API int gba_load_rom(GbaEmu* emu, const char* rom_path);
// Battery save (.sav). Created if missing; the core writes to it as the game saves.
GBA_API int gba_load_save(GbaEmu* emu, const char* save_path);
// Optional BIOS. Without one, mGBA's built-in HLE BIOS is used.
GBA_API int gba_load_bios(GbaEmu* emu, const char* bios_path);
GBA_API void gba_reset(GbaEmu* emu);

// Emulation. Runs exactly one GBA frame (about 1/59.73 s of game time).
GBA_API void gba_run_frame(GbaEmu* emu);

// Video: GBA_SCREEN_WIDTH * GBA_SCREEN_HEIGHT pixels, RGBA8888 bytes, alpha = 0xFF.
// The pointer stays valid until gba_destroy().
GBA_API const uint32_t* gba_framebuffer(GbaEmu* emu);

// Input: OR together GBA_BTN_* bits for every button currently held.
GBA_API void gba_set_keys(GbaEmu* emu, uint32_t keys);

// Audio: interleaved stereo int16 at gba_audio_sample_rate().
// Reads up to max_frames stereo frames into out (out must hold max_frames * 2 samples).
// Returns the number of frames read.
GBA_API int gba_audio_sample_rate(GbaEmu* emu);
GBA_API size_t gba_read_audio(GbaEmu* emu, int16_t* out, size_t max_frames);

// Save states. Return 1 on success, 0 on failure.
GBA_API int gba_save_state(GbaEmu* emu, const char* path);
GBA_API int gba_load_state(GbaEmu* emu, const char* path);

// Game info: internal title from the ROM header ("" if none). Valid until the next load.
GBA_API const char* gba_game_title(GbaEmu* emu);
// Frames run since the last reset.
GBA_API uint32_t gba_frame_count(GbaEmu* emu);

#ifdef __cplusplus
}
#endif

#endif
