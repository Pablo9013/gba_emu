// gba_together.c — see gba_together.h. v2.2 I2 Link-together engine.
// Two consoles on the mGBA lockstep cable, driven single-threaded cooperatively (§16.1),
// with GGPO input rollback (§16.5) and the lockstep event-leak workaround (§16.6). Input
// history is windowed (IN_WIN) so a session runs unbounded; only the last few frames are
// ever needed (head is at most `inputDelay` ahead of the confirmed frontier).

#include "gba_together.h"

#include <mgba/core/core.h>
#include <mgba/core/interface.h>
#include <mgba/core/serialize.h>
#include <mgba/gba/core.h>
#include <mgba/core/lockstep.h>
#include <mgba/internal/gba/sio/lockstep.h>
#include <mgba-util/vfs.h>

#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define SCREEN_W 240
#define SCREEN_H 160
#define RB_FLAGS (SAVESTATE_SAVEDATA | SAVESTATE_RTC)
#define RING 32
#define IN_WIN 256   // input-history window; must exceed max(head - confirmed) + resim depth

// Without a custom RTC source, mGBA's GPIO/RTC chip emulation (gpio.c _rtcUpdateClock) falls
// back to time(0) — the HOST's real wall clock. RTC-using games (FireRed/LeafGreen: day/night
// tint, berry growth, Day Care steps) query this right around when the player first gains
// control after the intro — exactly where a live two-device run desynced (found 2026-12-18):
// two different physical devices can never read bit-identical wall clocks, so anything that
// reads real time is nondeterministic between peers regardless of how correct the rollback
// engine is. Fix: freeze the RTC to one fixed, compile-time-constant moment for every console
// in every Together session — both peers already agree on it without any exchange, since it's
// a constant in the code both sides run.
// A second, STILL-UNCONFIRMED desync was found live (2026-12-18) even after the fixed-epoch
// fix above (desynced on confirmed frame 0, immediately after the identical warmup — so
// whatever causes it acts before any real gameplay). One real, defensible gap in that fix:
// gpio.c's _rtcUpdateClock (mGBA core, can't be edited) always calls localtime_r(&t, &date) —
// it converts whatever time_t our source returns into CIVIL time using the HOST DEVICE'S OWN
// TIMEZONE. Two devices in different timezones would get different hour/day RTC byte values
// from the exact same fixed instant. Desktop tests run both peers on the same machine/timezone
// so could never catch this specifically.
// CAVEAT: a deliberate two-process test with different TZ env vars (UTC vs Asia/Tokyo, real
// FireRed+LeafGreen, over the real networked bridge) did NOT reproduce a desync even WITHOUT
// this compensation — so this fix is a real, defensible improvement (zero downside, makes the
// RTC genuinely timezone-independent) but is NOT confirmed to be the cause of the live
// failure. The live root cause remains open; see docs §17 / memory for the ruled-out list.
//
// Fix: pre-subtract the LOCAL device's UTC offset from the fixed epoch, so that once
// localtime_r adds the offset back, the resulting civil fields land on the SAME canonical
// moment on every device regardless of its timezone.
#define TOGETHER_FIXED_EPOCH ((time_t) 1704067200) // 2024-01-01T00:00:00Z
static time_t together_rtc_unix_time(struct mRTCSource* src) {
	(void) src;
	time_t now = time(NULL);
	struct tm local;
	localtime_r(&now, &local);
	return TOGETHER_FIXED_EPOCH - (time_t) local.tm_gmtoff;
}

// --- the local lockstep pair (cooperative) ----------------------------------
typedef struct {
	int id; struct mCore* core; mColor video[SCREEN_W * SCREEN_H];
	struct GBASIOLockstepDriver drv; struct mLockstepUser user; bool asleep;
} Core;

struct GbaTogether {
	struct GBASIOLockstepCoordinator coord;
	Core c[2];
	struct GBASIOLockstepPlayer* pl[2];
	int localPlayer, D;
	struct mRTCSource rtc; // fixed clock shared by both consoles (see TOGETHER_FIXED_EPOCH)

