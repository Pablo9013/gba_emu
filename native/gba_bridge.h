// gba_bridge.h — a small, FFI-friendly C API over the mGBA core.
//
// v0.5: the core runs on its own native emulation thread inside the bridge.
// Every mCore call happens on that thread; Dart (dart:ffi, see
// lib/emulator/gba_core.dart) only talks to it through the thread-safe
// functions below. Keep this header plain C with simple types so the Dart
// bindings stay trivial and the same file works on Android (NDK) and iOS.
// C++ is used internally (Oboe) but never leaks into this header.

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

// Result codes. 0 is success; negatives are errors. (This differs from v0.1,
// which returned 1 on success — the whole API changed for the threaded design.)
enum {
	GBA_OK             =  0,
	GBA_ERR_ARG        = -1, // null or invalid argument
	GBA_ERR_BADSTATE   = -2, // called in the wrong lifecycle state (see below)
	GBA_ERR_IO         = -3, // file open / read / write failed
	GBA_ERR_QUEUE      = -4, // command queue was full
	GBA_ERR_PATCH_MISMATCH = -5, // patch is for a different ROM (checksum failed)
};

// Commands queued with gba_request() and run on the emulation thread between
// frames. Results come back through gba_poll_event(). New values are added here
// over time without breaking existing ones.
enum {
	GBA_CMD_SAVE_STATE = 1, // path = state file to write
	GBA_CMD_LOAD_STATE = 2, // path = state file to read
	GBA_CMD_RESET      = 3, // path ignored
	// Cheats. path = the whole active cheat payload: one "set" per cheat,
	// sets separated by a blank line, code lines within a set separated by a
	// newline. Formats are auto-detected per line (GameShark/PAR/Codebreaker,
	// and VBA "AAAAAAAA:VV" direct writes). An empty path clears all cheats.
	// Replaces the previous set each time, so Dart just sends the enabled list.
	GBA_CMD_SET_CHEATS = 4,
	// Memory peek/poke (debug/testing). PEEK: path = "ADDR WIDTH" (hex addr,
	// width 1|2|4); the read value comes back in GbaEvent.value. POKE: path =
	// "ADDR WIDTH VALUE" (all hex). Run on the emulation thread, so they never
	// race the core.
	GBA_CMD_PEEK       = 5,
	GBA_CMD_POKE       = 6,
	// v2.1 rollback feasibility probe (debug): times a full-state snapshot and a
	// resimulated frame on-device, non-destructively (restores the snapshot after).
	// Read the numbers with gba_rollback_probe_* below once the event lands.
	GBA_CMD_ROLLBACK_PROBE = 7,
};

// Result of a completed command, returned by gba_poll_event().
typedef struct GbaEvent {
	uint32_t id;    // the id the caller passed to gba_request()
	int32_t cmd;    // which GBA_CMD_* this is answering
	int32_t ok;     // 1 = success, 0 = failure
	uint32_t value; // GBA_CMD_PEEK result; 0 for other commands
} GbaEvent;

typedef struct GbaEmu GbaEmu;

// ---------------------------------------------------------------------------
// Lifecycle & state machine
//
//   created --load_rom--> loaded --start--> running <--pause/resume--> paused
//                                     \--stop------------------------------/
//                                            (back to loaded)
//
// gba_load_rom/save/bios may only be called while stopped (created or loaded,
// i.e. the emulation thread is not running); otherwise they return
// GBA_ERR_BADSTATE. gba_start requires a ROM to be loaded.
// ---------------------------------------------------------------------------

GBA_API GbaEmu* gba_create(void);
// Stops the emulation thread first if it is still running.
GBA_API void gba_destroy(GbaEmu* emu);

// ROM patching (standalone — no emu/thread). Applies an IPS, UPS or BPS patch
// (auto-detected) at [patch_path] to the ROM at [rom_path] and writes the
// patched ROM to [out_path]. Non-destructive: the input ROM is untouched, so
// the result can be imported as its own game.
//
// For UPS/BPS (which carry checksums) the base ROM is verified against the
// patch's source CRC before applying and the result against the target CRC
// after: a wrong ROM returns GBA_ERR_PATCH_MISMATCH. IPS has no checksums, so
// it is applied without that guarantee. Returns GBA_OK, GBA_ERR_PATCH_MISMATCH,
// or GBA_ERR_IO (file error or an invalid/corrupt patch).
GBA_API int gba_apply_patch(const char* rom_path, const char* patch_path,
		const char* out_path);

