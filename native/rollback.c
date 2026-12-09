// rollback.c — see rollback.h. Desktop M1 rollback engine (uses the mGBA core API
// directly, like native/test/determinism_test.c, for frame-exact control).
#include "rollback.h"

#include <mgba/core/core.h>
#include <mgba/core/serialize.h>
#include <mgba/internal/gba/gba.h>   // struct GBA, memory.io
#include <mgba/internal/gba/io.h>    // GBA_REG, SIOMLT_SEND
#include <mgba/internal/gba/sio.h>   // struct GBASIO / GBASIODriver, register helpers
#include <mgba-util/vfs.h>           // VFileMemChunk / VFileFromConstMemory

#include <stddef.h>
#include <stdlib.h>
#include <string.h>

// No METADATA (timestamp/screenshot differ between identical states); compare the
// machine state + save data + RTC — exactly what rollback restores (see §12(c)).
#define RB_STATE_FLAGS (SAVESTATE_SAVEDATA | SAVESTATE_RTC)
#define RB_MAX_TF 16384   // transfers per frame cap (asserted); strict ROM << this
// v2.1 M3-A: the word index is CANONICAL — gi = frameIndex*RB_MAXK + j. Unlike a
// cumulative counter, this never inherits a speculative cadence (a mispredict that
// changes transfers/frame can't shift the index), so both peers pair words by the
// same gi even when values are re-sent corrected. RB_MAXK must exceed any frame's
// transfer count (link ROMs do <= ~9/frame; 64 is ample).
#define RB_MAXK 64u

typedef struct {
	uint32_t frameIndex;
	uint32_t firstTransfer;      // global index of this frame's first transfer
	uint16_t nTransfers;
	uint16_t used[RB_MAX_TF];     // remote word used for each transfer this frame
	uint16_t local[RB_MAX_TF];    // our own (local) word sent on each transfer
	uint8_t* state;              // snapshot at END of this frame
	size_t cap, len;
	uint64_t hash;
} RbSlot;

struct RollbackEngine {
	struct GBASIODriver sio;      // embedded; recover engine via offsetof
	struct mCore* core;
	int R, L;
	RbPredictFn predict;
	RbTruthFn truth;
	RbCommitFn commit;
	void* ctx;

	RbSlot* ring;                 // R slots (the speculative / predicted line)
	// The CONFIRMED line: the committed state at the end of the last confirmed frame
	// (initialised to the pre-frame-0 boot state). A rollback always restarts from
	// here — never from a ring slot, which may still hold a speculative, uncorrected
	// state for a frame that has not been confirmed yet.
	uint8_t* confState;
	size_t confCap, confLen;

	int64_t head;                 // speculative head frame (-1 before first step)
	uint32_t confirmed;           // next frame to confirm

	// during-sim context (set before each runFrame, read in the SIO callback)
	RbSlot* curSlot;
	uint32_t gXfer;              // GLOBAL transfer counter (monotonic; reset on resim).
	                            // Robust to transfers that span a frame boundary.
	uint32_t curInFrame;         // index within the current frame (for used[])
	bool policyTruth;

	// stats
	uint32_t rollbacks;
	uint64_t resimFrames;
	uint64_t transfers;
	uint32_t snapBytes;
	uint32_t maxTf;
};

static uint64_t fnv1a(const uint8_t* p, size_t n) {
	uint64_t h = 1469598103934665603ULL;
	for (size_t i = 0; i < n; ++i) {
		h ^= p[i];
		h *= 1099511628211ULL;
	}
	return h;
}

static void snapshot_into(struct mCore* core, uint8_t** buf, size_t* cap, size_t* len) {
	struct VFile* vf = VFileMemChunk(NULL, 0);
	mCoreSaveStateNamed(core, vf, RB_STATE_FLAGS);
	ssize_t sz = vf->size(vf);
	if ((size_t) sz > *cap) {
		*buf = realloc(*buf, (size_t) sz);
		*cap = (size_t) sz;
	}
	vf->seek(vf, 0, SEEK_SET);
	vf->read(vf, *buf, (size_t) sz);
	vf->close(vf);
	*len = (size_t) sz;
}

static void restore_from(struct mCore* core, const uint8_t* buf, size_t len) {
	struct VFile* vf = VFileFromConstMemory(buf, len);
	mCoreLoadStateNamed(core, vf, SAVESTATE_RTC);
	vf->close(vf);
}

