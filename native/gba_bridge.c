// gba_bridge.c — threaded implementation of gba_bridge.h over mGBA's mCore.
//
// A single emulation thread owns the mCore and is the only thread that ever
// touches it while running. Dart interacts through:
//   - atomics            (keys, speed, unthrottled, frame count)
//   - a command queue     (save/load state, reset) + an event queue for results
//   - a triple-buffered framebuffer (newest complete frame, no tearing)
//   - an audio backend    (Oboe on Android, a virtual null backend elsewhere)
//
// Timing: at exactly 1.0x speed with working audio, the thread paces itself on
// audio consumption (audio_backend_wait_space). Otherwise (fast-forward,
// unthrottled, or no audio) it uses a monotonic clock and mutes audio.

#include "gba_bridge.h"
#include "audio_backend.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h> // offsetof
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef __ANDROID__
#include <android/log.h>
#include <sys/resource.h>
#endif

#include <mgba/core/core.h>
#include <mgba/core/cheats.h>
#include <mgba/core/interface.h> // mRTCSource, mRotationSource, mRumbleIntegrator, mPERIPH_*
#include <mgba/core/log.h>
#include <mgba/core/serialize.h>
#include <mgba/gba/core.h>
#include <mgba/gba/interface.h> // GBALuminanceSource, GBAOverrideFind, HW_* flags
#include <mgba/internal/gba/cheats.h> // GBA_CHEAT_AUTODETECT
#include <mgba/core/lockstep.h> // mLockstepUser
#include <mgba/core/timing.h> // mTimingSchedule (net link completion)
#include <mgba/internal/gba/gba.h> // struct GBA, memory.io (SIO registers)
#include <mgba/internal/gba/io.h> // GBA_REG, SIOMLT_SEND / SIODATA*
#include <mgba/internal/gba/sio.h> // GBASIO*FinishTransfer, GBASIOTransferCycles
#include <mgba/internal/gba/sio/lockstep.h> // GBASIOLockstep* (link cable)
#ifndef _WIN32
#include "gba_link_net.h" // v2.0 M2 network link (POSIX sockets only)
#endif
#include "rollback.h" // v2.1 M3a rollback engine (OFF by default)
#include <mgba-util/audio-buffer.h>
#include <mgba-util/audio-resampler.h>
#include <mgba-util/crc32.h>
#include <mgba-util/patch.h>
#include <mgba-util/vfs.h>

#define PIXEL_COUNT (GBA_SCREEN_WIDTH * GBA_SCREEN_HEIGHT)
#define AUDIO_BUFFER_FRAMES 2048
#define RESAMPLE_DEST_FRAMES 8192
#define AUDIO_CHUNK_FRAMES 512
#define AUDIO_WAIT_TIMEOUT_MS 200
#define CMD_CAPACITY 32
#define EVT_CAPACITY 64
#define FRAMES_PER_SECOND 59.7275

enum RunState { RS_STOPPED = 0, RS_RUNNING, RS_PAUSED, RS_STOPPING };

typedef struct {
	int cmd;
	char* path; // owned; freed after the command runs
	uint32_t id;
} Command;

struct GbaEmu {
	struct mCore* core;

	// Loading state (set while stopped, read by the emulation thread).
	char* romPath;
	char* savePath;
	char* biosPath;
	int romLoaded;
	char title[17];

	// Emulation thread + lifecycle signalling.
	pthread_t thread;
	bool haveThread;
	_Atomic int runState; // enum RunState
	pthread_mutex_t stateMtx;
	pthread_cond_t stateCv;

	// Inputs / speed (lock-free).
	_Atomic uint32_t keys;
	_Atomic int unthrottled;
	_Atomic float speed;
	_Atomic uint32_t frameCount;
	_Atomic int audioRate;
	_Atomic int frameMicros; // EMA of per-frame emulation compute time (µs)

	// Video. mGBA's renderer assumes a single persistent buffer (it redraws only
	// changed scanlines), so it always renders into renderBuf; publishFrame then
	// copies that into the triple buffer the reader sees.
	mColor renderBuf[PIXEL_COUNT];
	mColor video[3][PIXEL_COUNT];
	int bufFront, bufReady, bufBack;
	bool bufHasNew;
	uint32_t bufSeq;
	pthread_mutex_t videoMtx;

	// Command + event queues.
	Command cmdQ[CMD_CAPACITY];
	int cmdHead, cmdCount;
	GbaEvent evtQ[EVT_CAPACITY];
	int evtHead, evtCount;
	pthread_mutex_t queueMtx;

	// Audio (owned by the emulation thread).
	AudioBackend* audio;
	struct mAudioResampler resampler;
	struct mAudioBuffer resampleDest;

	// --- Cartridge hardware (M3) ------------------------------------------
	// Values are written from Dart/platform code (atomic) and read by the
	// emulation thread through the mGBA peripheral sources embedded below.
	// Dart does the sensor->fixed-point scaling, so the bridge just stores ints.
	_Atomic int64_t rtcOverride;  // 0 => use the real device clock (time(NULL))
	_Atomic int tiltX, tiltY;     // mGBA tilt fixed-point (accel_g * -0x2000000)
	_Atomic int gyroZ;            // mGBA gyro fixed-point
	_Atomic int luminance;        // solar: 0 (bright) .. 255 (dark), GBA convention
	_Atomic int rumbleAmplitude;  // 0..255, set by the rumble integrator
	_Atomic int hwDevices;        // detected HW_* bitmask (set at load)

	struct mRTCSource rtc;
	struct mRotationSource rotation;
	struct GBALuminanceSource luminanceSrc;
	struct mRumbleIntegrator rumble;

	// --- Link cable (v2.0 M1) ---------------------------------------------
	// Set up from Dart (gba_link_local_create); the attach/detach itself runs
	// on this emu's own thread (linkOp), since it touches core/SIO state.
	struct GBASIOLockstepCoordinator* linkCoord; // shared; owned by GbaLink (NULL = solo)
	struct GBASIOLockstepDriver linkDriver;
	struct mLockstepUser linkUser;
	int linkRequestedId;           // 0 for player A (clock owner), 1 for player B
	_Atomic int linkOp;            // 0 none, 1 attach requested, 2 detach requested
	_Atomic int linkAttached;      // 1 once attached on the emu thread
	_Atomic int linkPlayerId;      // assigned player id, -1 until known / solo
	_Atomic int audioMuted;        // 1 => inactive linked game: clock-timed, silent
	// Parking: the lockstep's sleep/wake park this thread between syncs instead
	// of busy-spinning. sleep() (self, under the coordinator mutex) sets the
	// flag; wake() (often the partner's thread) clears it and signals the cv.
	_Atomic int linkAsleep;        // 1 => should park
	_Atomic int linkParked;        // 1 => actually blocked in the park wait (overlay)
	pthread_mutex_t linkMtx;
	pthread_cond_t linkCv;
	// Transfer-rate instrumentation (M2 measurement): count completed SIO
	// transfers by mode so we can log transfers-per-frame for a real session.
	_Atomic uint32_t linkXfersMulti;
	_Atomic uint32_t linkXfersNormal;
	uint32_t linkLogFrame;         // emu-thread only: frame of the last rate log
	uint32_t linkLogXfers;         // emu-thread only: total xfers at the last log
	// --- fixed-delay link spike (spike/delay-link) ------------------------
	// Deterministic input-delay: this core receives the PARTNER's word from
	// linkDelayD transfers earlier (same rule on both sides), hiding latency
	// without any speculation. 0 = off (the shipped behaviour). Dart sets it;
	// the finish wrapper (emu thread) reads it. The ring + count are emu-thread
	// only (the finish* callbacks run on this core's own thread).
	_Atomic int linkDelayD;        // delay in transfers (0..LINK_DELAY_RING-1)
	uint16_t linkDelayRing[64];    // history of the partner's received words
	uint32_t linkDelayCount;       // partner words recorded so far this session

	// --- Network link (v2.0 M2) -------------------------------------------
	// Our SIO driver (netSio) talks to the peer through netLink (the socket
	// thread, gba_link_net.c). Attach/detach run on the emu thread via netOp,
	// like the M1 link. netRole: 0 = host/parent, 1 = guest/child.
	struct GbaNetLink* netLink;    // NULL = no network link
	struct GBASIODriver netSio;    // set as the SIO link peripheral while attached
	_Atomic int netOp;             // 0 none, 1 attach, 2 detach
	_Atomic int netAttached;       // 1 once netSio is the SIO peripheral
	int netRole;                   // emu-thread/setup: 0 host, 1 guest
	// v2.1 study: optional per-session trace of every link transfer, written by the
	// host (it holds both words after the ACK). The emu thread lazily opens/closes
	// the file by reading netTraceOn; the path is set before the flag is raised.
	_Atomic int netTraceOn;        // Dart sets; emu thread opens/closes accordingly
	char netTracePath[512];        // set before netTraceOn is raised
	FILE* netTraceFile;            // emu-thread only
	_Atomic uint32_t netTraceCount; // transfers written this session (Dart reads)
	uint32_t netSeq;               // emu-thread: next transfer seq (host)
	uint32_t netFrameBase;         // emu-thread: frameCount at link attach — frames are sent
	                               // RELATIVE to this so the §5a bound compares like-for-like
	                               // (two phones have unrelated absolute frame counts)
	_Atomic uint32_t netXfers;     // completed transfers this side serviced (any thread may read)
	_Atomic int netNeedsTeardown;  // set when a reset/load-state detached the link; Dart finishes the teardown
	// v2.1 rollback probe results (GBA_CMD_ROLLBACK_PROBE), read by Dart.
	_Atomic int probeSnapBytes;    // full-state snapshot size
	_Atomic int probeSnapUs;       // µs to take one snapshot (avg)
	_Atomic int probeFrameUs;      // µs to resimulate one frame (avg)
	uint32_t netRecvData;          // emu-thread: partner's word for the pending finish
	uint32_t netSendLatched;       // emu-thread: our word for the pending finish
	// Cycle-exact lockstep (§5), guest-side. netCycleOffset maps a host emulated
	// cycle to our own: guestCycle = hostCycle + offset, anchored on the first
	// transfer. We never run past (peerGrant + offset); grantEvent stops the core
	// exactly at that boundary so a transfer's sample cycle is never in our past.
	// Cycles are mTimingCurrentTime: a wrapping 32-bit counter, so all comparisons
	// use wrap-aware (int32_t)(a - b) deltas, never absolute magnitudes.
	int32_t netCycleOffset;        // emu-thread
	bool netOffsetSet;             // emu-thread
	uint32_t netPendingSeq;        // emu-thread: seq to ACK when the scheduled finish fires
	struct mTimingEvent netGrantEvent; // emu-thread: no-op stop at the grant boundary
	// v2.1 M3a: rollback netcode (OFF by default — the shipped v2.0 synchronous path
	// above is unchanged and is the fallback target). When netRollback is set, the
	// emu thread drives the core through the rollback engine instead of the blocking
	// synchronous driver. Engine is emu-thread-owned, created on attach, destroyed on
	// detach. See docs/link-protocol.md §13.7.
	_Atomic int netRollback;       // Dart/host sets; emu thread reads
	struct RollbackEngine* rbEngine; // emu-thread only; NULL unless rollback is live
	uint32_t rbSentHi;             // emu-thread: highest local gi already sent to peer +1
	uint64_t rbCommitHash;         // emu-thread: running committed partner-word hash
	uint32_t rbCommitFrame;        // emu-thread: last committed frame
	uint32_t rbLastHashFrame;      // emu-thread: last frame whose hash we shipped
	_Atomic uint32_t rbDesyncs;    // exchanged-hash mismatches detected (0 = healthy)
	uint32_t rbPeerHashSeqSeen;    // emu-thread: last peer-hash seq we compared
	uint64_t rbHashAt[512];        // emu-thread: our committed hash at frame k*256 (ring)
	// Adaptive fallback (M3c): a windowed mispredict monitor switches between full
	// rollback and a SYNCHRONOUS mode (predict = the delivered word, paced by
	// delivery — no speculation, no rollback, RTT-bound like the v2.0 driver). The
	// committed line is identical in both modes, so a switch never desyncs.
	_Atomic int rbSyncMode;        // 1 = synchronous fallback is active (shown in UI)
	_Atomic int rbForceMode;       // test/override: -1 auto, 0 force rollback, 1 force sync
	_Atomic int rbForceWrong;      // test hook: deliberately mispredict (induce a bad window)
	_Atomic int rbMispredictPct;   // A-gate test: adversarially mispredict ~this % of words
	uint32_t rbRollPrev;           // rollbacks at the last window tick
	uint8_t rbMissWin[64];         // sliding window of per-frame rollback flags
	int rbWinPos, rbWinSum;
	uint32_t rbToSync, rbToRollback, rbFramesSync; // fallback stats
};