// Loading (stopped only). Load the ROM first, then the battery save, then start.
GBA_API int gba_load_rom(GbaEmu* emu, const char* rom_path);
// Battery save (.sav). Created if missing; the core writes to it as the game
// saves, and the data is flushed on gba_stop().
GBA_API int gba_load_save(GbaEmu* emu, const char* save_path);
// Optional BIOS. Without one, mGBA's built-in HLE BIOS is used.
GBA_API int gba_load_bios(GbaEmu* emu, const char* bios_path);

// Emulation thread control. Return GBA_OK or an error code.
// gba_start spawns the thread, resets the core and opens audio. If audio can't
// open, emulation still starts (clock-timed, silent) — that is NOT a failure.
GBA_API int gba_start(GbaEmu* emu);
GBA_API int gba_pause(GbaEmu* emu);  // also stops the audio stream
GBA_API int gba_resume(GbaEmu* emu); // restarts audio, refilling cleanly
// Drains the command queue, flushes the battery save, then joins the thread.
GBA_API int gba_stop(GbaEmu* emu);

// Input. Lock-free: safe to call from any thread at any time.
GBA_API void gba_set_keys(GbaEmu* emu, uint32_t keys);

// Speed. Audio drives timing only at exactly 1.0x. Any other multiplier (or
// unthrottled) switches to clock timing with audio muted; returning to 1.0x
// refills the audio buffer without crackle.
GBA_API int gba_set_speed(GbaEmu* emu, float multiplier);   // e.g. 1,2,3,4
GBA_API int gba_set_unthrottled(GbaEmu* emu, int on);       // 1 = run flat out

// Commands. Queued and run between frames on the emulation thread. Returns
// GBA_OK if queued, GBA_ERR_QUEUE if the queue is full. `path` is copied.
GBA_API int gba_request(GbaEmu* emu, int cmd, const char* path, uint32_t id);
// Polls one completed command. Returns 1 and fills *out, or 0 if none pending.
GBA_API int gba_poll_event(GbaEmu* emu, GbaEvent* out);

// Video. Returns the newest fully-rendered frame (triple-buffered: no tearing,
// never a half-written frame). The returned pointer is valid until the NEXT
// gba_acquire_frame() call — the reader owns its buffer slot until then.
// *seq is a monotonic counter; if it is unchanged since the last call, the
// frame is identical and Dart can skip re-decoding it. Returns NULL if no
// frame has been produced yet.
GBA_API const uint32_t* gba_acquire_frame(GbaEmu* emu, uint32_t* seq);

// Info. gba_game_title is set at load and stable while running. gba_frame_count
// and gba_audio_sample_rate read atomics updated by the thread (0 if silent).
GBA_API const char* gba_game_title(GbaEmu* emu);
GBA_API uint32_t gba_frame_count(GbaEmu* emu);
GBA_API int gba_audio_sample_rate(GbaEmu* emu);

// Performance stats for the on-screen overlay (all cheap atomic reads).
GBA_API int gba_audio_fill(GbaEmu* emu);       // audio frames currently queued
GBA_API int gba_audio_ring_frames(GbaEmu* emu);// audio ring capacity, in frames
GBA_API int gba_audio_underruns(GbaEmu* emu);  // cumulative audio underruns
GBA_API int gba_frame_micros(GbaEmu* emu);     // avg emulation compute µs / frame

// --- Cartridge hardware (M3) ------------------------------------------------
// Values are written here from Dart/platform code and read by the emulation
// thread via mGBA's peripheral sources. Dart does the sensor->fixed-point
// conversion, so these take already-scaled ints. Lock-free; call any time.

// Cartridge hardware bits (same values as mGBA's HW_*), returned by
// gba_override_hw() for use in the UI.
enum {
	GBA_HW_RTC    = 1,
	GBA_HW_RUMBLE = 2,
	GBA_HW_LIGHT  = 4,  // solar sensor
	GBA_HW_GYRO   = 8,
	GBA_HW_TILT   = 16,
};