#define ENGINE_FROM(d) ((RollbackEngine*) ((char*) (d) - offsetof(RollbackEngine, sio)))

// --- Multiplayer SIO driver (player 0 / clock owner), modelled on the bridge's
// net driver but synchronous: the remote word comes from the engine, not a socket.
static bool rbDrvInit(struct GBASIODriver* d) { (void) d; return true; }
static void rbDrvDeinit(struct GBASIODriver* d) { (void) d; }
static void rbDrvReset(struct GBASIODriver* d) { (void) d; }
static uint32_t rbDrvId(const struct GBASIODriver* d) { (void) d; return 0x6C6C6F52u; } // 'Roll'
static void rbDrvSetMode(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; }
static bool rbDrvHandlesMode(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; return true; }
static int rbDrvConnectedDevices(struct GBASIODriver* d) { (void) d; return 1; }
static int rbDrvDeviceId(struct GBASIODriver* d) { (void) d; return 0; }

static uint16_t rbDrvWriteSIOCNT(struct GBASIODriver* d, uint16_t value) {
	if (d->p->mode == GBA_SIO_MULTI) {
		value = GBASIOMultiplayerSetReady(value, 1);
		d->p->rcnt = GBASIORegisterRCNTSetSd(d->p->rcnt, 1);
		value = GBASIOMultiplayerClearSlave(value); // player 0 is the parent
	}
	return value;
}
static uint16_t rbDrvWriteRCNT(struct GBASIODriver* d, uint16_t value) { (void) d; return value; }

static bool rbDrvStart(struct GBASIODriver* d) { (void) d; return true; } // schedule completion

// The engine's send word for the current SIO mode (right-aligned).
static uint16_t rbOwnWord(struct GBASIO* sio) {
	return (uint16_t) sio->p->memory.io[GBA_REG(SIOMLT_SEND)];
}

static uint16_t rbRemoteFor(RollbackEngine* e, uint16_t own) {
	uint32_t gi = e->curSlot->firstTransfer + e->curInFrame; // canonical: frame*RB_MAXK + j
	uint16_t remote = e->policyTruth ? e->truth(e->ctx, gi)
			: e->predict(e->ctx, gi, own);
	if (e->curInFrame < RB_MAX_TF) {
		e->curSlot->used[e->curInFrame] = remote;
		e->curSlot->local[e->curInFrame] = own;
	}
	e->curInFrame++;
	return remote;
}

static void rbDrvFinishMulti(struct GBASIODriver* d, uint16_t data[4]) {
	RollbackEngine* e = ENGINE_FROM(d);
	uint16_t me = rbOwnWord(d->p);
	uint16_t peer = rbRemoteFor(e, me);
	data[0] = me;        // SIOMULTI0 = player 0 (us)
	data[1] = peer;      // SIOMULTI1 = player 1 (partner)
	data[2] = 0xFFFF;
	data[3] = 0xFFFF;
}
static uint8_t rbDrvFinishN8(struct GBASIODriver* d) {
	RollbackEngine* e = ENGINE_FROM(d);
	return (uint8_t) rbRemoteFor(e, rbOwnWord(d->p));
}
static uint32_t rbDrvFinishN32(struct GBASIODriver* d) {
	RollbackEngine* e = ENGINE_FROM(d);
	return rbRemoteFor(e, rbOwnWord(d->p));
}

static void install_driver(RollbackEngine* e) {
	memset(&e->sio, 0, sizeof(e->sio));
	e->sio.init = rbDrvInit;
	e->sio.deinit = rbDrvDeinit;
	e->sio.reset = rbDrvReset;
	e->sio.driverId = rbDrvId;
	e->sio.setMode = rbDrvSetMode;
	e->sio.handlesMode = rbDrvHandlesMode;
	e->sio.connectedDevices = rbDrvConnectedDevices;
	e->sio.deviceId = rbDrvDeviceId;
	e->sio.writeSIOCNT = rbDrvWriteSIOCNT;
	e->sio.writeRCNT = rbDrvWriteRCNT;
	e->sio.start = rbDrvStart;
	e->sio.finishMultiplayer = rbDrvFinishMulti;
	e->sio.finishNormal8 = rbDrvFinishN8;
	e->sio.finishNormal32 = rbDrvFinishN32;
	e->core->setPeripheral(e->core, mPERIPH_GBA_LINK_PORT, &e->sio);
}

