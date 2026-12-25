// gba_together.h — v2.2 I2 "Link together" engine (input-layer netplay).
//
// One peer runs BOTH consoles locally on the mGBA lockstep cable (full speed, §16.4) and the
// network carries only per-frame controller inputs. Sync is by FIXED INPUT DELAY (§16.9): every
// frame is simulated exactly once, only when both consoles' inputs for it are known — NO rollback
// and NO savestate restore in the loop. (Rollback was tried and abandoned: re-simulating a link
// transfer from a savestate restore is not deterministic for the clock owner in this cooperative
// mGBA lockstep setup, so it desynced real trades — proven with the keylinkdata ROM, 2026-12-25.)
// Two local deterministic cores fed identical delayed inputs are bit-identical by construction.
// The caller owns the transport: it feeds the local input, delivers remote inputs as they arrive,
// sends our per-frame input (gba_together_pending_send) to the peer, and pumps one step per frame.
//
// Gated OUT of release (GBA_TOGETHER_ENABLED); desktop/debug only until I2 ships.
#ifndef GBA_TOGETHER_H
#define GBA_TOGETHER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct GbaTogether GbaTogether;

// Create an engine running two consoles: player 0's console loads romA(+saveA), player 1's
// loads romB(+saveB). `localPlayer` (0/1) is which console THIS peer drives with local input;
// the other is driven by the partner's input. `inputDelay` is the fixed delay D (frames the
// live input is buffered/sent ahead, so the partner's input for a frame arrives before it is
// simulated; ~round(RTT/16.7)+1, clamp 1..4). save paths may be NULL. Warms both consoles to a
// shared baseline. Returns NULL on failure.
GbaTogether* gba_together_create(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int localPlayer, int inputDelay);
void gba_together_destroy(GbaTogether* t);

// Deliver a remote input (the partner's console input for a given frame), as it arrives over
// the transport. Safe to call any time; duplicates are harmless.
void gba_together_add_remote_input(GbaTogether* t, uint32_t frame, uint16_t keys);

// Advance one display frame. `localKeys` is the LIVE local input; it is buffered to drive frame
// head+D (and must be sent to the peer — see gba_together_pending_send). The frame actually
// simulated uses our input from D frames ago plus the partner's input for that frame. Returns the
// frame index simulated, or -1 if the partner's input for it has not arrived yet (the caller
// should pace the frame and retry; a stall never desyncs).
int gba_together_step(GbaTogether* t, uint16_t localKeys);

// Our input the caller must send to the peer after a successful step, tagged with the future
// frame it drives on both peers. (Lets the transport stay frame-tagged without knowing D.)
void gba_together_pending_send(const GbaTogether* t, uint32_t* frame, uint16_t* keys);

// The frame the NEXT step() will simulate.
uint32_t gba_together_head_frame(const GbaTogether* t);
uint32_t gba_together_confirmed_frame(const GbaTogether* t); // == frames simulated (all final)

// The LOCAL console's current framebuffer (240x160 XRGB), valid after step() — the newest image.
const uint32_t* gba_together_local_video(const GbaTogether* t);

// The LOCAL console's audio: its live sample buffer + current sample rate (the bridge resamples
// this to the device rate and plays it; the remote console's audio is not played). The rate can
// change at boot (FireRed → 65536Hz), so re-read it and re-point the resampler when it does.
struct mAudioBuffer;
struct mAudioBuffer* gba_together_local_audio_buffer(GbaTogether* t);
unsigned gba_together_local_audio_rate(GbaTogether* t);

// Per-console battery save (for write-back at session end): copies up to `cap` bytes of
// console `which` (0/1)'s save data into `buf`; returns the save size (0 if none).
size_t gba_together_console_save(GbaTogether* t, int which, uint8_t* buf, size_t cap);

// Desync oracle (EWRAM+IWRAM of both consoles) at the current (final) frame — exchange + compare
// with the peer (keyed by frame) to detect a desync. rollbacks/resim_frames always return 0 under
// fixed input delay (no rollback); kept for ABI/overlay compatibility.
uint64_t gba_together_committed_hash(GbaTogether* t);
uint32_t gba_together_rollbacks(const GbaTogether* t);
uint64_t gba_together_resim_frames(const GbaTogether* t);

#endif // GBA_TOGETHER_H