// Tilt (accelerometer) cartridges: mGBA fixed-point, i.e. accel_g * -0x2000000.
GBA_API void gba_set_tilt(GbaEmu* emu, int x, int y);
// Gyro (WarioWare Twisted-style) cartridges: mGBA fixed-point gyro Z.
GBA_API void gba_set_gyro(GbaEmu* emu, int z);
// Solar sensor: 0 = full brightness .. 255 = darkness (GBA convention).
GBA_API void gba_set_luminance(GbaEmu* emu, int lux);
// RTC source: a Unix time to force, or 0 to use the real device clock.
GBA_API void gba_set_rtc_override(GbaEmu* emu, int64_t unix_time);
// Current rumble strength the running game is requesting, 0..255 (drive the
// phone's vibration motor from this). Integrated from the GBA's on/off pulses.
GBA_API int gba_rumble_amplitude(GbaEmu* emu);

// The hardware a game's cartridge has, from mGBA's built-in override database,
// looked up by its 4-char game code (e.g. "BPEE"). Returns a GBA_HW_* bitmask,
// 0 if the game isn't in the database. Standalone — no emulator needed.
GBA_API int gba_override_hw(const char* game_code);

// --- Link cable (v2.0 M1: two games linked in one process) ------------------
// Links two running emulators through mGBA's SIO lockstep coordinator, so their
// games can trade/battle over a (virtual) link cable. Both `a` and `b` must be
// RUNNING. `a` becomes the clock owner (player 0), `b` player 1. Each core keeps
// its own emulation thread; the coordinator keeps them in cycle-lockstep.
//
// The attach happens on each emulation thread (queued like a command), so this
// returns once the link object exists; use gba_link_players() to see when both
// sides have actually attached. While linked the UI must disable save states,
// fast-forward and rewind (they desync a session). Call gba_link_destroy()
// before stopping or destroying either emu.
typedef struct GbaLink GbaLink;

GBA_API GbaLink* gba_link_local_create(GbaEmu* a, GbaEmu* b);
// Detaches both cores (on their own threads) and frees the link. Safe to call
// while the emus keep running; they return to solo play.
GBA_API void gba_link_destroy(GbaLink* link);

// Players currently attached to the coordinator (2 once both sides are up).
GBA_API int gba_link_players(GbaLink* link);
// This emu's assigned player id on its link (0 = clock owner), or -1 if solo.
GBA_API int gba_link_player_id(GbaEmu* emu);
// 1 while this emu is parked waiting for its link partner (for the overlay).
GBA_API int gba_link_waiting(GbaEmu* emu);

// Only the active game's sound should play; mute the other. 1 = mute. A muted
// emu runs clock-timed at 1.0x instead of audio-paced. Safe to call any time.
GBA_API void gba_set_audio_muted(GbaEmu* emu, int muted);

// --- Network link cable (v2.0 M2: two emulators on two devices over TCP) -----
// Links THIS running emulator to a peer over the network (see docs/link-protocol).
// is_host=1 listens on [port] as player 0 (parent/clock owner); is_host=0 connects
// to host:port as player 1 (child). Non-blocking: returns once the socket thread
// has started — poll gba_link_net_state() for progress. One network link per emu;
// the emu must be RUNNING. Returns GBA_OK, GBA_ERR_BADSTATE, GBA_ERR_IO or
// GBA_ERR_ARG. (On platforms without POSIX sockets this returns GBA_ERR_BADSTATE.)
GBA_API int gba_link_net_create(GbaEmu* emu, int is_host, const char* host, int port);
// BT1: create a link whose byte stream is a Bluetooth RFCOMM socket instead of TCP. The
// protocol is identical; only the transport differs. Returns a ByteTransport handle (as
// int64) that the Android Kotlin RFCOMM pump feeds through JNI (nativeBtPushIn /
// nativeBtPopOut / nativeBtClose), or 0 on failure / unsupported platform. The RFCOMM
// socket itself is connected by the Kotlin side (BT2); this only builds the native link.
// Tear down with gba_link_net_destroy (after the Kotlin pump threads are stopped/joined).
GBA_API int64_t gba_link_net_create_bt(GbaEmu* emu, int is_host, const char* name);
// Sends BYE, detaches the SIO driver on the emu thread, joins the socket thread.
// Call before stopping/destroying the emu, exactly like gba_link_destroy.
GBA_API void gba_link_net_destroy(GbaEmu* emu);
// Link state: 0 connecting, 1 ready, 2 rejected, 3 lost; -1 if there is no link.
GBA_API int gba_link_net_state(GbaEmu* emu);
// Smoothed round-trip time in ms for the overlay, or -1 before the first ACK.
GBA_API int gba_link_net_rtt(GbaEmu* emu);
// The partner's HELLO name (device + game), or "" until connected.
GBA_API const char* gba_link_net_partner(GbaEmu* emu);