// Recover the GbaEmu that embeds a peripheral source from the source pointer.
#define EMU_FROM(ptr, member) \
	((struct GbaEmu*) ((char*) (ptr) - offsetof(struct GbaEmu, member)))

// Re-attaches the cartridge peripheral sources (defined below); called after
// every core reset, including the in-game RESET command handled above it.
static void attachPeripherals(struct GbaEmu* emu);

#ifndef _WIN32
// Detaches a live network link before a reset/load-state (defined below).
static void netDetachForReset(struct GbaEmu* emu);
#endif

// --- logging ---------------------------------------------------------------

static void bridgeLog(struct mLogger* logger, int category, enum mLogLevel level,
		const char* format, va_list args) {
	(void) logger;
	if (!(level & (mLOG_FATAL | mLOG_ERROR))) {
		return;
	}
	char message[512];
	vsnprintf(message, sizeof(message), format, args);
#ifdef __ANDROID__
	__android_log_print(ANDROID_LOG_ERROR, "mGBA", "%s: %s", mLogCategoryName(category), message);
#else
	fprintf(stderr, "mGBA %s: %s\n", mLogCategoryName(category), message);
#endif
}

static struct mLogger bridgeLogger = { .log = bridgeLog, .filter = NULL };

// mGBA's default logger is a process-global. Set it exactly once so creating a
// second core (for a link session) doesn't write it while the first core's
// emulation thread is reading it through mLog (a benign-but-real data race).
static pthread_once_t loggerOnce = PTHREAD_ONCE_INIT;
static void installLogger(void) { mLogSetDefaultLogger(&bridgeLogger); }

// --- small helpers ---------------------------------------------------------

static char* dupStr(const char* s) {
	if (!s) {
		return NULL;
	}
	size_t n = strlen(s) + 1;
	char* p = malloc(n);
	if (p) {
		memcpy(p, s, n);
	}
	return p;
}

static int64_t nowNanos(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t) ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

static void sleepUntil(int64_t deadlineNanos) {
	struct timespec ts = { deadlineNanos / 1000000000LL, deadlineNanos % 1000000000LL };
	clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts, NULL);
}

// --- event queue (emulation thread -> Dart) --------------------------------

static void pushEvent(GbaEmu* emu, uint32_t id, int cmd, int ok, uint32_t value) {
	pthread_mutex_lock(&emu->queueMtx);
	if (emu->evtCount < EVT_CAPACITY) {
		int tail = (emu->evtHead + emu->evtCount) % EVT_CAPACITY;
		emu->evtQ[tail].id = id;
		emu->evtQ[tail].cmd = cmd;
		emu->evtQ[tail].ok = ok;
		emu->evtQ[tail].value = value;
		emu->evtCount++;
	}
	pthread_mutex_unlock(&emu->queueMtx);
}

// Pops one command (caller owns cmd.path). Returns false if the queue is empty.
static bool popCommand(GbaEmu* emu, Command* out) {
	pthread_mutex_lock(&emu->queueMtx);
	bool got = false;
	if (emu->cmdCount > 0) {
		*out = emu->cmdQ[emu->cmdHead];
		emu->cmdHead = (emu->cmdHead + 1) % CMD_CAPACITY;
		emu->cmdCount--;
		got = true;
	}
	pthread_mutex_unlock(&emu->queueMtx);
	return got;
}

// --- cheats & memory (run on the emulation thread only) --------------------

// Applies the cheat payload: clears the current sets, then adds one set per
// cheat. Sets are separated by a blank line, lines within a set by '\n'. The
// buffer is modified in place. An empty/NULL payload just clears.
static void applyCheats(GbaEmu* emu, char* payload) {
	struct mCheatDevice* device = emu->core->cheatDevice(emu->core);
	if (!device) {
		return;
	}
	// Disable + refresh each existing set first so any ROM patches are reverted
	// before we drop the sets, then clear.
	for (size_t i = 0; i < mCheatSetsSize(&device->cheats); ++i) {
		struct mCheatSet* old = *mCheatSetsGetPointer(&device->cheats, i);
		old->enabled = false;
		mCheatRefresh(device, old);
	}
	mCheatDeviceClear(device);
	if (!payload || !*payload) {
		return;
	}
	struct mCheatSet* set = NULL;
	for (char* line = payload; line;) {
		char* nl = strchr(line, '\n');
		if (nl) {
			*nl = '\0';
		}
		if (*line == '\0') {
			// Blank line: end the current set so the next line starts a new one.
			if (set) {
				mCheatAddSet(device, set);
				set = NULL;
			}
		} else {
			if (!set) {
				set = device->createSet(device, NULL);
				set->enabled = true;
			}
			set->addLine(set, line, GBA_CHEAT_AUTODETECT);
		}
		line = nl ? nl + 1 : NULL;
	}
	if (set) {
		mCheatAddSet(device, set);
	}
	// Re-apply every set now so a freshly enabled cheat takes effect at once.
	for (size_t i = 0; i < mCheatSetsSize(&device->cheats); ++i) {
		mCheatRefresh(device, *mCheatSetsGetPointer(&device->cheats, i));
	}
}

// Reads "ADDR WIDTH" (hex). Returns 1 and sets *value on success.
static int peekMemory(GbaEmu* emu, const char* arg, uint32_t* value) {
	uint32_t addr = 0, width = 0;
	if (!arg || sscanf(arg, "%x %u", &addr, &width) != 2) {
		return 0;
	}
	switch (width) {
	case 1: *value = emu->core->rawRead8(emu->core, addr, -1); return 1;
	case 2: *value = emu->core->rawRead16(emu->core, addr, -1); return 1;
	case 4: *value = emu->core->rawRead32(emu->core, addr, -1); return 1;
	default: return 0;
	}
}

// Reads "ADDR WIDTH VALUE" (hex). Returns 1 on success.
static int pokeMemory(GbaEmu* emu, const char* arg) {
	uint32_t addr = 0, width = 0, value = 0;
	if (!arg || sscanf(arg, "%x %u %x", &addr, &width, &value) != 3) {
		return 0;
	}
	switch (width) {
	case 1: emu->core->rawWrite8(emu->core, addr, -1, (uint8_t) value); return 1;
	case 2: emu->core->rawWrite16(emu->core, addr, -1, (uint16_t) value); return 1;
	case 4: emu->core->rawWrite32(emu->core, addr, -1, value); return 1;
	default: return 0;
	}
}

static void runCommand(GbaEmu* emu, const Command* c) {
	int ok = 0;
	uint32_t value = 0;
	switch (c->cmd) {
	case GBA_CMD_SAVE_STATE: {
		struct VFile* vf = c->path ? VFileOpen(c->path, O_CREAT | O_TRUNC | O_RDWR) : NULL;
		if (vf) {
			ok = mCoreSaveStateNamed(emu->core, vf,
					SAVESTATE_SAVEDATA | SAVESTATE_RTC | SAVESTATE_METADATA) ? 1 : 0;
			vf->close(vf);
		}
		break;
	}
	case GBA_CMD_LOAD_STATE: {
		struct VFile* vf = c->path ? VFileOpen(c->path, O_RDONLY) : NULL;
		if (vf) {
#ifndef _WIN32
			netDetachForReset(emu); // a loaded state can't carry the live link
#endif
			ok = mCoreLoadStateNamed(emu->core, vf, SAVESTATE_RTC) ? 1 : 0;
			vf->close(vf);
		}
		break;
	}
	case GBA_CMD_RESET:
#ifndef _WIN32
		netDetachForReset(emu); // drop the link before reset so it can't re-wedge
#endif
		emu->core->reset(emu->core);
		attachPeripherals(emu); // reset may drop the peripheral sources
		ok = 1;
		break;
	case GBA_CMD_SET_CHEATS:
		applyCheats(emu, c->path); // c->path is this command's private copy
		ok = 1;
		break;
	case GBA_CMD_PEEK:
		ok = peekMemory(emu, c->path, &value);
		break;
	case GBA_CMD_POKE:
		ok = pokeMemory(emu, c->path);
		break;
	case GBA_CMD_ROLLBACK_PROBE: {
		// v2.1 (d): measure snapshot + resim cost on *this* device, non-destructively
		// (snapshot the state, time snapshots + frames, then restore). State flags
		// exclude METADATA (its timestamp isn't part of the machine state).
		const int SFLAGS = SAVESTATE_SAVEDATA | SAVESTATE_RTC;
		struct VFile* keep = VFileMemChunk(NULL, 0);
		mCoreSaveStateNamed(emu->core, keep, SFLAGS); // to restore afterwards
		ssize_t sz = keep->size(keep);
		struct VFile* scratch = VFileMemChunk(NULL, 0);
		const int N = 30;
		int64_t t0 = nowNanos();
		for (int i = 0; i < N; ++i) {
			scratch->truncate(scratch, 0);
			scratch->seek(scratch, 0, SEEK_SET);
			mCoreSaveStateNamed(emu->core, scratch, SFLAGS);
		}
		int64_t snapNs = (nowNanos() - t0) / N;
		const int F = 16;
		t0 = nowNanos();
		for (int i = 0; i < F; ++i) {
			emu->core->runFrame(emu->core);
		}
		int64_t frameNs = (nowNanos() - t0) / F;
		keep->seek(keep, 0, SEEK_SET);
		mCoreLoadStateNamed(emu->core, keep, SAVESTATE_RTC); // undo the F frames
		scratch->close(scratch);
		keep->close(keep);
		atomic_store(&emu->probeSnapBytes, (int) sz);
		atomic_store(&emu->probeSnapUs, (int) (snapNs / 1000));
		atomic_store(&emu->probeFrameUs, (int) (frameNs / 1000));
		ok = 1;
		break;
	}
	default:
		ok = 0;
		break;
	}
	pushEvent(emu, c->id, c->cmd, ok, value);
}

static void drainCommands(GbaEmu* emu) {
	Command c;
	while (popCommand(emu, &c)) {
		runCommand(emu, &c);
		free(c.path);
	}
}

// --- triple-buffered video --------------------------------------------------

static void publishFrame(GbaEmu* emu) {
	// Copy the freshly rendered frame into the back slot, forcing alpha opaque
	// (mGBA leaves the alpha byte unset; Flutter expects opaque RGBA8888).
	mColor* back = emu->video[emu->bufBack];
	for (size_t i = 0; i < PIXEL_COUNT; ++i) {
		back[i] = emu->renderBuf[i] | 0xFF000000u;
	}
	pthread_mutex_lock(&emu->videoMtx);
	int tmp = emu->bufReady;
	emu->bufReady = emu->bufBack;
	emu->bufBack = tmp;
	emu->bufHasNew = true;
	emu->bufSeq++;
	pthread_mutex_unlock(&emu->videoMtx);
}

// --- cartridge hardware (M3) ------------------------------------------------
//
// The emulation thread reads these sources; Dart writes the backing atomics.
// Dart already converts raw sensors to mGBA's fixed-point, so the reads are
// trivial atomic loads.

static void rtcSample(struct mRTCSource* s) { (void) s; }
static time_t rtcUnixTime(struct mRTCSource* s) {
	struct GbaEmu* e = EMU_FROM(s, rtc);
	int64_t o = atomic_load(&e->rtcOverride);
	return o != 0 ? (time_t) o : time(NULL);
}

static void rotSample(struct mRotationSource* s) { (void) s; }
static int32_t rotReadTiltX(struct mRotationSource* s) {
	return atomic_load(&EMU_FROM(s, rotation)->tiltX);
}
static int32_t rotReadTiltY(struct mRotationSource* s) {
	return atomic_load(&EMU_FROM(s, rotation)->tiltY);
}
static int32_t rotReadGyroZ(struct mRotationSource* s) {
	return atomic_load(&EMU_FROM(s, rotation)->gyroZ);
}

static void luxSample(struct GBALuminanceSource* s) { (void) s; }
static uint8_t luxRead(struct GBALuminanceSource* s) {
	int v = atomic_load(&EMU_FROM(s, luminanceSrc)->luminance);
	return (uint8_t) (v < 0 ? 0 : (v > 255 ? 255 : v));
}

static void rumbleSetAmplitude(struct mRumbleIntegrator* r, float value) {
	struct GbaEmu* e = EMU_FROM(r, rumble);
	int amp = (int) (value * 255.0f + 0.5f);
	atomic_store(&e->rumbleAmplitude, amp < 0 ? 0 : (amp > 255 ? 255 : amp));
}

