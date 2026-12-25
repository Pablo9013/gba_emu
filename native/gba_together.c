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

	// FIXED INPUT DELAY (no rollback, no snapshot/restore — see §16.9 / the note on step()).
	// Both inputs for a frame are known before it is simulated, so the pair just runs forward,
	// deterministically, with NO savestate restore in the loop. localKeysAt[f] = OUR input
	// designated for frame f (sampled D frames earlier and also sent to the peer); remote* is
	// the partner's input per frame as it arrives. Indexed frame % IN_WIN, validated by frame #.
	uint16_t localKeysAt[IN_WIN]; uint32_t localFrameAt[IN_WIN];
	uint16_t remoteKeys[IN_WIN]; uint32_t remoteFrame[IN_WIN]; bool remoteGot[IN_WIN];

	int64_t head;                                   // next frame to simulate
	uint32_t pendSendFrame; uint16_t pendSendKeys;  // our input the caller must send this step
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
	t->head = 0;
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
	// Audio comes from the LOCAL console only (the one we display). Size its audio buffer so the
	// bridge can resample+play it. The remote console's audio is left undrained — mGBA's audio
	// buffer is a plain circle buffer (drops when full, never blocks the APU) and its contents
	// never feed back into CPU/RAM, so this stays bit-identical with the peer where that same
	// console is the local, drained one.
	t->c[localPlayer].core->setAudioBufferSize(t->c[localPlayer].core, 2048);
	// Warm both consoles to a shared baseline (identical on both peers: same ROMs, zero input).
	for (int f = 0; f < 180; ++f) run_one(t, 0, 0);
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
	free(t);
}

void gba_together_add_remote_input(GbaTogether* t, uint32_t frame, uint16_t keys) {
	int i = frame % IN_WIN;
	t->remoteKeys[i] = keys; t->remoteFrame[i] = frame; t->remoteGot[i] = true;
}

// FIXED INPUT DELAY (§16.9). No rollback, no snapshot/restore — because re-simulating a link
// transfer from a savestate restore is NOT deterministic for the clock owner in this cooperative
// mGBA lockstep setup (reproduced 2026-12-25 with the keylinkdata ROM: rollback desyncs a real
// trade; see docs/memory). Instead, every frame is simulated exactly once, only when BOTH inputs
// for it are already known. `localKeys` is the LIVE local input; we assign it to frame H+D (and
// the caller sends THAT to the peer), and we run frame H using OUR input that was assigned D
// frames ago plus the partner's input for H. The first D frames use neutral (0) input on both
// consoles with no network dependency, which bootstraps the exchange without a deadlock. Both
// peers run identical inputs on two local deterministic cores → bit-identical by construction,
// with zero savestate restores in the loop. Returns H (the frame simulated) or -1 if the
// partner's input for H has not arrived yet (stall and retry — a stall never desyncs).
int gba_together_step(GbaTogether* t, uint16_t localKeys) {
	int H = (int) t->head;
	int D = t->D;

	// our input for frame H, assigned D frames ago (0 for the first D frames).
	uint16_t lk = 0;
	if (H >= D) { int li = H % IN_WIN; if (t->localFrameAt[li] == (uint32_t) H) lk = t->localKeysAt[li]; }

	// the partner's input for frame H (0, with no network dependency, for the first D frames).
	uint16_t rem = 0;
	if (H >= D && !rem_get(t, H, &rem)) return -1; // stall: wait for the partner's input

	// sample-ahead: this live input drives frame H+D on BOTH peers; the caller sends it tagged
	// with that frame (gba_together_pending_send) so the partner has it in time.
	int sf = H + D, si = sf % IN_WIN;
	t->localKeysAt[si] = localKeys; t->localFrameAt[si] = (uint32_t) sf;
	t->pendSendFrame = (uint32_t) sf; t->pendSendKeys = localKeys;

	uint16_t kA = t->localPlayer == 0 ? lk : rem;
	uint16_t kB = t->localPlayer == 0 ? rem : lk;
	run_one(t, kA, kB);
	t->head = H + 1;
	return H;
}

// What the caller must send to the peer this step: our input tagged with the future frame it
// drives (set by the last successful step). Lets the transport stay frame-tagged without knowing D.
void gba_together_pending_send(const GbaTogether* t, uint32_t* frame, uint16_t* keys) {
	if (frame) *frame = t->pendSendFrame;
	if (keys) *keys = t->pendSendKeys;
}

uint32_t gba_together_head_frame(const GbaTogether* t) { return (uint32_t) t->head; }
// Every simulated frame is final (no speculation), so "confirmed" == frames simulated == head.
uint32_t gba_together_confirmed_frame(const GbaTogether* t) { return (uint32_t) t->head; }

const uint32_t* gba_together_local_video(const GbaTogether* t) {
	return (const uint32_t*) t->c[t->localPlayer].video;
}

// The LOCAL console's live audio buffer + its current sample rate (may change at boot — e.g.
// FireRed switches to 65536Hz), for the bridge to resample and play.
struct mAudioBuffer* gba_together_local_audio_buffer(GbaTogether* t) {
	return t->c[t->localPlayer].core->getAudioBuffer(t->c[t->localPlayer].core);
}
unsigned gba_together_local_audio_rate(GbaTogether* t) {
	return t->c[t->localPlayer].core->audioSampleRate(t->c[t->localPlayer].core);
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
	if (t->head == 0) return 0;
	// Fixed-delay: the current state IS the newest final frame (head-1) — no restore needed. Both
	// peers hash the same frame number (the caller keys the cross-peer compare by frame).
	return hash_ram(t->c[0].core) ^ (hash_ram(t->c[1].core) * 1099511628211ULL);
}
// Rollback/resim are gone under fixed input delay; kept for ABI/overlay compatibility.
uint32_t gba_together_rollbacks(const GbaTogether* t) { (void) t; return 0; }
uint64_t gba_together_resim_frames(const GbaTogether* t) { (void) t; return 0; }

// Diagnostic (2026-12-25): per-core, per-region fingerprint of the current (final) state + the acc
// word, so a test can see WHICH console/region diverges. out[0..3] = {c0 EWRAM, c0 IWRAM,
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
	if (t->head == 0) return;
	out[0] = hash_region(t->c[0].core, 0x02000000u, 0x02040000u);
	out[1] = hash_region(t->c[0].core, 0x03000000u, 0x03008000u);
	out[2] = hash_region(t->c[1].core, 0x02000000u, 0x02040000u);
	out[3] = hash_region(t->c[1].core, 0x03000000u, 0x03008000u);
	out[4] = t->c[0].core->busRead32(t->c[0].core, 0x02000000u);
	out[5] = t->c[1].core->busRead32(t->c[1].core, 0x02000000u);
}