// --- RTT measurement (debug Link-test screen, docs/link-protocol.md §11) -----
// Starts a self-contained synthetic ping load on a READY link (no game needed):
// the host streams round-trips and the guest echoes them, one in flight — the
// serial pattern a real synchronous link produces. Call on both sides.
GBA_API void gba_link_net_ping_start(GbaEmu* emu);
// RTT (ms) at percentile [pct_x100] (5000 median, 9500 p95, 10000 max) over the
// recent sample window, or -1 if no samples yet.
GBA_API int gba_link_net_rtt_pct(GbaEmu* emu, int pct_x100);
// Total ping round-trips measured so far.
GBA_API int gba_link_net_ping_count(GbaEmu* emu);

// Total SIO transfers this side has serviced since the link was created (host
// clocks, guest completes). A correctness/throughput counter for the strict
// desktop test; 0 when no link. Read from any thread.
GBA_API uint32_t gba_link_net_transfers(GbaEmu* emu);

// v2.1 M3a: toggle GGPO-style rollback netcode for the active link. OFF by default;
// when off the link uses the shipped v2.0 synchronous driver, unchanged. Set before
// or during a session; the emu thread picks it up. `active` reads the current flag.
GBA_API void gba_link_net_set_rollback(GbaEmu* emu, int on);
GBA_API int gba_link_net_rollback_active(GbaEmu* emu);
// Exchanged-hash desync count this rollback session (0 = healthy).
GBA_API int gba_link_net_rollback_desyncs(GbaEmu* emu);
// Current link mode for the speed chip: 0 = rollback (full speed), 1 = sync
// fallback, -1 = no rollback session.
GBA_API int gba_link_net_rollback_mode(GbaEmu* emu);
// Test/debug: force the fallback mode (-1 auto, 0 rollback, 1 sync) and force
// mispredictions (to exercise the auto-controller's bad-window path).
GBA_API void gba_link_net_rollback_force_mode(GbaEmu* emu, int mode);
GBA_API void gba_link_net_rollback_force_wrong(GbaEmu* emu, int on);
// A-gate test: adversarially mispredict ~pct% of partner words (0 = off).
GBA_API void gba_link_net_rollback_test_mispredict(GbaEmu* emu, int pct);

// --- v2.1 study tooling (debug) ---------------------------------------------
// Record every link transfer (host side) to `path` as CSV "cycle,mode,word0,word1"
// for the rollback feasibility study (docs/rollback-study-howto.md). Start writes
// a fresh file; stop closes it (the file also closes when the link detaches).
GBA_API void gba_link_net_trace_start(GbaEmu* emu, const char* path);
GBA_API void gba_link_net_trace_stop(GbaEmu* emu);
GBA_API uint32_t gba_link_net_trace_count(GbaEmu* emu); // transfers written so far

// Rollback cost probe: queue GBA_CMD_ROLLBACK_PROBE, then once its event lands read
// these — full-state snapshot size (bytes), time to take one snapshot (µs), and
// time to resimulate one frame (µs), measured on THIS device.
GBA_API int gba_rollback_probe_bytes(GbaEmu* emu);
GBA_API int gba_rollback_probe_snap_us(GbaEmu* emu);
GBA_API int gba_rollback_probe_frame_us(GbaEmu* emu);

// Returns 1 (once) if a game reset or save-state load just force-detached the
// link — a live link can't survive either, so the core drops the SIO driver to
// avoid a frozen stale handshake and asks the caller (which owns the link) to
// finish tearing the socket down via gba_link_net_destroy. Poll alongside state;
// self-clearing, so each teardown is reported exactly once.
GBA_API int gba_link_net_took_reset(GbaEmu* emu);

#ifdef __cplusplus
}
#endif

#endif