// Attach every peripheral source to the core. Called after each core reset.
static void attachPeripherals(struct GbaEmu* emu) {
	emu->rtc.sample = rtcSample;
	emu->rtc.unixTime = rtcUnixTime;
	emu->rtc.serialize = NULL; // real-time source: nothing to persist in a state
	emu->rtc.deserialize = NULL;
	mCoreSetRTC(emu->core, &emu->rtc);

	emu->rotation.sample = rotSample;
	emu->rotation.readTiltX = rotReadTiltX;
	emu->rotation.readTiltY = rotReadTiltY;
	emu->rotation.readGyroZ = rotReadGyroZ;
	emu->core->setPeripheral(emu->core, mPERIPH_ROTATION, &emu->rotation);

	emu->luminanceSrc.sample = luxSample;
	emu->luminanceSrc.readLuminance = luxRead;
	emu->core->setPeripheral(emu->core, mPERIPH_GBA_LUMINANCE, &emu->luminanceSrc);

	mRumbleIntegratorInit(&emu->rumble);
	emu->rumble.setRumble = rumbleSetAmplitude;
	emu->core->setPeripheral(emu->core, mPERIPH_RUMBLE, &emu->rumble.d);
}

// The hardware a game's cartridge has, from mGBA's built-in override database,
// looked up by its 4-char game code. Returns an HW_* bitmask (0 if unknown).
static int overrideHwForCode(const char* code) {
	if (!code) return 0;
	char id[4] = { 0, 0, 0, 0 };
	size_t n = strnlen(code, 4);
	memcpy(id, code, n);
	struct GBACartridgeOverride ov;
	memset(&ov, 0, sizeof(ov));
	memcpy(ov.id, id, 4);
	if (!GBAOverrideFind(NULL, &ov)) return 0;
	if (ov.hardware == HW_NO_OVERRIDE || ov.hardware < 0) return 0;
	return ov.hardware;
}

// --- link cable (v2.0 M1) ---------------------------------------------------
//
// Two emulators share one GBASIOLockstepCoordinator. Each core gets its own
// GBASIOLockstepDriver + mLockstepUser. The coordinator keeps the two cores in
// cycle-lockstep through one mutex; when a core must wait for its partner it
// calls our sleep() (a non-blocking flag set), and the emulation thread then
// parks on linkCv until a wake() from the partner's thread.

struct GbaLink {
	struct GBASIOLockstepCoordinator coord;
	GbaEmu* a;
	GbaEmu* b;
};

// sleep() is always called on this emu's own thread, under the coordinator
// mutex (self-sleep). We only raise a flag; the thread loop parks when it sees
// it, so we never block while holding the coordinator mutex.
static void linkSleep(struct mLockstepUser* u) {
	struct GbaEmu* e = EMU_FROM(u, linkUser);
	atomic_store(&e->linkAsleep, 1);
}

// wake() may come from the PARTNER's thread (under the coordinator mutex). Clear
// the flag and signal, taking linkMtx so a concurrently-parking thread can't
// miss the wakeup.
static void linkWake(struct mLockstepUser* u) {
	struct GbaEmu* e = EMU_FROM(u, linkUser);
	pthread_mutex_lock(&e->linkMtx);
	atomic_store(&e->linkAsleep, 0);
	pthread_cond_signal(&e->linkCv);
	pthread_mutex_unlock(&e->linkMtx);
}

static int linkRequestedId(struct mLockstepUser* u) {
	return EMU_FROM(u, linkUser)->linkRequestedId;
}

static void linkPlayerIdChanged(struct mLockstepUser* u, int id) {
	atomic_store(&EMU_FROM(u, linkUser)->linkPlayerId, id);
}

// --- transfer-rate instrumentation (M2 measurement) -------------------------
// Wrap the lockstep driver's finish* function pointers to count each completed
// SIO transfer by mode, then delegate to the real implementation. finishMulti/
// Normal fire once per transfer on each core, so a core's counter == the number
// of transfers it took part in. (A thin wrapper on pointers we own — no mGBA
// edit.) The originals are the same for every driver, captured once.
typedef void (*FinishMultiFn)(struct GBASIODriver*, uint16_t[4]);
typedef uint8_t (*FinishN8Fn)(struct GBASIODriver*);
typedef uint32_t (*FinishN32Fn)(struct GBASIODriver*);
static FinishMultiFn origFinishMulti;
static FinishN8Fn origFinishN8;
static FinishN32Fn origFinishN32;

// Fixed-delay buffer (spike/delay-link): record the partner's fresh word and return
// the one from D transfers earlier. Same deterministic rule on both cores, so the
// link stays symmetric; the only cost is each side acts on D-transfer-old partner
// data (input-delay netcode). During the first D transfers the buffer isn't full yet,
// so we return the fresh word (the delay ramps in) — a real game absorbs this in its
// link handshake; see docs/link-protocol.md §14. Emu-thread only (per-core ring).
#define LINK_DELAY_RING 64u
static uint16_t linkDelayApply(GbaEmu* e, uint16_t fresh) {
	int D = atomic_load(&e->linkDelayD);
	uint32_t n = e->linkDelayCount;
	e->linkDelayRing[n % LINK_DELAY_RING] = fresh;
	e->linkDelayCount = n + 1;
	if (D <= 0 || (uint32_t) D > n) {
		return fresh; // off, or not enough history yet (ramp-in)
	}
	return e->linkDelayRing[(n - (uint32_t) D) % LINK_DELAY_RING];
}

static void countFinishMulti(struct GBASIODriver* d, uint16_t data[4]) {
	GbaEmu* e = EMU_FROM(d, linkDriver);
	atomic_fetch_add(&e->linkXfersMulti, 1);
	origFinishMulti(d, data);
	// Delay the PARTNER slot(s) only (leave our own word fresh). For the 2-player
	// link the partner is the slot that isn't our player id.
	if (atomic_load(&e->linkDelayD) > 0) {
		int me = atomic_load(&e->linkPlayerId);
		int partner = (me == 0) ? 1 : 0;
		if (me >= 0) data[partner] = linkDelayApply(e, data[partner]);
	}
}
static uint8_t countFinishN8(struct GBASIODriver* d) {
	GbaEmu* e = EMU_FROM(d, linkDriver);
	atomic_fetch_add(&e->linkXfersNormal, 1);
	uint8_t w = origFinishN8(d);
	if (atomic_load(&e->linkDelayD) > 0) w = (uint8_t) linkDelayApply(e, w);
	return w; // a child receiving the master's word, delayed
}
static uint32_t countFinishN32(struct GBASIODriver* d) {
	GbaEmu* e = EMU_FROM(d, linkDriver);
	atomic_fetch_add(&e->linkXfersNormal, 1);
	uint32_t w = origFinishN32(d);
	if (atomic_load(&e->linkDelayD) > 0) w = linkDelayApply(e, (uint16_t) w);
	return w;
}

// Runs on the emu thread: attach this core to the shared coordinator and set its
// lockstep driver as the SIO peripheral (which inits + registers the player).
static void linkAttachOnThread(GbaEmu* emu) {
	emu->linkUser.sleep = linkSleep;
	emu->linkUser.wake = linkWake;
	emu->linkUser.requestedId = linkRequestedId;
	emu->linkUser.playerIdChanged = linkPlayerIdChanged;
	GBASIOLockstepDriverCreate(&emu->linkDriver, &emu->linkUser);
	// Insert the transfer counters (after Create set the real pointers).
	if (!origFinishMulti) {
		origFinishMulti = emu->linkDriver.d.finishMultiplayer;
		origFinishN8 = emu->linkDriver.d.finishNormal8;
		origFinishN32 = emu->linkDriver.d.finishNormal32;
	}
	emu->linkDriver.d.finishMultiplayer = countFinishMulti;
	emu->linkDriver.d.finishNormal8 = countFinishN8;
	emu->linkDriver.d.finishNormal32 = countFinishN32;
	atomic_store(&emu->linkXfersMulti, 0);
	atomic_store(&emu->linkXfersNormal, 0);
	emu->linkLogFrame = 0;
	emu->linkLogXfers = 0;
	emu->linkDelayCount = 0; // fresh delay buffer for this session (D is kept)
	GBASIOLockstepCoordinatorAttach(emu->linkCoord, &emu->linkDriver);
	emu->core->setPeripheral(emu->core, mPERIPH_GBA_LINK_PORT, &emu->linkDriver.d);
	atomic_store(&emu->linkAttached, 1);
}

// Runs on the emu thread: drop the SIO driver (deinit removes the player from
// the coordinator) and return to solo play.
static void linkDetachOnThread(GbaEmu* emu) {
	emu->core->setPeripheral(emu->core, mPERIPH_GBA_LINK_PORT, NULL);
	if (emu->linkCoord) {
		GBASIOLockstepCoordinatorDetach(emu->linkCoord, &emu->linkDriver);
	}
	emu->linkCoord = NULL;
	atomic_store(&emu->linkPlayerId, -1);
	atomic_store(&emu->linkAttached, 0);
	// Never leave the thread parked once we're solo again.
	pthread_mutex_lock(&emu->linkMtx);
	atomic_store(&emu->linkAsleep, 0);
	pthread_cond_signal(&emu->linkCv);
	pthread_mutex_unlock(&emu->linkMtx);
}

// Logs transfers-per-frame about once a second while linked (M2 measurement:
// run `adb logcat -s gba.link` during idle / a trade / a battle to read the rate
// that drives the per-transfer stall math in docs/link-protocol.md).
static void linkRateLog(GbaEmu* emu) {
	if (!atomic_load(&emu->linkAttached)) {
		return;
	}
	uint32_t frame = emu->core->frameCounter(emu->core);
	if (frame - emu->linkLogFrame < 60) {
		return;
	}
	uint32_t multi = atomic_load(&emu->linkXfersMulti);
	uint32_t normal = atomic_load(&emu->linkXfersNormal);
	uint32_t total = multi + normal;
	uint32_t df = frame - emu->linkLogFrame;
	uint32_t dx = total - emu->linkLogXfers;
	unsigned tpf100 = df ? (dx * 100u + df / 2) / df : 0; // transfers/frame x100
#ifdef __ANDROID__
	__android_log_print(ANDROID_LOG_INFO, "gba.link",
			"transfers/frame=%u.%02u (%uf window); cumulative multi=%u normal=%u",
			tpf100 / 100, tpf100 % 100, df, multi, normal);
#else
	fprintf(stderr, "gba.link: transfers/frame=%u.%02u (%uf); multi=%u normal=%u\n",
			tpf100 / 100, tpf100 % 100, df, multi, normal);
#endif
	emu->linkLogFrame = frame;
	emu->linkLogXfers = total;
}

// Parks the emulation thread while the lockstep has this core asleep (waiting
// for its link partner). Returns when a wake() clears the flag, or on stop.
static void parkOnLink(GbaEmu* emu) {
	pthread_mutex_lock(&emu->linkMtx);
	atomic_store(&emu->linkParked, 1);
	while (atomic_load(&emu->linkAsleep) && atomic_load(&emu->runState) == RS_RUNNING) {
		pthread_cond_wait(&emu->linkCv, &emu->linkMtx);
	}
	atomic_store(&emu->linkParked, 0);
	pthread_mutex_unlock(&emu->linkMtx);
}

// Performs any requested attach/detach on this (the emu's own) thread.
static void linkService(GbaEmu* emu) {
	int op = atomic_load(&emu->linkOp);
	if (!op) {
		return;
	}
	atomic_store(&emu->linkOp, 0);
	if (op == 1) {
		linkAttachOnThread(emu);
	} else {
		linkDetachOnThread(emu);
	}
}

// --- network link (v2.0 M2) -------------------------------------------------
// A GBASIODriver that performs the SIO transfer handshake over TCP (gba_link_net.c)
// instead of mGBA's in-process lockstep. The host (player 0) clocks transfers and
// blocks on each ACK; the guest (player 1) completes transfers as they arrive.
#ifndef _WIN32

#define GBA_NET_APP_VERSION 20000u // v2.0.0 build, informational across a matching proto

// This core's outgoing shift-register word for [mode], right-aligned in a u32.
static uint32_t netReadSend(struct GBASIO* sio, enum GBASIOMode mode) {
	switch (mode) {
	case GBA_SIO_MULTI:     return sio->p->memory.io[GBA_REG(SIOMLT_SEND)];
	case GBA_SIO_NORMAL_8:  return sio->p->memory.io[GBA_REG(SIODATA8)] & 0xFF;
	case GBA_SIO_NORMAL_32: return (uint32_t) sio->p->memory.io[GBA_REG(SIODATA32_LO)]
			| ((uint32_t) sio->p->memory.io[GBA_REG(SIODATA32_HI)] << 16);
	default:                return 0xFFFFFFFF;
	}
}

static uint8_t netWireMode(enum GBASIOMode mode) {
	switch (mode) {
	case GBA_SIO_MULTI:     return GBA_NET_MODE_MULTI;
	case GBA_SIO_NORMAL_8:  return GBA_NET_MODE_NORMAL8;
	case GBA_SIO_NORMAL_32: return GBA_NET_MODE_NORMAL32;
	default:                return 0;
	}
}

static bool netReady(GbaEmu* emu) {
	return emu->netLink && GbaNetLinkState(emu->netLink) == GBA_NET_READY;
}

