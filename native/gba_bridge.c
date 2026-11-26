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
#include <mgba/internal/gba/sio/lockstep.h> // GBASIOLockstep* (link cable)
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
};

// Recover the GbaEmu that embeds a peripheral source from the source pointer.
#define EMU_FROM(ptr, member) \
	((struct GbaEmu*) ((char*) (ptr) - offsetof(struct GbaEmu, member)))

// Re-attaches the cartridge peripheral sources (defined below); called after
// every core reset, including the in-game RESET command handled above it.
static void attachPeripherals(struct GbaEmu* emu);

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
			ok = mCoreLoadStateNamed(emu->core, vf, SAVESTATE_RTC) ? 1 : 0;
			vf->close(vf);
		}
		break;
	}
	case GBA_CMD_RESET:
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

static void countFinishMulti(struct GBASIODriver* d, uint16_t data[4]) {
	atomic_fetch_add(&EMU_FROM(d, linkDriver)->linkXfersMulti, 1);
	origFinishMulti(d, data);
}
static uint8_t countFinishN8(struct GBASIODriver* d) {
	atomic_fetch_add(&EMU_FROM(d, linkDriver)->linkXfersNormal, 1);
	return origFinishN8(d);
}
static uint32_t countFinishN32(struct GBASIODriver* d) {
	atomic_fetch_add(&EMU_FROM(d, linkDriver)->linkXfersNormal, 1);
	return origFinishN32(d);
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

// Runs exactly one video frame. When linked, drives the core one runLoop slice
// at a time instead of a whole runFrame, so mGBA's SIO lockstep can pause this
// core MID-frame: each time it puts us to sleep we park until the partner wakes
// us. This is what keeps the two cores in cycle-lockstep (mGBA's own threaded
// frontend does the same — it steps core->runLoop and checks for a pause after
// every slice). Returns true if we parked at least once (so the caller resyncs
// its pacing clock).
static bool runOneFrame(GbaEmu* emu) {
	if (!atomic_load(&emu->linkAttached)) {
		emu->core->runFrame(emu->core);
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

		drainCommands(emu);

		emu->core->setKeys(emu->core, atomic_load(&emu->keys) & 0x3FF);
		int64_t frameStart = nowNanos();
		// Run one frame. When linked this steps the core in slices and may park
		// mid-frame to stay in lockstep with the partner.
		bool linkParked = runOneFrame(emu);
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

		float speed = atomic_load(&emu->speed);
		bool unthrottled = atomic_load(&emu->unthrottled) != 0;
		// A muted (inactive) linked game runs clock-timed at 1.0x, never audio-paced.
		bool audioDriven = audioOk && !unthrottled && speed == 1.0f &&
				!atomic_load(&emu->audioMuted);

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

void gba_set_audio_muted(GbaEmu* emu, int muted) {
	if (emu) {
		atomic_store(&emu->audioMuted, muted ? 1 : 0);
	}
}
