// gba_bridge.c — implementation of gba_bridge.h on top of mGBA's mCore API.

#include "gba_bridge.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __ANDROID__
#include <android/log.h>
#endif

#include <mgba/core/core.h>
#include <mgba/core/log.h>
#include <mgba/core/serialize.h>
#include <mgba/gba/core.h>
#include <mgba-util/audio-buffer.h>
#include <mgba-util/vfs.h>

#define PIXEL_COUNT (GBA_SCREEN_WIDTH * GBA_SCREEN_HEIGHT)
#define AUDIO_BUFFER_FRAMES 2048

struct GbaEmu {
	struct mCore* core;
	mColor video[PIXEL_COUNT];
	char title[17];
	int romLoaded;
};

// mGBA logs to stdout by default. Keep real errors only, and send them to
// logcat on Android so they show up next to the app's other logs.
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

GbaEmu* gba_create(void) {
	mLogSetDefaultLogger(&bridgeLogger);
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
	emu->core->setVideoBuffer(emu->core, emu->video, GBA_SCREEN_WIDTH);
	emu->core->setAudioBufferSize(emu->core, AUDIO_BUFFER_FRAMES);
	return emu;
}

void gba_destroy(GbaEmu* emu) {
	if (!emu) {
		return;
	}
	if (emu->core) {
		if (emu->romLoaded) {
			emu->core->unloadROM(emu->core);
		}
		mCoreConfigDeinit(&emu->core->config);
		emu->core->deinit(emu->core);
	}
	free(emu);
}

int gba_load_rom(GbaEmu* emu, const char* rom_path) {
	if (!emu || !rom_path) {
		return 0;
	}
	if (emu->romLoaded) {
		emu->core->unloadROM(emu->core);
		emu->romLoaded = 0;
	}
	struct VFile* vf = VFileOpen(rom_path, O_RDONLY);
	if (!vf) {
		return 0;
	}
	// The core takes ownership of vf on success and closes it on unloadROM().
	if (!emu->core->loadROM(emu->core, vf)) {
		vf->close(vf);
		return 0;
	}
	emu->romLoaded = 1;

	struct mGameInfo info;
	memset(&info, 0, sizeof(info));
	emu->core->getGameInfo(emu->core, &info);
	memcpy(emu->title, info.title, sizeof(emu->title) - 1);
	emu->title[sizeof(emu->title) - 1] = '\0';
	return 1;
}

int gba_load_save(GbaEmu* emu, const char* save_path) {
	if (!emu || !emu->romLoaded || !save_path) {
		return 0;
	}
	struct VFile* vf = VFileOpen(save_path, O_CREAT | O_RDWR);
	if (!vf) {
		return 0;
	}
	// The core keeps vf open and writes battery data to it as the game saves.
	if (!emu->core->loadSave(emu->core, vf)) {
		vf->close(vf);
		return 0;
	}
	return 1;
}

int gba_load_bios(GbaEmu* emu, const char* bios_path) {
	if (!emu || !bios_path) {
		return 0;
	}
	struct VFile* vf = VFileOpen(bios_path, O_RDONLY);
	if (!vf) {
		return 0;
	}
	if (!emu->core->loadBIOS(emu->core, vf, 0)) {
		vf->close(vf);
		return 0;
	}
	return 1;
}

void gba_reset(GbaEmu* emu) {
	if (emu && emu->romLoaded) {
		emu->core->reset(emu->core);
	}
}

void gba_run_frame(GbaEmu* emu) {
	if (!emu || !emu->romLoaded) {
		return;
	}
	emu->core->runFrame(emu->core);
	// mGBA leaves the alpha byte unset; Flutter expects opaque RGBA8888.
	for (size_t i = 0; i < PIXEL_COUNT; ++i) {
		emu->video[i] |= 0xFF000000u;
	}
}

const uint32_t* gba_framebuffer(GbaEmu* emu) {
	return emu ? (const uint32_t*) emu->video : NULL;
}

void gba_set_keys(GbaEmu* emu, uint32_t keys) {
	if (emu) {
		emu->core->setKeys(emu->core, keys & 0x3FF);
	}
}

int gba_audio_sample_rate(GbaEmu* emu) {
	return emu ? (int) emu->core->audioSampleRate(emu->core) : 0;
}

size_t gba_read_audio(GbaEmu* emu, int16_t* out, size_t max_frames) {
	if (!emu || !out || !max_frames) {
		return 0;
	}
	struct mAudioBuffer* buffer = emu->core->getAudioBuffer(emu->core);
	if (!buffer) {
		return 0;
	}
	return mAudioBufferRead(buffer, out, max_frames);
}

int gba_save_state(GbaEmu* emu, const char* path) {
	if (!emu || !emu->romLoaded || !path) {
		return 0;
	}
	struct VFile* vf = VFileOpen(path, O_CREAT | O_TRUNC | O_RDWR);
	if (!vf) {
		return 0;
	}
	bool ok = mCoreSaveStateNamed(emu->core, vf, SAVESTATE_SAVEDATA | SAVESTATE_RTC | SAVESTATE_METADATA);
	vf->close(vf);
	return ok ? 1 : 0;
}

int gba_load_state(GbaEmu* emu, const char* path) {
	if (!emu || !emu->romLoaded || !path) {
		return 0;
	}
	struct VFile* vf = VFileOpen(path, O_RDONLY);
	if (!vf) {
		return 0;
	}
	bool ok = mCoreLoadStateNamed(emu->core, vf, SAVESTATE_RTC);
	vf->close(vf);
	return ok ? 1 : 0;
}

const char* gba_game_title(GbaEmu* emu) {
	return emu ? emu->title : "";
}

uint32_t gba_frame_count(GbaEmu* emu) {
	return emu ? emu->core->frameCounter(emu->core) : 0;
}