// Our video frame RELATIVE to link attach (§5a). Absolute frame counts differ
// between two phones that have been running independently, so the drift bound
// must compare frames-since-link, not raw counters.
static uint32_t netRelFrame(GbaEmu* emu) {
	return atomic_load(&emu->frameCount) - emu->netFrameBase;
}

// v2.1 study trace: append one transfer (host side, which holds both words) to the
// CSV, lazily opening/closing the file as recording toggles. Emu-thread only; a
// no-op unless recording. fflush each line so a trace is intact even if the app is
// killed before the session ends.
static void netTraceWrite(GbaEmu* emu, uint32_t cycle, uint8_t mode, uint16_t w0, uint16_t w1) {
	int want = atomic_load(&emu->netTraceOn);
	if (want && !emu->netTraceFile) {
		emu->netTraceFile = fopen(emu->netTracePath, "w");
		atomic_store(&emu->netTraceCount, 0);
		if (emu->netTraceFile) {
			fprintf(emu->netTraceFile, "cycle,mode,word0,word1\n");
		}
	} else if (!want && emu->netTraceFile) {
		fclose(emu->netTraceFile);
		emu->netTraceFile = NULL;
	}
	if (emu->netTraceFile) {
		fprintf(emu->netTraceFile, "%u,%u,%u,%u\n", cycle, (unsigned) mode, w0, w1);
		fflush(emu->netTraceFile);
		atomic_fetch_add(&emu->netTraceCount, 1);
	}
}

// Close the trace file if open (emu thread): called on link detach / shutdown so a
// session that stops recording without a further transfer still flushes + closes.
static void netTraceClose(GbaEmu* emu) {
	if (emu->netTraceFile) {
		fclose(emu->netTraceFile);
		emu->netTraceFile = NULL;
	}
}

// SIO driver vtable. The driver struct is emu->netSio; recover emu with EMU_FROM.
static bool netDrvInit(struct GBASIODriver* d) { (void) d; return true; }
static void netDrvDeinit(struct GBASIODriver* d) { (void) d; }
static void netDrvReset(struct GBASIODriver* d) { (void) d; }
static uint32_t netDrvId(const struct GBASIODriver* d) { (void) d; return 0x74654E6Cu; } // 'lNet'
static void netDrvSetMode(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; }
static bool netDrvHandlesMode(struct GBASIODriver* d, enum GBASIOMode m) { (void) d; (void) m; return true; }

static int netDrvConnectedDevices(struct GBASIODriver* d) {
	return netReady(EMU_FROM(d, netSio)) ? 1 : 0;
}
static int netDrvDeviceId(struct GBASIODriver* d) {
	return EMU_FROM(d, netSio)->netRole;
}

static uint16_t netDrvWriteSIOCNT(struct GBASIODriver* d, uint16_t value) {
	GbaEmu* emu = EMU_FROM(d, netSio);
	if (d->p->mode == GBA_SIO_MULTI) {
		bool ready = netReady(emu);
		value = GBASIOMultiplayerSetReady(value, ready);
		d->p->rcnt = GBASIORegisterRCNTSetSd(d->p->rcnt, ready);
		// The host (player 0) is the clock owner. sio.c re-ORs bits 2-7 from the
		// previous siocnt (value |= siocnt & 0xFC), which makes the Slave bit (set
		// while we were still unconnected) sticky. Clear it once connected so the
		// game sees the host as the parent — mGBA's lockstep does the same on attach.
		if (emu->netRole == 0 && ready) {
			value = GBASIOMultiplayerClearSlave(value);
		}
	}
	return value;
}
static uint16_t netDrvWriteRCNT(struct GBASIODriver* d, uint16_t value) { (void) d; return value; }

// Host only: capture our send word, send a TRANSFER, block until its ACK. Return
// true so mGBA schedules completeEvent; finish* then returns the exchanged data.
// On link loss WaitAck fails and we finish with the 0xFF.. fill (the game's own
// link-timeout handling takes over; Dart sees the lost state and tears down).
static bool netDrvStart(struct GBASIODriver* d) {
	GbaEmu* emu = EMU_FROM(d, netSio);
	struct GBASIO* sio = d->p;
	if (emu->netRole != 0) {
		return false; // a child never clocks a transfer (as in M1)
	}
	enum GBASIOMode mode = sio->mode;
	emu->netSendLatched = netReadSend(sio, mode);
	uint32_t seq = ++emu->netSeq;
	// Stamp the transfer with the exact cycle we sampled our send register, so the
	// guest samples its own register at the mapped cycle (§5 cycle-exact lockstep).
	uint32_t cycle = (uint32_t) mTimingCurrentTime(&sio->p->timing);
	GbaNetLinkSendTransfer(emu->netLink, seq, netWireMode(mode),
			emu->netSendLatched, netRelFrame(emu), cycle);
	uint32_t acked = 0xFFFFFFFF;
	GbaNetLinkWaitAck(emu->netLink, seq, &acked, NULL);
	emu->netRecvData = acked;
	atomic_fetch_add(&emu->netXfers, 1);
	// v2.1 study: host records {cycle, mode, hostWord, guestWord} per transfer.
	netTraceWrite(emu, cycle, netWireMode(mode),
			(uint16_t) emu->netSendLatched, (uint16_t) acked);
	return true;
}

// Guest: the scheduled completion fires at the cycle mapped from the host's
// transfer (§5), so our send register now holds exactly the word our ROM meant
// for THIS transfer. Sample it here (not at poll time) and reply — the cycle-exact
// ACK. Called from EVERY finish* so Normal 8/32 transfers get ACK'd too, not just
// Multiplayer; otherwise the host blocks on WaitAck forever and both sides wedge
// (the Cable Club's connect handshake uses Normal mode before the Multiplayer
// trade, so skipping it froze the guest the instant it linked).
static void netGuestSampleAck(GbaEmu* emu, struct GBASIO* sio) {
	emu->netSendLatched = netReadSend(sio, sio->mode);
	GbaNetLinkSendAck(emu->netLink, emu->netPendingSeq,
			emu->netSendLatched, netRelFrame(emu));
	atomic_fetch_add(&emu->netXfers, 1);
}

static void netDrvFinishMulti(struct GBASIODriver* d, uint16_t data[4]) {
	GbaEmu* emu = EMU_FROM(d, netSio);
	if (emu->netRole == 1) {
		netGuestSampleAck(emu, d->p);
	}
	uint16_t me = (uint16_t) emu->netSendLatched;
	uint16_t peer = (uint16_t) emu->netRecvData;
	// SIOMULTI0 = player 0 (host), SIOMULTI1 = player 1 (guest): both ends agree.
	if (emu->netRole == 0) { data[0] = me; data[1] = peer; }
	else                   { data[0] = peer; data[1] = me; }
	data[2] = 0xFFFF;
	data[3] = 0xFFFF;
}
static uint8_t netDrvFinishN8(struct GBASIODriver* d) {
	GbaEmu* emu = EMU_FROM(d, netSio);
	if (emu->netRole == 1) {
		netGuestSampleAck(emu, d->p);
	}
	return (uint8_t) emu->netRecvData; // slave receives the master's word
}
static uint32_t netDrvFinishN32(struct GBASIODriver* d) {
	GbaEmu* emu = EMU_FROM(d, netSio);
	if (emu->netRole == 1) {
		netGuestSampleAck(emu, d->p);
	}
	return emu->netRecvData;
}

static void netGrantEventCb(struct mTiming* t, void* context, uint32_t late);

static void netDriverInit(GbaEmu* emu) {
	memset(&emu->netSio, 0, sizeof(emu->netSio));
	emu->netGrantEvent.context = emu;
	emu->netGrantEvent.callback = netGrantEventCb;
	emu->netGrantEvent.name = "gba.netgrant";
	emu->netGrantEvent.priority = 0;
	emu->netSio.init = netDrvInit;
	emu->netSio.deinit = netDrvDeinit;
	emu->netSio.reset = netDrvReset;
	emu->netSio.driverId = netDrvId;
	emu->netSio.setMode = netDrvSetMode;
	emu->netSio.handlesMode = netDrvHandlesMode;
	emu->netSio.connectedDevices = netDrvConnectedDevices;
	emu->netSio.deviceId = netDrvDeviceId;
	emu->netSio.writeSIOCNT = netDrvWriteSIOCNT;
	emu->netSio.writeRCNT = netDrvWriteRCNT;
	emu->netSio.start = netDrvStart;
	emu->netSio.finishMultiplayer = netDrvFinishMulti;
	emu->netSio.finishNormal8 = netDrvFinishN8;
	emu->netSio.finishNormal32 = netDrvFinishN32;
}

// No-op timing event used only as a precise stopping point: scheduling it at the
// grant boundary makes the guest's core run exactly to that cycle and no further
// (§5), so a transfer's mapped sample cycle is never left in our past.
static void netGrantEventCb(struct mTiming* t, void* context, uint32_t late) {
	(void) t; (void) context; (void) late;
}

// Guest: if a TRANSFER is pending and no completion is already in flight, record
// the host's word + seq and schedule the SIO completion at the mapped cycle
// (host cycle + offset). We do NOT sample our send register or ACK here — that
// happens in netDrvFinishMulti when the scheduled completion fires, at exactly
// the mapped cycle, so both ends sample the same logical instant (§5). One at a
// time: the host blocks per transfer so only one is ever outstanding.
static void netPumpGuest(GbaEmu* emu) {
	if (emu->netRole != 1 || !emu->netLink) {
		return;
	}
	struct GBASIO* sio = emu->netSio.p;
	if (!sio || mTimingIsScheduled(&sio->p->timing, &sio->completeEvent)) {
		return;
	}
	struct GbaNetTransfer t;
	if (!GbaNetLinkPollTransfer(emu->netLink, &t)) {
		return;
	}
	uint32_t now = (uint32_t) mTimingCurrentTime(&sio->p->timing);
	// Anchor the host<->guest cycle mapping on the first transfer we service.
	if (!emu->netOffsetSet) {
		emu->netCycleOffset = (int32_t) (now - t.cycle);
		emu->netOffsetSet = true;
	}
	emu->netRecvData = t.data;   // host's word for this transfer
	emu->netPendingSeq = t.seq;  // ACK'd (with our sampled word) when the finish fires
	if (t.mode == GBA_NET_MODE_MULTI) {
		sio->siocnt |= 0x80; // Busy; cleared by the finish
	}
	// Complete at exactly the mapped cycle t.cycle + offset. The clamp keeps us at
	// or behind the grant (>= t.cycle), so the target is now-or-future; schedule a
	// minimum of 1 cycle ahead to avoid a same-tick completion race.
	int32_t when = (int32_t) (t.cycle + (uint32_t) emu->netCycleOffset - now);
	if (when < 1) {
		when = 1;
	}
	mTimingDeschedule(&sio->p->timing, &sio->completeEvent);
	mTimingSchedule(&sio->p->timing, &sio->completeEvent, when);
}

// (Removed: §5a frame-drift throttle. It compared ABSOLUTE frame counters, which
// are unrelated between two phones that ran independently before linking — the
// host would read itself as thousands of frames "ahead" of a freshly-joined guest
// and park for minutes. The cycle-exact lockstep (§5) supersedes it: the guest is
// paced to the host's cycle grants through the offset anchored at the first
// transfer — properly synchronized — and the host is paced by blocking on each
// transfer's ACK, so neither can outrun the other.)

// --- v2.1 M3a: rollback engine callbacks + run path (emu thread) -------------
// SHELVED (v2.1, after the time-box): the whole speculative run path is compiled
// in ONLY when GBA_ROLLBACK_ENABLED is defined (debug/test builds — see native/
// CMakeLists.txt GBA_ENABLE_ROLLBACK). Release builds never compile it, so there
// is no way for gba_link_net_set_rollback to spin up an engine in shipping code.
// Why shelved + how a future attempt should restart: docs/link-protocol.md §13.9
// and memory/v2-1-rollback-session2-result.md (+ the stashed single-owner attempt).
#define RB_HASH_EVERY 256u
#define RB_HASH_RING  512u

#ifdef GBA_ROLLBACK_ENABLED
// Predict the partner's word: mirror-local (remote == our own word this transfer).
// §13.4: the two games run a near-symmetric protocol, so this is right ~98% in a
// trade. (A timing predictor is unnecessary here — flow control + the engine's
// per-transfer indices handle timing; value prediction is what rolls back.)
static uint16_t rbPredictCb(void* ctx, uint32_t gi, uint16_t own) {
	GbaEmu* emu = ctx;
	if (atomic_load(&emu->rbForceWrong)) {
		return own ^ 0x5A5A; // test hook: a deliberately wrong guess (a bad window)
	}
	int pct = atomic_load(&emu->rbMispredictPct);
	if (pct > 0) {
		// A-gate adversary: deterministically (by gi) mispredict ~pct% of words with a
		// plausible-but-wrong value. Exercises genuine value rollbacks at a chosen rate.
		uint32_t h = (gi * 2654435761u) >> 24; // cheap hash of the index
		if ((int) (h % 100u) < pct) {
			return own ^ 0x00FF; // wrong (flips the low byte the counter ROM checks)
		}
	}
	if (atomic_load(&emu->rbSyncMode)) {
		// Synchronous mode: predict the REAL delivered word → never mispredict, never
		// roll back. Flow control keeps the head at the delivered frontier so this is
		// present; if it just hasn't arrived, mirror-local is the safe guess.
		uint16_t w;
		if (emu->netLink && GbaNetLinkGetWord(emu->netLink, gi, &w)) {
			return w;
		}
	}
	return own; // mirror-local
}