// Simulate one frame F into ring slot F, consuming remote words by policy (truth
// for a just-confirmed frame, prediction otherwise); snapshot + hash the result.
static void simulate_frame(RollbackEngine* e, uint32_t F, bool policyTruth) {
	RbSlot* slot = &e->ring[F % e->R];
	slot->frameIndex = F;
	slot->firstTransfer = F * RB_MAXK; // canonical frame base (never speculative)
	e->curSlot = slot;
	e->curInFrame = 0;
	e->policyTruth = policyTruth;
	e->core->runFrame(e->core);
	slot->nTransfers = (uint16_t) e->curInFrame;
	if (e->curInFrame > e->maxTf) e->maxTf = e->curInFrame;
	snapshot_into(e->core, &slot->state, &slot->cap, &slot->len);
	slot->hash = fnv1a(slot->state, slot->len);
	if (!e->snapBytes) e->snapBytes = (uint32_t) slot->len;
}

RollbackEngine* rbCreate(struct mCore* core, int ringDepth, int confirmLag,
		int warmupFrames, RbPredictFn predict, RbTruthFn truth, RbCommitFn commit, void* ctx) {
	if (ringDepth <= confirmLag + 1) return NULL;
	RollbackEngine* e = calloc(1, sizeof(*e));
	if (!e) return NULL;
	e->core = core;
	e->R = ringDepth;
	e->L = confirmLag;
	e->predict = predict;
	e->truth = truth;
	e->commit = commit;
	e->ctx = ctx;
	e->ring = calloc((size_t) ringDepth, sizeof(RbSlot));
	e->head = -1;
	e->confirmed = 0;
	install_driver(e);
	// Warm up past boot WITH the driver installed, feeding truth words, so the link
	// ROM reaches a steady in-phase state (warming up without a driver would let the
	// game see empty transfers and latch a link error). gXfer stays continuous into
	// the real run so the partner's word keeps incrementing seamlessly.
	for (int i = 0; i < warmupFrames; ++i) {
		e->curSlot = &e->ring[0]; // scratch; overwritten by real frame 0
		e->curInFrame = 0;
		e->policyTruth = true;
		e->core->runFrame(e->core);
	}
	// The confirmed line starts at this post-warmup state.
	snapshot_into(core, &e->confState, &e->confCap, &e->confLen);
	return e;
}

void rbDestroy(RollbackEngine* e) {
	if (!e) return;
	e->core->setPeripheral(e->core, mPERIPH_GBA_LINK_PORT, NULL);
	for (int i = 0; i < e->R; ++i) free(e->ring[i].state);
	free(e->ring);
	free(e->confState);
	free(e);
}

// Advance the speculative head one frame, then confirm every frame from the current
// confirmed point up through `maxConfirmFrame` (inclusive) that the partner's final
// words are available for — rolling back + resimulating any whose prediction was
// wrong. `maxConfirmFrame` is the live link's flow-control gate: the caller only
// raises it once the partner's words for that frame are final (delivered, won't be
// re-sent), so a confirm never commits a non-final word → no desync. Returns the
// number of frames resimulated this step.
// Confirm every frame from the current confirmed point up through min(maxConfirmFrame,
// head-1) whose prediction can be checked, rolling back + resimulating on a mismatch.
// Does NOT advance the head — so the caller can keep confirming (and un-stick the
// speculation cap) even when it must stop speculating. Returns frames resimulated.
int rbConfirmUpTo(RollbackEngine* e, int64_t maxConfirmFrame) {
	int resimmed = 0;
	uint32_t F = (uint32_t) e->head; // the current speculative head (already simulated)
	while ((int64_t) e->confirmed <= maxConfirmFrame && (int64_t) e->confirmed < e->head) {
		uint32_t C = e->confirmed;
		RbSlot* cs = &e->ring[C % e->R];
		bool mismatch = false;
		for (uint16_t j = 0; j < cs->nTransfers && !mismatch; ++j) {
			if (cs->used[j] != e->truth(e->ctx, cs->firstTransfer + j)) {
				mismatch = true;
			}
		}
		if (mismatch) {
			e->rollbacks++;
			// Restart from the CONFIRMED line (end of frame C-1), never a ring slot:
			// resim C with the truth words (→ canonical, committable C), then C+1..head
			// with predictions to rebuild the speculative line.
			restore_from(e->core, e->confState, e->confLen);
			for (uint32_t G = C; G <= F; ++G) {
				simulate_frame(e, G, /*policyTruth=*/ (G == C));
				e->resimFrames++;
				resimmed++;
			}
			cs = &e->ring[C % e->R]; // re-fetch (slot rewritten by the resim)
		}
		// Advance the confirmed line to the end of the now-committed frame C.
		if (cs->len > e->confCap) { e->confState = realloc(e->confState, cs->len); e->confCap = cs->len; }
		memcpy(e->confState, cs->state, cs->len);
		e->confLen = cs->len;
		e->transfers += cs->nTransfers;
		e->commit(e->ctx, C, cs->hash);
		e->confirmed = C + 1;
	}
	return resimmed;
}

