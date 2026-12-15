// gba_together.h — v2.2 I2 "Link together" engine (input-layer netplay).
//
// One peer runs BOTH consoles locally on the mGBA lockstep cable (full speed, §16.4) and the
// network carries only per-frame controller inputs; GGPO-style rollback on the input stream
// (§16.5) keeps two peers bit-identical. Carries the mGBA lockstep event-leak workaround
// (§16.6). Desktop-proven on real hardware (§16.7/§16.8). The caller owns the transport: it
// feeds the local input, delivers remote inputs as they arrive, and pumps one step per
// display frame; the engine owns the two cores, the rollback ring, and determinism.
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
// the other is driven by remote input (predicted until it arrives). `inputDelay` is the GGPO
// delay D (speculation lead; ~round(RTT/16.7)+1, clamp 1..4). save paths may be NULL.
// Warms both consoles to a shared baseline. Returns NULL on failure.
GbaTogether* gba_together_create(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int localPlayer, int inputDelay);
void gba_together_destroy(GbaTogether* t);

// Deliver a remote input (the partner's console input for a given frame), as it arrives over
// the transport. Safe to call any time; out-of-window/duplicate frames are ignored.
void gba_together_add_remote_input(GbaTogether* t, uint32_t frame, uint16_t keys);

// Advance one display frame: simulate the new head with `localKeys` (local console) + the
// predicted/known remote input (remote console), snapshot, then confirm any newly-arrived
// remote frames (silently re-simulating on a mispredict). Returns the head frame index just
// simulated, or -1 if stalled (speculation is `inputDelay` ahead of the confirmed remote —
// the caller should wait for more remote input, pacing the frame, and retry).
int gba_together_step(GbaTogether* t, uint16_t localKeys);

// The frame the NEXT step() will simulate (for tagging the local input you send to the peer).
uint32_t gba_together_head_frame(const GbaTogether* t);
uint32_t gba_together_confirmed_frame(const GbaTogether* t); // frames fully confirmed

// The LOCAL console's current framebuffer (240x160 XRGB), valid after step() — the newest
// (head) image; a rollback silently re-renders it before the next step returns. Show this.
const uint32_t* gba_together_local_video(const GbaTogether* t);

// Per-console battery save (for write-back at session end): copies up to `cap` bytes of
// console `which` (0/1)'s save data into `buf`; returns the save size (0 if none).
size_t gba_together_console_save(GbaTogether* t, int which, uint8_t* buf, size_t cap);

// Desync oracle (EWRAM+IWRAM of both consoles) at the confirmed state — exchange + compare
// with the peer to detect a desync. Stats for tuning.
uint64_t gba_together_committed_hash(GbaTogether* t);
uint32_t gba_together_rollbacks(const GbaTogether* t);
uint64_t gba_together_resim_frames(const GbaTogether* t);

#endif // GBA_TOGETHER_H