// Truth = the partner's real word for gi, delivered over the net. The run loop's
// rbPendingConfirm flow-control gate guarantees it is present before a confirm; the
// mirror fallback should never fire (defensive only).
static uint16_t rbTruthCb(void* ctx, uint32_t gi) {
	GbaEmu* emu = ctx;
	uint16_t w = 0;
	if (emu->netLink) {
		GbaNetLinkGetWord(emu->netLink, gi, &w);
	}
	return w;
}

// A frame is now confirmed (final). Accumulate the committed partner-word hash — the
// desync tripwire. Machine state isn't comparable across two different games, but
// both peers see the same agreed cable traffic, so these hashes must match.
static void rbCommitCb(void* ctx, uint32_t frame, uint64_t stateHash) {
	GbaEmu* emu = ctx;
	(void) stateHash;
	const uint16_t* w;
	int n = rbFrameRemote(emu->rbEngine, frame, &w);
	for (int i = 0; i < n; ++i) {
		emu->rbCommitHash = (emu->rbCommitHash ^ (w[i] & 0xFF)) * 1099511628211ULL;
		emu->rbCommitHash = (emu->rbCommitHash ^ (w[i] >> 8)) * 1099511628211ULL;
	}
	emu->rbCommitFrame = frame;
	if (frame % RB_HASH_EVERY == 0) {
		emu->rbHashAt[(frame / RB_HASH_EVERY) % RB_HASH_RING] = emu->rbCommitHash;
	}
}

// Drive one emulated frame through the rollback engine (replaces runOneFrame when
// rollback is live). Returns true if it had to stall for the partner (wait, not
// compute — the caller excludes that from the fps/compute overlay).
static bool runRollbackFrame(GbaEmu* emu) {
	bool stalled = false;
	int sync = atomic_load(&emu->rbSyncMode);
	// Flow control. Always: never confirm a frame whose partner words haven't arrived.
	// In SYNC mode, additionally keep the head at the delivered frontier (don't run
	// ahead of the partner) so predictions are the real word — no speculation.
	uint32_t maxGi;
	int guard = 0;
	for (;;) {
		int need = 0;
		if (rbPendingConfirm(emu->rbEngine, &maxGi) &&
				(int32_t) (GbaNetLinkRecvHi(emu->netLink) - maxGi) < 0) {
			need = 1;
		}
		if (sync && (int32_t) (GbaNetLinkRecvHi(emu->netLink) - emu->rbSentHi) < 0) {
			need = 1; // sync: wait for the partner to catch up to our last-sent word
		}
		if (!need || GbaNetLinkState(emu->netLink) != GBA_NET_READY ||
				atomic_load(&emu->runState) != RS_RUNNING) {
			break;
		}
		stalled = true;
		struct timespec ts = { 0, 500000 }; // 0.5 ms; the net thread fills the ring
		nanosleep(&ts, NULL);
		if (++guard > 20000) break; // ~10s: partner vanished — let liveness tear down
	}
	if (atomic_load(&emu->runState) != RS_RUNNING) {
		return stalled;
	}
	uint32_t rollsBefore = rbRollbacks(emu->rbEngine);
	rbStep(emu->rbEngine);
	atomic_store(&emu->netXfers, (uint32_t) rbTransfers(emu->rbEngine)); // committed count

	// Adaptive fallback controller: a sliding window of "did this frame roll back".
	// Above a threshold → fall back to synchronous; below → return to rollback.
	// rbForceMode overrides for testing (-1 auto, 0 rollback, 1 sync).
	int rolled = (rbRollbacks(emu->rbEngine) != rollsBefore) ? 1 : 0;
	emu->rbWinSum -= emu->rbMissWin[emu->rbWinPos];
	emu->rbMissWin[emu->rbWinPos] = (uint8_t) rolled;
	emu->rbWinSum += rolled;
	emu->rbWinPos = (emu->rbWinPos + 1) % (int) sizeof(emu->rbMissWin);
	int force = atomic_load(&emu->rbForceMode);
	int want = sync;
	if (force >= 0) {
		want = force;
	} else {
		int pct = emu->rbWinSum * 100 / (int) sizeof(emu->rbMissWin);
		if (!sync && pct > 50) want = 1;
		else if (sync && pct < 15) want = 0;
	}
	if (want != sync) {
		atomic_store(&emu->rbSyncMode, want);
		if (want) emu->rbToSync++; else emu->rbToRollback++;
	}
	if (want) emu->rbFramesSync++;

	// Stream this frame's freshly-produced local words to the peer (by global gi).
	uint32_t firstGi; const uint16_t* lw;
	int n = rbHeadLocal(emu->rbEngine, &firstGi, &lw);
	for (int i = 0; i < n; ++i) {
		uint32_t gi = firstGi + (uint32_t) i;
		if ((int32_t) (gi - emu->rbSentHi) >= 0) {
			GbaNetLinkSendWord(emu->netLink, gi, lw[i]);
			emu->rbSentHi = gi + 1;
		}
	}
	// Ship our committed hash periodically; compare any the peer has sent.
	if (emu->rbCommitFrame && emu->rbCommitFrame != emu->rbLastHashFrame &&
			emu->rbCommitFrame % RB_HASH_EVERY == 0) {
		GbaNetLinkSendHash(emu->netLink, emu->rbCommitFrame, emu->rbCommitHash);
		emu->rbLastHashFrame = emu->rbCommitFrame;
	}
	uint32_t pf, pseq; uint64_t ph;
	if (GbaNetLinkGetPeerHash(emu->netLink, &pf, &ph, &pseq) && pseq != emu->rbPeerHashSeqSeen) {
		emu->rbPeerHashSeqSeen = pseq;
		if (pf % RB_HASH_EVERY == 0 && pf <= emu->rbCommitFrame) {
			uint64_t mine = emu->rbHashAt[(pf / RB_HASH_EVERY) % RB_HASH_RING];
			if (mine != ph) {
				atomic_fetch_add(&emu->rbDesyncs, 1);
			}
		}
	}
	return stalled;
}
#endif // GBA_ROLLBACK_ENABLED

// Attach/detach the net SIO driver on this (the emu's own) thread.
static void netService(GbaEmu* emu) {
	int op = atomic_load(&emu->netOp);
	if (!op) {
		return;
	}
	atomic_store(&emu->netOp, 0);
	if (op == 1) {
#ifdef GBA_ROLLBACK_ENABLED
		if (atomic_load(&emu->netRollback)) {
			// Rollback mode (M3a): the engine installs its OWN Multiplayer SIO driver
			// and drives the core speculatively. warmup=0 — the game is already past
			// boot (in the link room) when we attach, so the current state is the
			// confirmed baseline. L is a fixed lag covering the §11 RTT range; R the
			// snapshot ring. predict = mirror-local, truth = delivered partner words.
			const int L = 6, R = L + 3;
			emu->rbSentHi = 0;
			emu->rbCommitHash = 1469598103934665603ULL;
			emu->rbCommitFrame = 0;
			emu->rbLastHashFrame = 0;
			emu->rbPeerHashSeqSeen = 0;
			atomic_store(&emu->rbDesyncs, 0);
			atomic_store(&emu->rbSyncMode, 0);
			atomic_store(&emu->rbForceMode, -1); // auto
			atomic_store(&emu->rbForceWrong, 0);
			// (rbMispredictPct is a test knob set by the harness; don't reset it here.)
			memset(emu->rbMissWin, 0, sizeof(emu->rbMissWin));
			emu->rbWinPos = emu->rbWinSum = 0;
			emu->rbToSync = emu->rbToRollback = emu->rbFramesSync = 0;
			emu->rbEngine = rbCreate(emu->core, R, L, 0,
					rbPredictCb, rbTruthCb, rbCommitCb, emu);
		}
#endif // GBA_ROLLBACK_ENABLED
		if (!emu->rbEngine) {
			// Synchronous v2.0 path (rollback compiled out, flag off, or create failed).
			emu->core->setPeripheral(emu->core, mPERIPH_GBA_LINK_PORT, &emu->netSio);
		}
		atomic_store(&emu->linkPlayerId, emu->netRole);
		emu->netFrameBase = atomic_load(&emu->frameCount); // §5a: frames sent relative to here
		atomic_store(&emu->netAttached, 1);
	} else {
		if (emu->rbEngine) {
			rbDestroy(emu->rbEngine); // also detaches its SIO driver (setPeripheral NULL)
			emu->rbEngine = NULL;
		} else {
			emu->core->setPeripheral(emu->core, mPERIPH_GBA_LINK_PORT, NULL);
		}
		atomic_store(&emu->netAttached, 0);
		atomic_store(&emu->linkPlayerId, -1);
		atomic_store(&emu->netTraceOn, 0); // end any trace with the session
		netTraceClose(emu);
	}
}

// A game reset or save-state load cannot carry a live link: the reloaded game
// would re-enter a half-alive SIO handshake and hang forever (GBA link code has
// no "cable changed" timeout — it just spins on the registers, freezing the
// picture). So detach the net SIO driver inline here (we own it on the emu
// thread, so this is race-free) the instant we reset, then flag Dart to finish
// tearing the socket down on its own thread — it owns emu->netLink's lifetime,
// so freeing it there avoids racing Dart's status reads. Safe no-op if no link.
static void netDetachForReset(GbaEmu* emu) {
	if (!emu->netLink || !atomic_load(&emu->netAttached)) {
		return;
	}
	if (emu->rbEngine) {
		rbDestroy(emu->rbEngine); // detaches the engine's SIO driver too
		emu->rbEngine = NULL;
	} else {
		emu->core->setPeripheral(emu->core, mPERIPH_GBA_LINK_PORT, NULL);
	}
	atomic_store(&emu->netAttached, 0);
	atomic_store(&emu->linkPlayerId, -1);
	atomic_store(&emu->netOp, 0); // cancel any pending attach/detach request
	emu->netOffsetSet = false;
	atomic_store(&emu->netNeedsTeardown, 1);
	atomic_store(&emu->netTraceOn, 0);
	netTraceClose(emu);
}

#endif // !_WIN32

// Runs exactly one video frame. When linked, drives the core one runLoop slice
// at a time instead of a whole runFrame, so mGBA's SIO lockstep can pause this
// core MID-frame: each time it puts us to sleep we park until the partner wakes
// us. This is what keeps the two cores in cycle-lockstep (mGBA's own threaded
// frontend does the same — it steps core->runLoop and checks for a pause after
// every slice). Returns true if we parked at least once (so the caller resyncs
// its pacing clock).
static bool runOneFrame(GbaEmu* emu) {
	if (!atomic_load(&emu->linkAttached)) {
#ifndef _WIN32
		if (atomic_load(&emu->netAttached) && emu->netRole == 1) {
			// Net guest: slice the frame so incoming transfers complete mid-frame
			// (a game does several per frame); the host path blocks inline instead.
			// §5 cycle-exact lockstep: never run past the host's granted cycle. We
			// stop the core exactly at the boundary (netGrantEvent) and, if there is
			// nothing to service there, park until the host grants more — so a
			// transfer's mapped sample cycle is never left behind us.
			struct GBASIO* sio = emu->netSio.p;
			struct mTiming* timing = sio ? &sio->p->timing : NULL;
			uint32_t gframe = emu->core->frameCounter(emu->core);
			int gguard = 0;
			while (emu->core->frameCounter(emu->core) == gframe) {
				netPumpGuest(emu);
				if (emu->netOffsetSet && timing &&
						GbaNetLinkState(emu->netLink) == GBA_NET_READY) {
					uint32_t grant = GbaNetLinkPeerGrant(emu->netLink);
					uint32_t boundary = grant + (uint32_t) emu->netCycleOffset;
					uint32_t now = (uint32_t) mTimingCurrentTime(timing);
					int32_t toBoundary = (int32_t) (boundary - now); // >0 = ahead of us
					bool busy = mTimingIsScheduled(timing, &sio->completeEvent);
					if (!busy && toBoundary <= 0 && !GbaNetLinkHasPending(emu->netLink)) {
						// At the boundary with nothing to do: wait for a higher grant
						// instead of running ahead. Bounded wait so we recheck runState.
						GbaNetLinkWaitGrant(emu->netLink, grant, 100);
						if (atomic_load(&emu->runState) != RS_RUNNING) {
							break;
						}
						continue;
					}
					// Stop the slice exactly at the boundary (no overrun past it).
					mTimingDeschedule(timing, &emu->netGrantEvent);
					mTimingSchedule(timing, &emu->netGrantEvent, toBoundary > 0 ? toBoundary : 1);
				}
				emu->core->runLoop(emu->core);
				if (atomic_load(&emu->runState) != RS_RUNNING || ++gguard > 400000) {
					break;
				}
			}
			if (timing) {
				mTimingDeschedule(timing, &emu->netGrantEvent);
			}
			return false;
		}
#endif
		emu->core->runFrame(emu->core); // solo, or net host (start() blocks inline)
		return false;
	}
	bool parked = false;
	uint32_t frame = emu->core->frameCounter(emu->core);
	int guard = 0;
	while (emu->core->frameCounter(emu->core) == frame) {
		if (atomic_load(&emu->linkAsleep)) {
			parkOnLink(emu);
			parked = true;
			if (atomic_load(&emu->runState) != RS_RUNNING) {
				break;
			}
		}
		emu->core->runLoop(emu->core);
		if (++guard > 400000) {
			break; // never hang a whole frame, even if the partner vanishes
		}
	}
	return parked;
}

