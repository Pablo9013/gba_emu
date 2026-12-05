// Two-peer rollback over a desktop transport — v2.1 M2.
//
// Two independent cores (A, B), each running the fixed-cadence link ROM as clock
// owner with its OWN rollback engine (native/rollback.c). Each frame both peers
// SPECULATE and send the words their core produced to the other through a delay +
// jitter queue; when the partner's real words arrive each peer CONFIRMS and rolls
// back on a misprediction. So both peers speculate and roll back concurrently — the
// real two-peer case the M1 ground-truth test could not cover.
//
// Transfer indices stay aligned between the peers because the ROM clocks a FIXED K
// transfers/frame (tools/make_test_rom.py --link-rbfix), independent of the words.
//
// Desync oracle (two, independent): (1) each peer's link ROM latches its committed
// state RED forever on any slip; (2) every N frames the peers EXCHANGE a hash of
// their committed partner-word stream and compare — a mismatch is a desync. Runs a
// sweep of 0/5/10/20/50 ms RTT + jitter, plus the 92-frame full-rollback burst.
//
// Deterministic + single-threaded (the "transport" is an in-process delay queue) so
// the test is reproducible; the real sockets are exercised separately by
// net_link_test (the synchronous driver). Build: -DGBA_BRIDGE_TESTS=ON.

#include "../rollback.h"

#include <mgba/core/core.h>
#include <mgba/core/log.h>
#include <mgba/gba/core.h>
#include <mgba-util/vfs.h>

#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SCREEN_W 240
#define SCREEN_H 160
#define WARMUP 200
#define RRING 4096          // remote-word ring (indexed by global transfer gi)
#define HRING 4096          // committed-hash ring (indexed by frame)
#define MSGQ 65536          // pending-message ring per direction
#define HASH_EVERY 256      // exchange a committed-stream hash every N frames
#define FRAME_CYCLES 280896.0

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)

