// rollback.h — v2.1 GGPO-style rollback engine for the emulated link (desktop M1).
//
// Wraps one mGBA core running the Multiplayer link ROM as the clock owner and
// drives it with speculative execution: each frame predicts the partner's SIO
// word(s), runs at full speed, and snapshots into a ring. When the partner's real
// word for a frame arrives `confirmLag` frames later, the engine confirms it — and
// on a misprediction it restores the pre-divergence snapshot and re-simulates the
// affected frames with the corrected words (silently; see RbCommitFn). The
// committed state is therefore always identical to a non-speculative run — which is
// what the desktop test proves against a ground-truth core.
//
// Input unit is (frame -> its transfers' remote words), per docs/link-protocol.md
// §13. Desktop-only; the live-net integration is M2.
#ifndef GBA_ROLLBACK_H
#define GBA_ROLLBACK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct mCore;
struct GBASIO;

typedef struct RollbackEngine RollbackEngine;

// Ground truth for a transfer's remote (partner) word, by global transfer index.
// In the test this is the partner's deterministic counter; in production it is the
// word that arrived over the net. Consulted only at confirmation / resim time.
typedef uint16_t (*RbTruthFn)(void* ctx, uint32_t transferIndex);

// Predict a not-yet-confirmed transfer's remote word from what we know now: the
// global transfer index and our own outgoing word this transfer.
typedef uint16_t (*RbPredictFn)(void* ctx, uint32_t transferIndex, uint16_t ownWord);

// Called exactly once per frame, in frame order, the moment the frame is CONFIRMED
// (its state will never change again) — this is the only point audio may be emitted
// and video presented. Speculative and resimulated frames never call it. `stateHash`
// is the committed machine-state hash (for the test's both-sides comparison).
typedef void (*RbCommitFn)(void* ctx, uint32_t frameIndex, uint64_t stateHash);

// Create an engine around `core` (already init'd, ROM loaded, reset, video buffer
// set). ringDepth must be > confirmLag + 1. Installs a Multiplayer SIO driver on the
// core as player 0, then advances `warmupFrames` past boot feeding TRUTH words (so
// the link ROM reaches a steady, in-phase state) — that post-warmup state becomes
// the confirmed baseline. Warming up without the driver would let the game latch a
// spurious link error, so the engine owns the warmup.
RollbackEngine* rbCreate(struct mCore* core, int ringDepth, int confirmLag,
		int warmupFrames, RbPredictFn predict, RbTruthFn truth, RbCommitFn commit, void* ctx);
void rbDestroy(RollbackEngine* e);

// Advance the speculative head by one frame, then confirm the frame that is now
// `confirmLag` old (rolling back + resimulating if its prediction was wrong).
// Returns the number of frames resimulated this step (0 = no rollback).
int rbStep(RollbackEngine* e);

// Live-link variant: advance the head one frame, then confirm every frame up through
// `maxConfirmFrame` whose partner words are final (the caller gates this on the
// partner's confirmed frontier). Returns frames resimulated.
int rbStepGated(RollbackEngine* e, int64_t maxConfirmFrame);
// Confirm (and roll back) up through maxConfirmFrame WITHOUT advancing the head — for
// when the caller must stop speculating (ring/latency cap) but can still confirm.
int rbConfirmUpTo(RollbackEngine* e, int64_t maxConfirmFrame);

// Restore the core to the last CONFIRMED (committed) state — e.g. to inspect the
// committed machine state after a soak (a self-checking link ROM latches an error
// into that state if any committed frame ever desynced).
void rbRestoreConfirmed(RollbackEngine* e);

// The local words our core produced on the current speculative HEAD frame (to send
// to the peer). Returns the transfer count; *firstTransfer = the first global index,
// *words = pointer to that many local words. Valid until the next rbStep.
int rbHeadLocal(const RollbackEngine* e, uint32_t* firstTransfer, const uint16_t** words);
uint32_t rbConfirmLag(const RollbackEngine* e);

// The remote (partner) words committed for a given frame — for a cross-peer
// desync hash. Returns the transfer count and sets *words, or -1 if the frame has
// already scrolled out of the ring.
int rbFrameRemote(const RollbackEngine* e, uint32_t frame, const uint16_t** words);
// Our own words for a frame + its canonical first gi; -1 if scrolled out of the ring.
int rbFrameLocal(const RollbackEngine* e, uint32_t frame, uint32_t* firstGi, const uint16_t** words);

// Flow control (live link): sets *maxGiExclusive to the partner-word gi range the
// NEXT rbStep will confirm; the caller must have delivered words up to there before
// stepping. Returns 0 while the pipeline is still filling (step freely).
int rbPendingConfirm(const RollbackEngine* e, uint32_t* maxGiExclusive);

uint32_t rbHeadFrame(const RollbackEngine* e);       // speculative head (frames advanced)
uint32_t rbConfirmedFrame(const RollbackEngine* e);  // last committed frame + 1
uint64_t rbTransfers(const RollbackEngine* e);        // total transfers serviced (committed path)
uint32_t rbRollbacks(const RollbackEngine* e);        // rollback events
uint64_t rbResimFrames(const RollbackEngine* e);      // total frames resimulated
uint32_t rbSnapBytes(const RollbackEngine* e);        // snapshot size
uint32_t rbMaxTransfersPerFrame(const RollbackEngine* e);

#endif