// --- audio ------------------------------------------------------------------

// Resamples this frame's core audio to the device rate and pushes it, blocking
// on free space so emulation speed follows audio consumption (1.0x pacing).
static void pumpAudio(GbaEmu* emu) {
	mAudioResamplerProcess(&emu->resampler);
	int16_t chunk[AUDIO_CHUNK_FRAMES * 2];
	size_t got;
	while ((got = mAudioBufferRead(&emu->resampleDest, chunk, AUDIO_CHUNK_FRAMES)) > 0) {
		size_t off = 0;
		while (off < got) {
			if (atomic_load(&emu->runState) != RS_RUNNING) {
				return; // pausing/stopping: stop feeding audio
			}
			audio_backend_wait_space(emu->audio, got - off, AUDIO_WAIT_TIMEOUT_MS);
			size_t w = audio_backend_write(emu->audio, chunk + off * 2, got - off);
			off += w;
			if (w == 0) {
				break; // ring aborted (pause/stop)
			}
		}
		if (got < AUDIO_CHUNK_FRAMES) {
			break;
		}
	}
}

// --- emulation thread -------------------------------------------------------

static void* emuThreadMain(void* arg) {
	GbaEmu* emu = (GbaEmu*) arg;
#ifdef __ANDROID__
	// Run emulation at audio-thread priority so the scheduler keeps it on a fast
	// core and it reliably produces a frame every ~16.7ms (non-fatal if denied).
	setpriority(PRIO_PROCESS, 0, -16);
#endif
	// Point mGBA at the single persistent render buffer before resetting.
	emu->core->setVideoBuffer(emu->core, emu->renderBuf, GBA_SCREEN_WIDTH);
	emu->core->reset(emu->core);
	attachPeripherals(emu); // RTC, rumble, tilt/gyro, solar sensor
	atomic_store(&emu->frameCount, 0);

	// Audio: failure here is non-fatal (clock-timed, silent).
	unsigned coreRate = emu->core->audioSampleRate(emu->core);
	bool audioOk = false;
	int deviceRate = audio_backend_open(emu->audio, 0, 2);
	if (deviceRate > 0) {
		mAudioBufferInit(&emu->resampleDest, RESAMPLE_DEST_FRAMES, 2);
		mAudioResamplerInit(&emu->resampler, mINTERPOLATOR_COSINE);
		mAudioResamplerSetSource(&emu->resampler, emu->core->getAudioBuffer(emu->core),
				coreRate, true);
		mAudioResamplerSetDestination(&emu->resampler, &emu->resampleDest, deviceRate);
		audio_backend_start(emu->audio);
		audioOk = true;
		atomic_store(&emu->audioRate, deviceRate);
		// One-shot: confirms the audio-driven 1.0x timing is set up right.
		double ratio = coreRate ? (double) deviceRate / (double) coreRate : 0.0;
		size_t ringCap = audio_backend_capacity(emu->audio);
#ifdef __ANDROID__
		__android_log_print(ANDROID_LOG_INFO, "gba.audio",
				"device=%dHz core=%uHz ratio=%.4f ringCap=%zuframes chunk=%dframes",
				deviceRate, coreRate, ratio, ringCap, AUDIO_CHUNK_FRAMES);
#else
		fprintf(stderr, "gba.audio: device=%dHz core=%uHz ratio=%.4f "
				"ringCap=%zuframes chunk=%dframes\n",
				deviceRate, coreRate, ratio, ringCap, AUDIO_CHUNK_FRAMES);
#endif
	}

	bool prevAudioDriven = false;
	int64_t deadline = nowNanos();

	for (;;) {
		int state = atomic_load(&emu->runState);
		if (state == RS_STOPPING) {
			break;
		}
		if (state == RS_PAUSED) {
			// Run anything queued before idling (e.g. an auto-save state the UI
			// requested just before backgrounding the app).
			drainCommands(emu);
			if (audioOk) {
				audio_backend_pause(emu->audio);
			}
			pthread_mutex_lock(&emu->stateMtx);
			while (atomic_load(&emu->runState) == RS_PAUSED) {
				pthread_cond_wait(&emu->stateCv, &emu->stateMtx);
			}
			pthread_mutex_unlock(&emu->stateMtx);
			if (atomic_load(&emu->runState) == RS_STOPPING) {
				break;
			}
			if (audioOk) {
				audio_backend_flush(emu->audio);
				audio_backend_start(emu->audio);
			}
			prevAudioDriven = false;
			deadline = nowNanos();
			continue;
		}

		// Link cable: attach/detach on this thread (never from Dart's thread).
		linkService(emu);
#ifndef _WIN32
		netService(emu);      // network link attach/detach (v2.0 M2)
		if (atomic_load(&emu->runState) != RS_RUNNING) {
			continue; // a detach/stop landed
		}
#endif

		drainCommands(emu);

		emu->core->setKeys(emu->core, atomic_load(&emu->keys) & 0x3FF);
		int64_t frameStart = nowNanos();
		// Run one frame. When linked this steps the core in slices and may park
		// mid-frame to stay in lockstep with the partner. In rollback mode the engine
		// drives the core speculatively instead (M3a); stalls for the partner count as
		// wait, not compute.
		bool linkParked;
#if !defined(_WIN32) && defined(GBA_ROLLBACK_ENABLED)
		if (emu->rbEngine) {
			linkParked = runRollbackFrame(emu);
		} else
#endif
		{
			linkParked = runOneFrame(emu);
		}
		if (atomic_load(&emu->runState) != RS_RUNNING) {
			continue; // stop/pause/detach requested while slicing or parked
		}
		publishFrame(emu);
		// Rolling average of the actual compute time per frame (µs). If this
		// exceeds ~16700 the device is CPU-bound and can't hit full speed. Skip
		// frames where we parked for the link partner — that wall time is wait,
		// not compute, and would make the overlay read falsely high.
		if (!linkParked) {
			int computeUs = (int) ((nowNanos() - frameStart) / 1000);
			int prevUs = atomic_load(&emu->frameMicros);
			atomic_store(&emu->frameMicros, prevUs == 0 ? computeUs : (prevUs * 7 + computeUs) / 8);
		}
		atomic_store(&emu->frameCount, emu->core->frameCounter(emu->core));
		linkRateLog(emu); // M2 measurement: transfers/frame while linked
#ifndef _WIN32
		if (atomic_load(&emu->netAttached) && emu->netLink) {
			// Piggyback our frame on keep-alives too, for the §5a drift bound, and
			// our cycle for the §5 idle-gap grants (so the peer can keep advancing
			// between SIO bursts).
			GbaNetLinkSetFrame(emu->netLink, netRelFrame(emu));
			if (emu->netSio.p) {
				GbaNetLinkSetCycle(emu->netLink,
						(uint32_t) mTimingCurrentTime(&emu->netSio.p->p->timing));
			}
		}
#endif

		float speed = atomic_load(&emu->speed);
		bool unthrottled = atomic_load(&emu->unthrottled) != 0;
		// A muted (inactive) linked game runs clock-timed at 1.0x, never audio-paced.
		// Rollback also runs clock-timed: rbStep emulates several frames (speculate +
		// resim) per step, so the core audio buffer would overrun a 1.0x audio drain
		// and stall pacing. Confirmed-only audio emission is M3f; for now (and for the
		// null-audio desktop test) rollback discards audio and paces by the clock.
		bool audioDriven = audioOk && !unthrottled && speed == 1.0f &&
				!atomic_load(&emu->audioMuted) && !emu->rbEngine;

		if (audioDriven) {
			if (!prevAudioDriven) {
				// Returning to 1.0x: drop stale audio and refill cleanly.
				audio_backend_flush(emu->audio);
				mAudioBufferClear(&emu->resampleDest);
			}
			// Games can raise the GBA audio rate at runtime via SOUNDBIAS (e.g.
			// Pokémon FireRed switches to 65536 Hz at boot). If the resampler's
			// source rate is left at the power-on 32768 Hz it emits ~2x the
			// samples per frame, and audio-driven pacing then runs the whole
			// emulator at half speed. Keep the source rate in sync.
			unsigned nowRate = emu->core->audioSampleRate(emu->core);
			if (nowRate > 0 && nowRate != coreRate) {
				coreRate = nowRate;
				mAudioResamplerSetSource(&emu->resampler,
						emu->core->getAudioBuffer(emu->core), coreRate, true);
			}
			pumpAudio(emu);
		} else {
			// Fast-forward / unthrottled / no audio: discard audio (mute).
			mAudioBufferClear(emu->core->getAudioBuffer(emu->core));
			if (!unthrottled) {
				double mult = speed > 0.01f ? (double) speed : 1.0;
				deadline += (int64_t) (1000000000.0 / (FRAMES_PER_SECOND * mult));
				int64_t now = nowNanos();
				if (deadline < now) {
					deadline = now; // fell behind: resync, don't spiral
				} else {
					sleepUntil(deadline);
				}
			}
		}
		prevAudioDriven = audioDriven;
	}

	if (audioOk) {
		audio_backend_pause(emu->audio);
		audio_backend_close(emu->audio);
		mAudioResamplerDeinit(&emu->resampler);
		mAudioBufferDeinit(&emu->resampleDest);
		atomic_store(&emu->audioRate, 0);
	}
	return NULL;
}

// --- loading (stopped only; no emulation thread is alive) -------------------

static int loadRomInternal(GbaEmu* emu) {
	struct VFile* vf = VFileOpen(emu->romPath, O_RDONLY);
	if (!vf) {
		return GBA_ERR_IO;
	}
	if (!emu->core->loadROM(emu->core, vf)) {
		vf->close(vf);
		return GBA_ERR_IO;
	}
	emu->romLoaded = 1;
	struct mGameInfo info;
	memset(&info, 0, sizeof(info));
	emu->core->getGameInfo(emu->core, &info);
	memcpy(emu->title, info.title, sizeof(emu->title) - 1);
	emu->title[sizeof(emu->title) - 1] = '\0';
	return GBA_OK;
}

GbaEmu* gba_create(void) {
	pthread_once(&loggerOnce, installLogger);
	GbaEmu* emu = calloc(1, sizeof(*emu));
	if (!emu) {
		return NULL;
	}
	emu->core = GBACoreCreate();
	if (!emu->core || !emu->core->init(emu->core)) {
		free(emu);
		return NULL;
	}
	mCoreInitConfig(emu->core, NULL);
	emu->core->setAudioBufferSize(emu->core, AUDIO_BUFFER_FRAMES);
	emu->audio = audio_backend_create();

	emu->bufFront = 0;
	emu->bufReady = 1;
	emu->bufBack = 2;
	atomic_store(&emu->runState, RS_STOPPED);
	atomic_store(&emu->speed, 1.0f);
	pthread_mutex_init(&emu->stateMtx, NULL);
	pthread_cond_init(&emu->stateCv, NULL);
	pthread_mutex_init(&emu->videoMtx, NULL);
	pthread_mutex_init(&emu->queueMtx, NULL);
	pthread_mutex_init(&emu->linkMtx, NULL);
	pthread_cond_init(&emu->linkCv, NULL);
	atomic_store(&emu->linkPlayerId, -1);
	return emu;
}

int gba_load_rom(GbaEmu* emu, const char* rom_path) {
	if (!emu || !rom_path) {
		return GBA_ERR_ARG;
	}
	if (atomic_load(&emu->runState) != RS_STOPPED) {
		return GBA_ERR_BADSTATE;
	}
	if (emu->romLoaded) {
		emu->core->unloadROM(emu->core);
		emu->romLoaded = 0;
	}
	free(emu->romPath);
	emu->romPath = dupStr(rom_path);
	return loadRomInternal(emu);
}