	// pair snapshot ring + lockstep raw-state workaround buffers
	struct Slot { uint8_t* s0; size_t cap0, len0; uint8_t* s1; size_t cap1, len1;
		uint8_t coord[sizeof(struct GBASIOLockstepCoordinator)];
		uint8_t plraw[2][sizeof(struct GBASIOLockstepPlayer)]; } ring[RING];
	uint8_t* w0; size_t wcap0, wlen0; uint8_t* w1; size_t wcap1, wlen1;
	uint8_t wcoord[sizeof(struct GBASIOLockstepCoordinator)];
	uint8_t wpl[2][sizeof(struct GBASIOLockstepPlayer)];

	// windowed input history (indexed frame % IN_WIN, validated by stored frame #)
	uint16_t localHist[IN_WIN]; uint32_t localFrame[IN_WIN];
	uint16_t remoteKeys[IN_WIN]; uint32_t remoteFrame[IN_WIN]; bool remoteGot[IN_WIN];
	uint16_t usedRemote[IN_WIN]; uint32_t usedFrame[IN_WIN];

	int64_t head;          // next frame to simulate
	int confirmedRemote;   // highest contiguous remote frame received + 1
	int lastConfirmed;     // last frame whose remote input we've reconciled
	uint16_t lastConfRemoteKeys;
	uint32_t rollbacks; uint64_t resimFrames;
};

static void coopSleep(struct mLockstepUser* u) { ((Core*) ((char*) u - offsetof(Core, user)))->asleep = true; }
static void coopWake(struct mLockstepUser* u) { ((Core*) ((char*) u - offsetof(Core, user)))->asleep = false; }
static int coopReqId(struct mLockstepUser* u) { return ((Core*) ((char*) u - offsetof(Core, user)))->id; }
static void coopIdChg(struct mLockstepUser* u, int id) { (void) u; (void) id; }

static void run_one(GbaTogether* t, uint32_t kA, uint32_t kB) {
	uint32_t b0 = t->c[0].core->frameCounter(t->c[0].core);
	uint32_t b1 = t->c[1].core->frameCounter(t->c[1].core);
	t->c[0].core->setKeys(t->c[0].core, kA & 0x3FF);
	t->c[1].core->setKeys(t->c[1].core, kB & 0x3FF);
	long guard = 0;
	for (;;) {
		bool lo0 = t->c[0].core->frameCounter(t->c[0].core) - b0 < 1;
		bool lo1 = t->c[1].core->frameCounter(t->c[1].core) - b1 < 1;
		if (!lo0 && !lo1) break;
		bool ran = false;
		for (int i = 0; i < 2; ++i) if (!t->c[i].asleep) { t->c[i].core->runLoop(t->c[i].core); ran = true; }
		if (!ran) t->c[0].core->runLoop(t->c[0].core);
		if (++guard > 50000000L) break;
	}
}

static void save_core(struct mCore* core, uint8_t** buf, size_t* cap, size_t* len) {
	struct VFile* vf = VFileMemChunk(NULL, 0);
	mCoreSaveStateNamed(core, vf, RB_FLAGS);
	ssize_t sz = vf->size(vf);
	if ((size_t) sz > *cap) { *buf = realloc(*buf, (size_t) sz); *cap = (size_t) sz; }
	vf->seek(vf, 0, SEEK_SET); vf->read(vf, *buf, (size_t) sz); vf->close(vf);
	*len = (size_t) sz;
}
static void load_core(struct mCore* core, const uint8_t* buf, size_t len) {
	struct VFile* vf = VFileFromConstMemory(buf, len);
	// MUST match save_core's flags (RB_FLAGS): a snapshot saves the savedata (flash/SRAM), so
	// the restore has to reload it too, or a rollback/committed-hash slot-load restores RAM+CPU
	// while leaving the flash at its current (post-snapshot) state. Harmless with an empty save
	// (no flash activity) — which is why it passed every null-save test — but with a REAL save
	// and live flash writes the two peers' flash diverges and they desync within a few frames
	// (found 2026-12-25: null-save P2P bit-identical for 2590 frames, but with the real FireRed/
	// LeafGreen saves attached it desynced at frame 5). Load must be symmetric with save.
	mCoreLoadStateNamed(core, vf, RB_FLAGS); vf->close(vf);
}
static uint64_t hash_ram(struct mCore* core) {
	uint64_t h = 1469598103934665603ULL;
	for (uint32_t a = 0x02000000u; a < 0x02040000u; a += 4) {
		uint32_t v = core->busRead32(core, a);
		for (int k = 0; k < 4; ++k) { h ^= (v >> (8 * k)) & 0xFF; h *= 1099511628211ULL; }
	}
	for (uint32_t a = 0x03000000u; a < 0x03008000u; a += 4) {
		uint32_t v = core->busRead32(core, a);
		for (int k = 0; k < 4; ++k) { h ^= (v >> (8 * k)) & 0xFF; h *= 1099511628211ULL; }
	}
	return h;
}