// Advance the speculative head one frame, then confirm up through maxConfirmFrame.
int rbStepGated(RollbackEngine* e, int64_t maxConfirmFrame) {
	++e->head;
	simulate_frame(e, (uint32_t) e->head, /*policyTruth=*/ false); // speculative head
	return rbConfirmUpTo(e, maxConfirmFrame);
}

// Fixed-lag wrapper (desktop M1/M2 oracles): confirm the frame that is now L old.
int rbStep(RollbackEngine* e) {
	return rbStepGated(e, e->head + 1 - (int64_t) e->L);
}

void rbRestoreConfirmed(RollbackEngine* e) {
	restore_from(e->core, e->confState, e->confLen);
}

int rbHeadLocal(const RollbackEngine* e, uint32_t* firstTransfer, const uint16_t** words) {
	if (e->head < 0) return 0;
	const RbSlot* s = &e->ring[(uint32_t) e->head % e->R];
	if (firstTransfer) *firstTransfer = s->firstTransfer;
	if (words) *words = s->local;
	return s->nTransfers;
}

uint32_t rbConfirmLag(const RollbackEngine* e) { return (uint32_t) e->L; }

int rbFrameRemote(const RollbackEngine* e, uint32_t frame, const uint16_t** words) {
	const RbSlot* s = &e->ring[frame % e->R];
	if (s->frameIndex != frame) return -1; // scrolled out of the ring
	if (words) *words = s->used;
	return s->nTransfers;
}

// Our own words for a frame + its canonical first gi (frame*RB_MAXK) — for streaming
// / re-sending to the peer. Returns the transfer count, or -1 if scrolled out.
int rbFrameLocal(const RollbackEngine* e, uint32_t frame, uint32_t* firstGi, const uint16_t** words) {
	const RbSlot* s = &e->ring[frame % e->R];
	if (s->frameIndex != frame) return -1;
	if (firstGi) *firstGi = s->firstTransfer;
	if (words) *words = s->local;
	return s->nTransfers;
}

// Flow control for the live link: the gi range the NEXT rbStep will confirm. The
// caller must have the partner's words up to *maxGiExclusive before stepping, else
// the confirm would read an undelivered word. Returns 0 if the next step confirms
// nothing yet (still filling the first `confirmLag` frames) — step freely then.
int rbPendingConfirm(const RollbackEngine* e, uint32_t* maxGiExclusive) {
	int64_t nextHead = e->head + 1;
	if (nextHead < e->L) return 0; // no confirm until the pipeline fills
	uint32_t C = (uint32_t) (nextHead - e->L);
	const RbSlot* s = &e->ring[C % e->R];
	if (s->frameIndex != C) return 0; // not in ring yet: don't gate
	if (maxGiExclusive) *maxGiExclusive = s->firstTransfer + s->nTransfers;
	return 1;
}

uint32_t rbHeadFrame(const RollbackEngine* e) { return (uint32_t) (e->head + 1); }
uint32_t rbConfirmedFrame(const RollbackEngine* e) { return e->confirmed; }
uint64_t rbTransfers(const RollbackEngine* e) { return e->transfers; }
uint32_t rbRollbacks(const RollbackEngine* e) { return e->rollbacks; }
uint64_t rbResimFrames(const RollbackEngine* e) { return e->resimFrames; }
uint32_t rbSnapBytes(const RollbackEngine* e) { return e->snapBytes; }
uint32_t rbMaxTransfersPerFrame(const RollbackEngine* e) { return e->maxTf; }