int gba_load_save(GbaEmu* emu, const char* save_path) {
	if (!emu || !save_path) {
		return GBA_ERR_ARG;
	}
	if (atomic_load(&emu->runState) != RS_STOPPED || !emu->romLoaded) {
		return GBA_ERR_BADSTATE;
	}
	struct VFile* vf = VFileOpen(save_path, O_CREAT | O_RDWR);
	if (!vf) {
		return GBA_ERR_IO;
	}
	if (!emu->core->loadSave(emu->core, vf)) {
		vf->close(vf);
		return GBA_ERR_IO;
	}
	free(emu->savePath);
	emu->savePath = dupStr(save_path);
	return GBA_OK;
}

int gba_load_bios(GbaEmu* emu, const char* bios_path) {
	if (!emu || !bios_path) {
		return GBA_ERR_ARG;
	}
	if (atomic_load(&emu->runState) != RS_STOPPED) {
		return GBA_ERR_BADSTATE;
	}
	struct VFile* vf = VFileOpen(bios_path, O_RDONLY);
	if (!vf) {
		return GBA_ERR_IO;
	}
	if (!emu->core->loadBIOS(emu->core, vf, 0)) {
		vf->close(vf);
		return GBA_ERR_IO;
	}
	free(emu->biosPath);
	emu->biosPath = dupStr(bios_path);
	return GBA_OK;
}

int gba_start(GbaEmu* emu) {
	if (!emu) {
		return GBA_ERR_ARG;
	}
	if (atomic_load(&emu->runState) != RS_STOPPED || emu->haveThread) {
		return GBA_ERR_BADSTATE;
	}
	if (!emu->romLoaded) {
		return GBA_ERR_BADSTATE;
	}
	atomic_store(&emu->runState, RS_RUNNING);
	if (pthread_create(&emu->thread, NULL, emuThreadMain, emu) != 0) {
		atomic_store(&emu->runState, RS_STOPPED);
		return GBA_ERR_IO;
	}
	emu->haveThread = true;
	return GBA_OK;
}

int gba_pause(GbaEmu* emu) {
	if (!emu) {
		return GBA_ERR_ARG;
	}
	if (atomic_load(&emu->runState) != RS_RUNNING) {
		return GBA_ERR_BADSTATE;
	}
	pthread_mutex_lock(&emu->stateMtx);
	atomic_store(&emu->runState, RS_PAUSED);
	pthread_cond_broadcast(&emu->stateCv);
	pthread_mutex_unlock(&emu->stateMtx);
	return GBA_OK;
}

int gba_resume(GbaEmu* emu) {
	if (!emu) {
		return GBA_ERR_ARG;
	}
	if (atomic_load(&emu->runState) != RS_PAUSED) {
		return GBA_ERR_BADSTATE;
	}
	pthread_mutex_lock(&emu->stateMtx);
	atomic_store(&emu->runState, RS_RUNNING);
	pthread_cond_broadcast(&emu->stateCv);
	pthread_mutex_unlock(&emu->stateMtx);
	return GBA_OK;
}

int gba_stop(GbaEmu* emu) {
	if (!emu) {
		return GBA_ERR_ARG;
	}
	if (!emu->haveThread) {
		return GBA_OK;
	}
	pthread_mutex_lock(&emu->stateMtx);
	atomic_store(&emu->runState, RS_STOPPING);
	pthread_cond_broadcast(&emu->stateCv);
	pthread_mutex_unlock(&emu->stateMtx);
	pthread_join(emu->thread, NULL);
	emu->haveThread = false;

	drainCommands(emu);              // flush any queued save states
	if (emu->romLoaded) {
		emu->core->unloadROM(emu->core); // flushes the battery save
		emu->romLoaded = 0;
	}
	atomic_store(&emu->runState, RS_STOPPED);
	return GBA_OK;
}

void gba_destroy(GbaEmu* emu) {
	if (!emu) {
		return;
	}
	gba_stop(emu);
	// Safety net if gba_link_destroy wasn't called: the thread is joined now, so
	// drop the SIO driver on this thread before the core is torn down. (The
	// coordinator belongs to GbaLink; callers must still free that themselves.)
	if (emu->linkCoord) {
		emu->core->setPeripheral(emu->core, mPERIPH_GBA_LINK_PORT, NULL);
		GBASIOLockstepCoordinatorDetach(emu->linkCoord, &emu->linkDriver);
		emu->linkCoord = NULL;
	}
	// Drop any commands left unprocessed (e.g. never started).
	Command c;
	while (popCommand(emu, &c)) {
		free(c.path);
	}
	if (emu->audio) {
		audio_backend_destroy(emu->audio);
	}
	if (emu->core) {
		mCoreConfigDeinit(&emu->core->config);
		emu->core->deinit(emu->core);
	}
	pthread_mutex_destroy(&emu->stateMtx);
	pthread_cond_destroy(&emu->stateCv);
	pthread_mutex_destroy(&emu->videoMtx);
	pthread_mutex_destroy(&emu->queueMtx);
	pthread_mutex_destroy(&emu->linkMtx);
	pthread_cond_destroy(&emu->linkCv);
	free(emu->romPath);
	free(emu->savePath);
	free(emu->biosPath);
	free(emu);
}

// The real output size of an IPS patch: the ROM size, grown to the end of the
// furthest-reaching record. (mGBA's _IPSOutputSize only returns the 16MiB cap,
// since IPS doesn't encode the size, so we compute it to write a tight file.)
static size_t ipsOutputSize(struct VFile* vf, size_t inSize) {
	size_t out = inSize;
	if (vf->seek(vf, 5, SEEK_SET) != 5) { // skip "PATCH"
		return out;
	}
	for (;;) {
		uint8_t ob[3];
		if (vf->read(vf, ob, 3) != 3) {
			break;
		}
		if (ob[0] == 'E' && ob[1] == 'O' && ob[2] == 'F') {
			break;
		}
		uint32_t offset = ((uint32_t) ob[0] << 16) | ((uint32_t) ob[1] << 8) | ob[2];
		uint8_t sb[2];
		if (vf->read(vf, sb, 2) != 2) {
			break;
		}
		uint32_t size = ((uint32_t) sb[0] << 8) | sb[1];
		uint32_t end;
		if (size == 0) { // RLE: 2-byte run length + 1 value byte
			uint8_t rb[2];
			if (vf->read(vf, rb, 2) != 2 || vf->seek(vf, 1, SEEK_CUR) < 0) {
				break;
			}
			end = offset + (((uint32_t) rb[0] << 8) | rb[1]);
		} else {
			if (vf->seek(vf, size, SEEK_CUR) < 0) {
				break;
			}
			end = offset + size;
		}
		if (end > out) {
			out = end;
		}
	}
	return out;
}

int gba_apply_patch(const char* rom_path, const char* patch_path, const char* out_path) {
	if (!rom_path || !patch_path || !out_path) {
		return GBA_ERR_ARG;
	}
	struct VFile* romVf = VFileOpen(rom_path, O_RDONLY);
	if (!romVf) {
		return GBA_ERR_IO;
	}
	struct VFile* patchVf = VFileOpen(patch_path, O_RDONLY);
	if (!patchVf) {
		romVf->close(romVf);
		return GBA_ERR_IO;
	}

	// Detect the format from the magic. IPS has no checksums; UPS/BPS carry a
	// 12-byte footer of (source, target, patch) CRC32s, letting us reject a
	// wrong base ROM. (mGBA verifies BPS's source CRC itself but not UPS's, so
	// we check it here for both and keep the error distinct for the UI.)
	char magic[5] = { 0 };
	ssize_t magicRead = patchVf->read(patchVf, magic, 5);
	bool isIps = magicRead == 5 && memcmp(magic, "PATCH", 5) == 0;
	bool checksummed = magicRead >= 4 &&
			(memcmp(magic, "UPS1", 4) == 0 || memcmp(magic, "BPS1", 4) == 0);

	int result = GBA_ERR_IO;
	void* in = NULL;
	void* out = NULL;
	struct Patch patch;
	// loadPatch keeps reading from patchVf during applyPatch, so patchVf must
	// stay open until after we've applied it.
	if (loadPatch(patchVf, &patch)) {
		ssize_t inSize = romVf->size(romVf);
		// UPS/BPS encode their true output size; IPS does not (we compute it).
		size_t outSize = inSize <= 0 ? 0
				: isIps ? ipsOutputSize(patchVf, (size_t) inSize)
						: patch.outputSize(&patch, (size_t) inSize);
		// Read the source/target checksums from the footer (UPS/BPS).
		uint32_t wantInCrc = 0, wantOutCrc = 0;
		bool footerOk = !checksummed ||
				(patchVf->seek(patchVf, -12, SEEK_END) >= 0 &&
				 patchVf->read(patchVf, &wantInCrc, 4) == 4 &&
				 patchVf->read(patchVf, &wantOutCrc, 4) == 4);
		if (outSize > 0 && footerOk) {
			in = malloc((size_t) inSize);
			out = calloc(1, outSize); // zero any grown region the patch leaves as a gap
			if (in && out && romVf->read(romVf, in, (size_t) inSize) == inSize) {
				if (checksummed && doCrc32(in, (size_t) inSize) != wantInCrc) {
					result = GBA_ERR_PATCH_MISMATCH; // wrong base ROM
				} else if (!patch.applyPatch(&patch, in, (size_t) inSize, out, outSize)) {
					result = GBA_ERR_IO; // invalid / corrupt patch
				} else if (checksummed && doCrc32(out, outSize) != wantOutCrc) {
					result = GBA_ERR_PATCH_MISMATCH; // result isn't the expected ROM
				} else {
					struct VFile* outVf = VFileOpen(out_path, O_CREAT | O_TRUNC | O_RDWR);
					if (outVf) {
						if (outVf->write(outVf, out, outSize) == (ssize_t) outSize) {
							result = GBA_OK;
						}
						outVf->close(outVf);
					}
				}
			}
		}
	}
	free(in);
	free(out);
	patchVf->close(patchVf);
	romVf->close(romVf);
	return result;
}

void gba_set_keys(GbaEmu* emu, uint32_t keys) {
	if (emu) {
		atomic_store(&emu->keys, keys & 0x3FF);
	}
}

int gba_set_speed(GbaEmu* emu, float multiplier) {
	if (!emu || multiplier < 0.0f) {
		return GBA_ERR_ARG;
	}
	atomic_store(&emu->speed, multiplier);
	return GBA_OK;
}

int gba_set_unthrottled(GbaEmu* emu, int on) {
	if (!emu) {
		return GBA_ERR_ARG;
	}
	atomic_store(&emu->unthrottled, on ? 1 : 0);
	return GBA_OK;
}

int gba_request(GbaEmu* emu, int cmd, const char* path, uint32_t id) {
	if (!emu) {
		return GBA_ERR_ARG;
	}
	pthread_mutex_lock(&emu->queueMtx);
	if (emu->cmdCount >= CMD_CAPACITY) {
		pthread_mutex_unlock(&emu->queueMtx);
		return GBA_ERR_QUEUE;
	}
	int tail = (emu->cmdHead + emu->cmdCount) % CMD_CAPACITY;
	emu->cmdQ[tail].cmd = cmd;
	emu->cmdQ[tail].path = dupStr(path);
	emu->cmdQ[tail].id = id;
	emu->cmdCount++;
	pthread_mutex_unlock(&emu->queueMtx);
	return GBA_OK;
}

int gba_poll_event(GbaEmu* emu, GbaEvent* out) {
	if (!emu || !out) {
		return 0;
	}
	pthread_mutex_lock(&emu->queueMtx);
	int got = 0;
	if (emu->evtCount > 0) {
		*out = emu->evtQ[emu->evtHead];
		emu->evtHead = (emu->evtHead + 1) % EVT_CAPACITY;
		emu->evtCount--;
		got = 1;
	}
	pthread_mutex_unlock(&emu->queueMtx);
	return got;
}

const uint32_t* gba_acquire_frame(GbaEmu* emu, uint32_t* seq) {
	if (!emu) {
		return NULL;
	}
	pthread_mutex_lock(&emu->videoMtx);
	if (emu->bufHasNew) {
		int tmp = emu->bufFront;
		emu->bufFront = emu->bufReady;
		emu->bufReady = tmp;
		emu->bufHasNew = false;
	}
	uint32_t s = emu->bufSeq;
	int front = emu->bufFront;
	pthread_mutex_unlock(&emu->videoMtx);
	if (seq) {
		*seq = s;
	}
	return (const uint32_t*) emu->video[front];
}

const char* gba_game_title(GbaEmu* emu) {
	return emu ? emu->title : "";
}

uint32_t gba_frame_count(GbaEmu* emu) {
	return emu ? atomic_load(&emu->frameCount) : 0;
}

int gba_audio_sample_rate(GbaEmu* emu) {
	return emu ? atomic_load(&emu->audioRate) : 0;
}