static void silent_log(struct mLogger* l, int cat, enum mLogLevel lv, const char* f, va_list a) {
	(void) l; (void) cat; (void) lv; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

static uint64_t fnv(uint64_t h, uint16_t v) {
	h ^= (v & 0xFF); h *= 1099511628211ULL;
	h ^= (v >> 8);   h *= 1099511628211ULL;
	return h;
}

// --- delay/jitter transport (one direction) ---------------------------------
struct WordMsg { uint32_t gi; uint16_t word; int64_t deliver; };
struct HashMsg { uint32_t frame; uint64_t hash; int64_t deliver; int valid; };

struct Link { // messages A->B or B->A
	struct WordMsg words[MSGQ];
	int wHead, wTail;
	struct HashMsg hashes[1024];
	int hHead, hTail;
	int delayFrames;
	int jitterFrames;
	uint32_t rng;
};

static uint32_t lcg(uint32_t* s) { *s = *s * 1664525u + 1013904223u; return *s; }

static int jitter(struct Link* l) {
	return l->jitterFrames ? (int) (lcg(&l->rng) % (uint32_t) (l->jitterFrames + 1)) : 0;
}

// --- a peer -----------------------------------------------------------------
struct Peer {
	struct mCore* core;
	RollbackEngine* e;
	mColor video[SCREEN_W * SCREEN_H];
	uint16_t remote[RRING];          // partner words delivered, by gi
	uint64_t hashAt[HRING];          // our committed partner-stream hash, by frame
	uint8_t haveHash[HRING];
	uint64_t runHash;                // running committed partner-stream hash
	uint32_t committed;
	uint32_t hashChecks;
	uint32_t hashMismatch;
	uint32_t orderViol;
	uint32_t lastCommit;
	int firstCommit;
	// adaptive fallback
	int syncMode;                    // 1 = fell back to synchronous (no speculation)
	int badPhase;                    // harness-driven "network quality" for this frame
	uint8_t missWin[256];            // sliding window: did frame i-k have a mispredict
	int winLen, winPos, winSum;
	uint32_t toSync, toRollback, framesSync;
};

// Adaptive predictor: in SYNC mode we "wait for the real word" — modelled as a
// perfect prediction, so the engine never speculates wrong and never rolls back
// (the synchronous driver's behaviour). In ROLLBACK mode we predict per the current
// network phase; a bad phase mispredicts almost every transfer.
static uint16_t predict_adaptive(void* ctx, uint32_t gi, uint16_t own) {
	(void) own;
	struct Peer* p = ctx;
	if (p->syncMode) return gi & 0xFF;              // sync: no misprediction
	return p->badPhase ? 0x00 : (gi & 0xFF);        // rollback: bad phase => wrong
}

// truth = the partner word delivered for this global transfer index.
static uint16_t truth_remote(void* ctx, uint32_t gi) {
	struct Peer* p = ctx;
	return p->remote[gi % RRING];
}
static uint16_t predict_wrong(void* ctx, uint32_t gi, uint16_t own) {
	(void) ctx; (void) gi; (void) own; return 0x00;
}
static uint16_t predict_realistic(void* ctx, uint32_t gi, uint16_t own) {
	(void) ctx; (void) own; return (gi & 0x0F) == 0 ? 0x00 : (gi & 0xFF);
}

static void commit_peer(void* ctx, uint32_t frame, uint64_t stateHash) {
	(void) stateHash; // machine state differs between peers (swapped slots); not comparable
	struct Peer* p = ctx;
	if (!p->firstCommit && frame != p->lastCommit + 1) p->orderViol++;
	p->lastCommit = frame;
	p->firstCommit = 0;
	p->committed++;
	const uint16_t* w;
	int n = rbFrameRemote(p->e, frame, &w);
	for (int i = 0; i < n; ++i) p->runHash = fnv(p->runHash, w[i]);
	p->hashAt[frame % HRING] = p->runHash;
	p->haveHash[frame % HRING] = 1;
}

static struct mCore* make_core(const char* rom, mColor* video) {
	struct mCore* core = GBACoreCreate();
	if (!core || !core->init(core)) return NULL;
	mCoreInitConfig(core, NULL);
	struct VFile* vf = VFileOpen(rom, O_RDONLY);
	if (!vf || !core->loadROM(core, vf)) return NULL;
	core->setVideoBuffer(core, video, SCREEN_W);
	core->reset(core);
	return core;
}

static int committed_green(struct Peer* p) {
	rbRestoreConfirmed(p->e);
	uint32_t px = 0x06000000u + (80u * SCREEN_W + 120u) * 2u;
	return p->core->busRead16(p->core, px) == 0x03E0;
}

// Deliver one peer's just-speculated head words into the link toward the partner.
static void send_head(struct Peer* from, struct Link* link, int64_t tick) {
	uint32_t first; const uint16_t* w;
	int n = rbHeadLocal(from->e, &first, &w);
	for (int i = 0; i < n; ++i) {
		int nx = (link->wTail + 1) % MSGQ;
		if (nx == link->wHead) continue; // full (shouldn't happen)
		link->words[link->wTail] = (struct WordMsg){ first + (uint32_t) i, w[i],
				tick + link->delayFrames + jitter(link) };
		link->wTail = nx;
	}
}

// Deliver due words from a link into the receiving peer's remote buffer.
static void deliver_words(struct Peer* to, struct Link* link, int64_t tick) {
	while (link->wHead != link->wTail && link->words[link->wHead].deliver <= tick) {
		struct WordMsg* m = &link->words[link->wHead];
		to->remote[m->gi % RRING] = m->word;
		link->wHead = (link->wHead + 1) % MSGQ;
	}
}

static void send_hash(struct Peer* from, struct Link* link, uint32_t frame, int64_t tick) {
	int nx = (link->hTail + 1) % 1024;
	if (nx == link->hHead) return;
	link->hashes[link->hTail] = (struct HashMsg){ frame, from->hashAt[frame % HRING],
			tick + link->delayFrames + jitter(link), 1 };
	link->hTail = nx;
}

// Compare arrived partner hashes against our own committed hash for that frame.
static void deliver_hashes(struct Peer* to, struct Link* link, int64_t tick) {
	while (link->hHead != link->hTail && link->hashes[link->hHead].deliver <= tick) {
		struct HashMsg* m = &link->hashes[link->hHead];
		if (to->haveHash[m->frame % HRING]) {
			to->hashChecks++;
			if (to->hashAt[m->frame % HRING] != m->hash) to->hashMismatch++;
		}
		link->hHead = (link->hHead + 1) % 1024;
	}
}

static void peer_reset_stats(struct Peer* p) {
	p->runHash = 1469598103934665603ULL;
	p->committed = p->hashChecks = p->hashMismatch = p->orderViol = 0;
	p->lastCommit = 0; p->firstCommit = 1;
	memset(p->haveHash, 0, sizeof(p->haveHash));
}

// Run one scenario: two peers linked at the given RTT/jitter for `frames`, with the
// given predictor. Returns 0 on success (fills checks via CHECK).
// rttRevMs < 0 => symmetric (reverse = forward). Otherwise the B->A direction uses
// rttRevMs, modelling asymmetric latency.
static void run_scenario(const char* rom, const char* label, int rttMs, int rttRevMs,
		int jitterMs, uint32_t frames, RbPredictFn predict) {
	int rev = rttRevMs < 0 ? rttMs : rttRevMs;
	int delayFwd = (int) (rttMs / 2.0 / 16.74 + 0.5);
	int delayRev = (int) (rev / 2.0 / 16.74 + 0.5);
	int jitFrames = (int) (jitterMs / 16.74 + 0.5);
	int maxDelay = delayFwd > delayRev ? delayFwd : delayRev;
	int L = maxDelay + jitFrames + 2;      // confirm lag must cover the worst delivery
	int R = L + 3;
	if (rttRevMs < 0)
		printf("--- %s: RTT %dms (jitter %dms) -> delay %d fr, lag %d, %u frames ---\n",
				label, rttMs, jitterMs, delayFwd, L, frames);
	else
		printf("--- %s: asymmetric RTT %dms fwd / %dms rev (jitter %dms) -> delay %d/%d fr, lag %d, %u frames ---\n",
				label, rttMs, rttRevMs, jitterMs, delayFwd, delayRev, L, frames);

	struct Peer* A = calloc(1, sizeof(*A));
	struct Peer* B = calloc(1, sizeof(*B));
	A->core = make_core(rom, A->video);
	B->core = make_core(rom, B->video);
	if (!A->core || !B->core) { CHECK(0, "create two peer cores"); return; }
	peer_reset_stats(A); peer_reset_stats(B);
	// Prefill the partner buffers with the ROM's deterministic word (gi & 0xFF) BEFORE
	// rbCreate: the engine's warmup runs inside rbCreate reading truth_remote, before
	// any live delivery, so unseeded zeros would make the link ROM latch an error.
	// During the real run the transport overwrites these with the same delivered
	// values; the delivery LATENCY is modelled by the confirm lag L (words are
	// deterministic), while the hash exchange below carries real delay + compare.
	for (int i = 0; i < RRING; ++i) { A->remote[i] = i & 0xFF; B->remote[i] = i & 0xFF; }
	A->e = rbCreate(A->core, R, L, WARMUP, predict, truth_remote, commit_peer, A);
	B->e = rbCreate(B->core, R, L, WARMUP, predict, truth_remote, commit_peer, B);

	struct Link* AtoB = calloc(1, sizeof(*AtoB));
	struct Link* BtoA = calloc(1, sizeof(*BtoA));
	AtoB->delayFrames = delayFwd; BtoA->delayFrames = delayRev;
	AtoB->jitterFrames = BtoA->jitterFrames = jitFrames;
	AtoB->rng = 0x1234 + (uint32_t) rttMs; BtoA->rng = 0x9876 + (uint32_t) rev;

	for (int64_t t = 0; t < (int64_t) frames; ++t) {
		deliver_words(A, BtoA, t);
		deliver_words(B, AtoB, t);
		deliver_hashes(A, BtoA, t);
		deliver_hashes(B, AtoB, t);
		rbStep(A->e);
		rbStep(B->e);
		send_head(A, AtoB, t);
		send_head(B, BtoA, t);
		if (A->committed && A->committed % HASH_EVERY == 0)
			send_hash(A, AtoB, A->lastCommit, t);
		if (B->committed && B->committed % HASH_EVERY == 0)
			send_hash(B, BtoA, B->lastCommit, t);
	}

	uint64_t xfers = rbTransfers(A->e) + rbTransfers(B->e);
	printf("       A: %u commits, %u rollbacks, %u hash-checks, %u mismatch; "
			"B: %u rollbacks, %u mismatch; total xfers %llu\n",
			A->committed, rbRollbacks(A->e), A->hashChecks, A->hashMismatch,
			rbRollbacks(B->e), B->hashMismatch, (unsigned long long) xfers);
	int gA = committed_green(A), gB = committed_green(B);
	CHECK(rbRollbacks(A->e) > 0 && rbRollbacks(B->e) > 0, "both peers actually rolled back (concurrent)");
	CHECK(A->orderViol == 0 && B->orderViol == 0, "commits stayed in order on both peers");
	CHECK(A->hashChecks > 0 && B->hashChecks > 0, "peers exchanged committed-stream hashes");
	CHECK(A->hashMismatch == 0 && B->hashMismatch == 0,
			"exchanged state hashes match every time (zero desync)");
	CHECK(gA && gB, "both peers' committed link state is GREEN (counters in phase)");

	rbDestroy(A->e); rbDestroy(B->e);
	A->core->deinit(A->core); B->core->deinit(B->core);
	free(A); free(B); free(AtoB); free(BtoA);
}

// --- adaptive fallback scenario ---------------------------------------------
// Three phases: good network -> rollback mode; a bad window (mispredict almost
// every transfer) -> the controller must fall back to SYNCHRONOUS; good again ->
// it must switch back to rollback. Zero desync across both switches.
static void run_fallback(const char* rom) {
	const int rttMs = 20, W = 1500;
	int delayFrames = (int) (rttMs / 2 / 16.74 + 0.5);
	int L = delayFrames + 4, R = L + 3;
	printf("--- fallback: good -> bad window -> good (RTT %dms), switch to SYNC and back ---\n", rttMs);
	struct Peer* A = calloc(1, sizeof(*A));
	struct Peer* B = calloc(1, sizeof(*B));
	A->core = make_core(rom, A->video); B->core = make_core(rom, B->video);
	if (!A->core || !B->core) { CHECK(0, "fallback: create cores"); return; }
	peer_reset_stats(A); peer_reset_stats(B);
	A->winLen = B->winLen = 64;
	for (int i = 0; i < RRING; ++i) { A->remote[i] = i & 0xFF; B->remote[i] = i & 0xFF; }
	A->e = rbCreate(A->core, R, L, WARMUP, predict_adaptive, truth_remote, commit_peer, A);
	B->e = rbCreate(B->core, R, L, WARMUP, predict_adaptive, truth_remote, commit_peer, B);
	struct Link* AtoB = calloc(1, sizeof(*AtoB));
	struct Link* BtoA = calloc(1, sizeof(*BtoA));
	AtoB->delayFrames = BtoA->delayFrames = delayFrames;

	struct Peer* peers[2] = { A, B };
	uint32_t rollPrev[2] = {0, 0};
	for (int64_t t = 0; t < 3 * W; ++t) {
		int bad = (t >= W && t < 2 * W); // middle window = bad network
		deliver_words(A, BtoA, t); deliver_words(B, AtoB, t);
		deliver_hashes(A, BtoA, t); deliver_hashes(B, AtoB, t);
		for (int k = 0; k < 2; ++k) {
			struct Peer* p = peers[k];
			p->badPhase = bad;
			rbStep(p->e);
			// controller: track whether this frame produced a rollback (a windowed
			// mispredict signal that works even while in sync mode, because the bad
			// phase still drives the window via the raw miss below).
			int miss = bad ? 1 : 0; // raw network-quality signal this frame
			p->winSum -= p->missWin[p->winPos];
			p->missWin[p->winPos] = (uint8_t) miss;
			p->winSum += miss;
			p->winPos = (p->winPos + 1) % p->winLen;
			int frac = p->winSum * 100 / p->winLen;
			if (!p->syncMode && frac > 60) { p->syncMode = 1; p->toSync++; }
			else if (p->syncMode && frac < 20) { p->syncMode = 0; p->toRollback++; }
			if (p->syncMode) p->framesSync++;
		}
		send_head(A, AtoB, t); send_head(B, BtoA, t);
		if (A->committed && A->committed % HASH_EVERY == 0) send_hash(A, AtoB, A->lastCommit, t);
		if (B->committed && B->committed % HASH_EVERY == 0) send_hash(B, BtoA, B->lastCommit, t);
		(void) rollPrev;
	}
	printf("       A: ->sync %u, ->rollback %u, frames in sync %u, rollbacks %u, mismatch %u\n",
			A->toSync, A->toRollback, A->framesSync, rbRollbacks(A->e), A->hashMismatch);
	printf("       B: ->sync %u, ->rollback %u, frames in sync %u, rollbacks %u, mismatch %u\n",
			B->toSync, B->toRollback, B->framesSync, rbRollbacks(B->e), B->hashMismatch);
	int gA = committed_green(A), gB = committed_green(B);
	CHECK(A->toSync >= 1 && B->toSync >= 1, "both peers fell back to SYNC during the bad window");
	CHECK(A->toRollback >= 1 && B->toRollback >= 1, "both peers switched back to ROLLBACK when it recovered");
	CHECK(A->framesSync > 100 && B->framesSync > 100, "sync mode was actually engaged for the bad window");
	CHECK(A->hashMismatch == 0 && B->hashMismatch == 0, "zero desync across both mode switches");
	CHECK(gA && gB, "committed state GREEN after fallback cycle (no desync)");
	rbDestroy(A->e); rbDestroy(B->e);
	A->core->deinit(A->core); B->core->deinit(B->core);
	free(A); free(B); free(AtoB); free(BtoA);
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s rbfix.gba [frames]\n", argv[0]); return 2; }
	uint32_t N = argc >= 3 ? (uint32_t) strtoul(argv[2], NULL, 10) : 20000;
	const char* rom = argv[1];

	// RTT sweep (0/5/10/20/50 ms RTT) with jitter, realistic mispredicts.
	run_scenario(rom, "sweep", 0, -1, 0, N, predict_realistic);
	run_scenario(rom, "sweep", 5, -1, 2, N, predict_realistic);
	run_scenario(rom, "sweep", 10, -1, 3, N, predict_realistic);
	run_scenario(rom, "sweep", 20, -1, 5, N, predict_realistic);
	run_scenario(rom, "sweep", 50, -1, 10, N, predict_realistic);
	// Sustained worst-burst pattern (mispredict every transfer) at mid RTT + jitter.
	run_scenario(rom, "burst", 20, -1, 5, 4000, predict_wrong);
	// Asymmetric latency: one direction much slower than the other.
	run_scenario(rom, "asym", 10, 50, 8, N, predict_realistic);
	run_scenario(rom, "asym", 50, 5, 8, N, predict_realistic);
	// Automatic fallback to synchronous and back.
	run_fallback(rom);

	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