// Raw lockstep snapshot/restore (workaround for mGBA's event-leak, §16.6). A byte-exact copy of
// the live shared coordinator + both player structs, overwriting mGBA's own extdata restore after
// each core load. REQUIRED, not optional: mGBA's lockstep (de)serialize is lossy for this foreign
// cooperative setup and drains a player's event free-list over repeated rollback save/loads,
// segfaulting in _enqueueEvent (lockstep.c:887 — confirmed via ASan 2026-12-25 the instant this is
// removed). The raw copy is strictly MORE faithful than the extdata rebuild (exact bytes incl. the
// intra-player event list and an in-flight transfer), so it is the correct restore, not a
// corruption. Keep it.
static void lock_cap(GbaTogether* t, uint8_t* coordDst, uint8_t plDst[2][sizeof(struct GBASIOLockstepPlayer)]) {
	memcpy(coordDst, &t->coord, sizeof(t->coord));
	memcpy(plDst[0], t->pl[0], sizeof(struct GBASIOLockstepPlayer));
	memcpy(plDst[1], t->pl[1], sizeof(struct GBASIOLockstepPlayer));
}
static void lock_res(GbaTogether* t, const uint8_t* coordSrc, const uint8_t plSrc[2][sizeof(struct GBASIOLockstepPlayer)]) {
	memcpy(&t->coord, coordSrc, sizeof(t->coord));
	memcpy(t->pl[0], plSrc[0], sizeof(struct GBASIOLockstepPlayer));
	memcpy(t->pl[1], plSrc[1], sizeof(struct GBASIOLockstepPlayer));
}
static void slot_save(GbaTogether* t, int idx) {
	struct Slot* r = &t->ring[idx];
	save_core(t->c[0].core, &r->s0, &r->cap0, &r->len0);
	save_core(t->c[1].core, &r->s1, &r->cap1, &r->len1);
	lock_cap(t, r->coord, r->plraw);
}
static void slot_load(GbaTogether* t, int idx) {
	struct Slot* r = &t->ring[idx];
	load_core(t->c[0].core, r->s0, r->len0);
	load_core(t->c[1].core, r->s1, r->len1);
	lock_res(t, r->coord, r->plraw);
}
static void baseline_load(GbaTogether* t) {
	load_core(t->c[0].core, t->w0, t->wlen0);
	load_core(t->c[1].core, t->w1, t->wlen1);
	lock_res(t, t->wcoord, t->wpl);
}

static bool rem_get(GbaTogether* t, int frame, uint16_t* keys) {
	int i = frame % IN_WIN;
	if (t->remoteGot[i] && t->remoteFrame[i] == (uint32_t) frame) { *keys = t->remoteKeys[i]; return true; }
	return false;
}