int gba_audio_fill(GbaEmu* emu) {
	return emu ? (int) audio_backend_fill(emu->audio) : 0;
}

int gba_audio_ring_frames(GbaEmu* emu) {
	return emu ? (int) audio_backend_capacity(emu->audio) : 0;
}

int gba_audio_underruns(GbaEmu* emu) {
	return emu ? (int) audio_backend_underruns(emu->audio) : 0;
}

int gba_frame_micros(GbaEmu* emu) {
	return emu ? atomic_load(&emu->frameMicros) : 0;
}

// --- cartridge hardware (M3): Dart writes, the emu thread reads --------------

void gba_set_tilt(GbaEmu* emu, int x, int y) {
	if (!emu) return;
	atomic_store(&emu->tiltX, x);
	atomic_store(&emu->tiltY, y);
}

void gba_set_gyro(GbaEmu* emu, int z) {
	if (emu) atomic_store(&emu->gyroZ, z);
}

void gba_set_luminance(GbaEmu* emu, int lux) {
	if (emu) atomic_store(&emu->luminance, lux);
}

void gba_set_rtc_override(GbaEmu* emu, int64_t unix_time) {
	if (emu) atomic_store(&emu->rtcOverride, unix_time);
}

int gba_rumble_amplitude(GbaEmu* emu) {
	return emu ? atomic_load(&emu->rumbleAmplitude) : 0;
}

int gba_override_hw(const char* game_code) {
	return overrideHwForCode(game_code);
}

// --- link cable (v2.0 M1): Dart requests, the emu threads attach/detach -------

static void linkRequestAttach(GbaEmu* e, struct GBASIOLockstepCoordinator* coord, int reqId) {
	e->linkCoord = coord;
	e->linkRequestedId = reqId;
	atomic_store(&e->linkPlayerId, -1);
	atomic_store(&e->linkAttached, 0);
	atomic_store(&e->linkAsleep, 0);
	atomic_store(&e->audioMuted, 0);
	atomic_store(&e->linkOp, 1); // release: the emu thread picks this up next loop
}

GbaLink* gba_link_local_create(GbaEmu* a, GbaEmu* b) {
	if (!a || !b || a == b) {
		return NULL;
	}
	if (atomic_load(&a->runState) != RS_RUNNING || atomic_load(&b->runState) != RS_RUNNING) {
		return NULL;
	}
	GbaLink* link = calloc(1, sizeof(*link));
	if (!link) {
		return NULL;
	}
	GBASIOLockstepCoordinatorInit(&link->coord);
	link->a = a;
	link->b = b;
	linkRequestAttach(a, &link->coord, 0); // player 0 = clock owner
	linkRequestAttach(b, &link->coord, 1);
	return link;
}

// Ask an emu thread to detach, waking it if it's parked for its partner.
static void linkRequestDetach(GbaEmu* e) {
	atomic_store(&e->linkOp, 2);
	pthread_mutex_lock(&e->linkMtx);
	atomic_store(&e->linkAsleep, 0);
	pthread_cond_signal(&e->linkCv);
	pthread_mutex_unlock(&e->linkMtx);
}

// Wait (bounded) until an emu thread has finished detaching, so freeing the
// shared coordinator is safe. Doesn't hang if the emu's thread isn't running.
static void linkWaitDetached(GbaEmu* e) {
	for (int i = 0; i < 400; ++i) { // up to ~2s
		if (!atomic_load(&e->linkAttached) || atomic_load(&e->runState) != RS_RUNNING) {
			return;
		}
		struct timespec ts = { 0, 5 * 1000000L };
		nanosleep(&ts, NULL);
	}
}

void gba_link_destroy(GbaLink* link) {
	if (!link) {
		return;
	}
	linkRequestDetach(link->a);
	linkRequestDetach(link->b);
	linkWaitDetached(link->a);
	linkWaitDetached(link->b);
	GBASIOLockstepCoordinatorDeinit(&link->coord);
	free(link);
}

int gba_link_players(GbaLink* link) {
	return link ? (int) GBASIOLockstepCoordinatorAttached(&link->coord) : 0;
}

int gba_link_player_id(GbaEmu* emu) {
	return emu ? atomic_load(&emu->linkPlayerId) : -1;
}

int gba_link_waiting(GbaEmu* emu) {
	return emu ? atomic_load(&emu->linkParked) : 0;
}

// Fixed-delay link spike (spike/delay-link): set the input-delay depth in transfers
// for this core. Both linked cores should use the SAME value. 0 = off (shipped
// behaviour). Takes effect from the next transfer; the buffer is reset at link attach.
void gba_link_set_delay(GbaEmu* emu, int transfers) {
	if (emu) {
		int d = transfers < 0 ? 0 : (transfers >= (int) LINK_DELAY_RING ? (int) LINK_DELAY_RING - 1 : transfers);
		atomic_store(&emu->linkDelayD, d);
	}
}
int gba_link_delay(GbaEmu* emu) { return emu ? atomic_load(&emu->linkDelayD) : 0; }

void gba_set_audio_muted(GbaEmu* emu, int muted) {
	if (emu) {
		atomic_store(&emu->audioMuted, muted ? 1 : 0);
	}
}

// --- network link (v2.0 M2) -------------------------------------------------
#ifndef _WIN32
int gba_link_net_create(GbaEmu* emu, int is_host, const char* host, int port) {
	if (!emu) {
		return GBA_ERR_ARG;
	}
	if (atomic_load(&emu->runState) != RS_RUNNING || emu->netLink) {
		return GBA_ERR_BADSTATE;
	}
	emu->netRole = is_host ? 0 : 1;
	emu->netSeq = 0;
	atomic_store(&emu->netXfers, 0);
	emu->netRecvData = 0xFFFFFFFF;
	emu->netSendLatched = 0xFFFFFFFF;
	emu->netOffsetSet = false;
	emu->netCycleOffset = 0;
	emu->netPendingSeq = 0;
	netDriverInit(emu);
	emu->netLink = GbaNetLinkStart(is_host ? GBA_NET_HOST : GBA_NET_GUEST,
			host, port, GBA_NET_APP_VERSION, emu->title);
	if (!emu->netLink) {
		return GBA_ERR_IO;
	}
	atomic_store(&emu->netAttached, 0);
	atomic_store(&emu->netOp, 1); // the emu thread attaches next loop
	return GBA_OK;
}

void gba_link_net_destroy(GbaEmu* emu) {
	if (!emu || !emu->netLink) {
		return;
	}
	atomic_store(&emu->netOp, 2);       // ask the emu thread to detach
	GbaNetLinkAbortWaits(emu->netLink); // unblock a host parked in start()
	for (int i = 0; i < 400; ++i) {     // up to ~2s for the detach to land
		if (!atomic_load(&emu->netAttached) || atomic_load(&emu->runState) != RS_RUNNING) {
			break;
		}
		struct timespec ts = { 0, 5 * 1000000L };
		nanosleep(&ts, NULL);
	}
	GbaNetLinkStop(emu->netLink); // BYE + join the network thread, then free
	emu->netLink = NULL;
	atomic_store(&emu->linkPlayerId, -1);
}

int gba_link_net_state(GbaEmu* emu) {
	return (emu && emu->netLink) ? (int) GbaNetLinkState(emu->netLink) : -1;
}
int gba_link_net_rtt(GbaEmu* emu) {
	return (emu && emu->netLink) ? GbaNetLinkRttMs(emu->netLink) : -1;
}
const char* gba_link_net_partner(GbaEmu* emu) {
	return (emu && emu->netLink) ? GbaNetLinkPartner(emu->netLink) : "";
}
void gba_link_net_ping_start(GbaEmu* emu) {
	if (emu && emu->netLink) {
		GbaNetLinkPingStart(emu->netLink);
	}
}
int gba_link_net_rtt_pct(GbaEmu* emu, int pct_x100) {
	return (emu && emu->netLink) ? GbaNetLinkRttPct(emu->netLink, pct_x100) : -1;
}
int gba_link_net_ping_count(GbaEmu* emu) {
	return (emu && emu->netLink) ? (int) GbaNetLinkPingCount(emu->netLink) : 0;
}
uint32_t gba_link_net_transfers(GbaEmu* emu) {
	return (emu && emu->netLink) ? atomic_load(&emu->netXfers) : 0;
}
int gba_link_net_took_reset(GbaEmu* emu) {
	return emu ? atomic_exchange(&emu->netNeedsTeardown, 0) : 0;
}
#else // _WIN32: no POSIX sockets, so the network link is unavailable here.
int gba_link_net_create(GbaEmu* emu, int is_host, const char* host, int port) {
	(void) emu; (void) is_host; (void) host; (void) port;
	return GBA_ERR_BADSTATE;
}
void gba_link_net_destroy(GbaEmu* emu) { (void) emu; }
int gba_link_net_state(GbaEmu* emu) { (void) emu; return -1; }
int gba_link_net_rtt(GbaEmu* emu) { (void) emu; return -1; }
const char* gba_link_net_partner(GbaEmu* emu) { (void) emu; return ""; }
void gba_link_net_ping_start(GbaEmu* emu) { (void) emu; }
int gba_link_net_rtt_pct(GbaEmu* emu, int pct_x100) { (void) emu; (void) pct_x100; return -1; }
int gba_link_net_ping_count(GbaEmu* emu) { (void) emu; return 0; }
uint32_t gba_link_net_transfers(GbaEmu* emu) { (void) emu; return 0; }
int gba_link_net_took_reset(GbaEmu* emu) { (void) emu; return 0; }
#endif

// v2.1 M3a: toggle rollback netcode for the active link. SHELVED (v2.1): the
// speculative run path is compiled in only under GBA_ROLLBACK_ENABLED (debug/test
// builds). In release builds this is a hard no-op — the flag can never be set, so
// the link always uses the shipped v2.0 synchronous driver. Even under the test
// build, enabling the flag only matters because netService can then create an
// engine; with the path compiled out, setting it has no effect.
void gba_link_net_set_rollback(GbaEmu* emu, int on) {
#ifdef GBA_ROLLBACK_ENABLED
	if (emu) {
		atomic_store(&emu->netRollback, on ? 1 : 0);
	}
#else
	(void) emu;
	(void) on; // rollback compiled out of release builds (v2.1 shelved)
#endif
}
int gba_link_net_rollback_active(GbaEmu* emu) {
	return emu ? atomic_load(&emu->netRollback) : 0;
}
// Count of exchanged-hash mismatches (desyncs) detected this rollback session; 0 is
// healthy. The strict link ROM's red latch is the other, independent oracle.
int gba_link_net_rollback_desyncs(GbaEmu* emu) {
	return emu ? (int) atomic_load(&emu->rbDesyncs) : 0;
}
// Current link mode for the speed chip: 0 = rollback (full speed), 1 = synchronous
// fallback. -1 if no rollback session.
int gba_link_net_rollback_mode(GbaEmu* emu) {
	if (!emu || !emu->rbEngine) return -1;
	return atomic_load(&emu->rbSyncMode);
}
// Test/debug overrides: force the fallback mode (-1 auto, 0 rollback, 1 sync) and
// force mispredictions (induce a bad window to exercise the controller).
void gba_link_net_rollback_force_mode(GbaEmu* emu, int mode) {
	if (emu) atomic_store(&emu->rbForceMode, mode);
}
void gba_link_net_rollback_test_mispredict(GbaEmu* emu, int pct) {
	if (emu) atomic_store(&emu->rbMispredictPct, pct < 0 ? 0 : (pct > 100 ? 100 : pct));
}
void gba_link_net_rollback_force_wrong(GbaEmu* emu, int on) {
	if (emu) atomic_store(&emu->rbForceWrong, on ? 1 : 0);
}

// v2.1 study trace control (platform-agnostic: only touches emu flags; the host's
// netDrvStart does the actual recording, which is compiled out on Windows).
void gba_link_net_trace_start(GbaEmu* emu, const char* path) {
	if (!emu || !path) {
		return;
	}
	snprintf(emu->netTracePath, sizeof(emu->netTracePath), "%s", path);
	atomic_store(&emu->netTraceOn, 1); // after the path, so the emu thread sees both
}
void gba_link_net_trace_stop(GbaEmu* emu) {
	if (emu) {
		atomic_store(&emu->netTraceOn, 0);
	}
}
uint32_t gba_link_net_trace_count(GbaEmu* emu) {
	return emu ? atomic_load(&emu->netTraceCount) : 0;
}

// v2.1 rollback probe results (filled by GBA_CMD_ROLLBACK_PROBE).
int gba_rollback_probe_bytes(GbaEmu* emu) { return emu ? atomic_load(&emu->probeSnapBytes) : 0; }
int gba_rollback_probe_snap_us(GbaEmu* emu) { return emu ? atomic_load(&emu->probeSnapUs) : 0; }
int gba_rollback_probe_frame_us(GbaEmu* emu) { return emu ? atomic_load(&emu->probeFrameUs) : 0; }