GbaTogether* gba_together_create(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int localPlayer, int inputDelay) {
	if (localPlayer < 0 || localPlayer > 1) return NULL;
	GbaTogether* t = calloc(1, sizeof(*t));
	if (!t) return NULL;
	t->localPlayer = localPlayer;
	t->D = inputDelay < 1 ? 1 : inputDelay;
	t->head = 0; t->confirmedRemote = 0; t->lastConfirmed = -1;
	t->rtc.sample = NULL; t->rtc.unixTime = together_rtc_unix_time;
	t->rtc.serialize = NULL; t->rtc.deserialize = NULL;
	GBASIOLockstepCoordinatorInit(&t->coord);
	const char* roms[2] = { romA, romB };
	const char* saves[2] = { saveA, saveB };
	for (int i = 0; i < 2; ++i) {
		Core* c = &t->c[i]; c->id = i;
		c->core = GBACoreCreate();
		if (!c->core || !c->core->init(c->core)) { gba_together_destroy(t); return NULL; }
		mCoreInitConfig(c->core, NULL);
		struct VFile* rvf = VFileOpen(roms[i], O_RDONLY);
		if (!rvf || !c->core->loadROM(c->core, rvf)) { gba_together_destroy(t); return NULL; }
		mCoreSetRTC(c->core, &t->rtc); // frozen clock (see TOGETHER_FIXED_EPOCH) — must be set
		                               // before reset() so the first in-game RTC latch uses it
		if (saves[i]) {
			struct VFile* svf = VFileOpen(saves[i], O_RDWR);
			if (svf) c->core->loadSave(c->core, svf);
		}
		c->core->setVideoBuffer(c->core, c->video, SCREEN_W);
		c->core->reset(c->core);
		c->user.sleep = coopSleep; c->user.wake = coopWake;
		c->user.requestedId = coopReqId; c->user.playerIdChanged = coopIdChg;
		GBASIOLockstepDriverCreate(&c->drv, &c->user);
		GBASIOLockstepCoordinatorAttach(&t->coord, &c->drv);
		c->core->setPeripheral(c->core, mPERIPH_GBA_LINK_PORT, &c->drv.d);
	}
	for (int i = 0; i < 2; ++i) t->pl[i] = TableLookup(&t->coord.players, t->c[i].drv.lockstepId);
	if (!t->pl[0] || !t->pl[1]) { gba_together_destroy(t); return NULL; }
	// Warm to a shared baseline (identical on both peers: same ROMs, zero input).
	for (int f = 0; f < 180; ++f) run_one(t, 0, 0);
	save_core(t->c[0].core, &t->w0, &t->wcap0, &t->wlen0);
	save_core(t->c[1].core, &t->w1, &t->wcap1, &t->wlen1);
	lock_cap(t, t->wcoord, t->wpl);
	return t;
}

void gba_together_destroy(GbaTogether* t) {
	if (!t) return;
	for (int i = 0; i < 2; ++i) {
		if (t->c[i].core) {
			t->c[i].core->setPeripheral(t->c[i].core, mPERIPH_GBA_LINK_PORT, NULL);
			t->c[i].core->deinit(t->c[i].core);
		}
	}
	for (int i = 0; i < RING; ++i) { free(t->ring[i].s0); free(t->ring[i].s1); }
	free(t->w0); free(t->w1);
	free(t);
}

void gba_together_add_remote_input(GbaTogether* t, uint32_t frame, uint16_t keys) {
	int i = frame % IN_WIN;
	// ignore anything already confirmed or a stale duplicate
	if ((int) frame < t->confirmedRemote) return;
	t->remoteKeys[i] = keys; t->remoteFrame[i] = frame; t->remoteGot[i] = true;
	uint16_t k;
	while (rem_get(t, t->confirmedRemote, &k)) { t->lastConfRemoteKeys = k; t->confirmedRemote++; }
}

int gba_together_step(GbaTogether* t, uint16_t localKeys) {
	int H = (int) t->head;
	if (H > t->confirmedRemote + t->D) return -1; // stalled: wait for remote input
	int li = H % IN_WIN;
	t->localHist[li] = localKeys; t->localFrame[li] = H;
	uint16_t rem;
	if (!rem_get(t, H, &rem)) rem = t->confirmedRemote > 0 ? t->lastConfRemoteKeys : 0;
	uint16_t kA = t->localPlayer == 0 ? localKeys : rem;
	uint16_t kB = t->localPlayer == 0 ? rem : localKeys;
	run_one(t, kA, kB);
	slot_save(t, H % RING);
	t->usedRemote[li] = rem; t->usedFrame[li] = H;
	t->head = H + 1;

	// Confirm newly-arrived remote frames; silently re-sim on a mispredict.
	uint16_t rk;
	while (t->lastConfirmed + 1 < (int) t->head && rem_get(t, t->lastConfirmed + 1, &rk)) {
		int f = t->lastConfirmed + 1;
		int fi = f % IN_WIN;
		uint16_t usedF = (t->usedFrame[fi] == (uint32_t) f) ? t->usedRemote[fi] : rk;
		if (usedF != rk) {
			t->rollbacks++;
			if (f == 0) baseline_load(t);
			else slot_load(t, (f - 1) % RING);
			int oldHead = (int) t->head;
			for (int h = f; h < oldHead; ++h) {
				int hi = h % IN_WIN;
				uint16_t rh;
				if (!rem_get(t, h, &rh)) rh = rk; // f..confirmed known; predict the rest
				uint16_t lk = (t->localFrame[hi] == (uint32_t) h) ? t->localHist[hi] : 0;
				uint16_t a = t->localPlayer == 0 ? lk : rh;
				uint16_t b = t->localPlayer == 0 ? rh : lk;
				run_one(t, a, b);
				slot_save(t, h % RING);
				t->usedRemote[hi] = rh; t->usedFrame[hi] = h;
				t->resimFrames++;
			}
		}
		t->lastConfirmed = f;
	}
	return H;
}

uint32_t gba_together_head_frame(const GbaTogether* t) { return (uint32_t) t->head; }
uint32_t gba_together_confirmed_frame(const GbaTogether* t) { return (uint32_t) (t->lastConfirmed + 1); }

const uint32_t* gba_together_local_video(const GbaTogether* t) {
	return (const uint32_t*) t->c[t->localPlayer].video;
}

size_t gba_together_console_save(GbaTogether* t, int which, uint8_t* buf, size_t cap) {
	if (which < 0 || which > 1) return 0;
	void* sram = NULL;
	size_t n = t->c[which].core->savedataClone(t->c[which].core, &sram);
	if (sram && buf && n) { memcpy(buf, sram, n < cap ? n : cap); }
	free(sram);
	return n;
}

uint64_t gba_together_committed_hash(GbaTogether* t) {
	if (t->lastConfirmed < 0) return 0;
	// restore the confirmed frame, hash both consoles, restore the head.
	slot_load(t, t->lastConfirmed % RING);
	uint64_t h = hash_ram(t->c[0].core) ^ (hash_ram(t->c[1].core) * 1099511628211ULL);
	if (t->head > 0) slot_load(t, (int) (t->head - 1) % RING);
	return h;
}
uint32_t gba_together_rollbacks(const GbaTogether* t) { return t->rollbacks; }
uint64_t gba_together_resim_frames(const GbaTogether* t) { return t->resimFrames; }

// Diagnostic (2026-12-25): per-core, per-region committed fingerprint + the acc word, so a test
// can see WHICH console/region diverges after a rollback. out[0..3] = {c0 EWRAM, c0 IWRAM,
// c1 EWRAM, c1 IWRAM} FNV hashes; out[4]/out[5] = c0/c1 EWRAM[0] (keylinkdata's acc).
static uint64_t hash_region(struct mCore* core, uint32_t lo, uint32_t hi) {
	uint64_t h = 1469598103934665603ULL;
	for (uint32_t a = lo; a < hi; a += 4) {
		uint32_t v = core->busRead32(core, a);
		for (int k = 0; k < 4; ++k) { h ^= (v >> (8 * k)) & 0xFF; h *= 1099511628211ULL; }
	}
	return h;
}
void gba_together_committed_probe(GbaTogether* t, uint64_t out[6]) {
	for (int i = 0; i < 6; ++i) out[i] = 0;
	if (t->lastConfirmed < 0) return;
	slot_load(t, t->lastConfirmed % RING);
	out[0] = hash_region(t->c[0].core, 0x02000000u, 0x02040000u);
	out[1] = hash_region(t->c[0].core, 0x03000000u, 0x03008000u);
	out[2] = hash_region(t->c[1].core, 0x02000000u, 0x02040000u);
	out[3] = hash_region(t->c[1].core, 0x03000000u, 0x03008000u);
	out[4] = t->c[0].core->busRead32(t->c[0].core, 0x02000000u);
	out[5] = t->c[1].core->busRead32(t->c[1].core, 0x02000000u);
	if (t->head > 0) slot_load(t, (int) (t->head - 1) % RING);
}
