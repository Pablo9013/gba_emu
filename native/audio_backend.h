// audio_backend.h — platform audio output behind a plain-C interface.
//
// The emulation thread is the producer: it pushes resampled interleaved int16
// frames with audio_backend_write(), pacing itself with audio_backend_wait_space()
// so emulation speed follows audio consumption at 1.0x. The consumer is the
// platform's audio callback (Oboe on Android) or a virtual real-time consumer
// (the null backend used on desktop and in tests).
//
// Exactly one implementation is compiled per platform (see native/CMakeLists.txt):
//   - audio_android.cpp (Oboe)       on Android
//   - audio_null.c (silent, virtual) everywhere else
// Keeping this a C interface means the emulation core never sees C++ or Oboe,
// so iOS can add audio_ios.mm (AVAudioEngine) later without touching it.

#ifndef AUDIO_BACKEND_H
#define AUDIO_BACKEND_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AudioBackend AudioBackend;

AudioBackend* audio_backend_create(void);
void audio_backend_destroy(AudioBackend* ab);

// Open the output device. `preferred_rate` is a hint (0 = let the device pick).
// Returns the actual sample rate in Hz, or <= 0 on failure — in which case the
// caller runs clock-timed and silent (not a fatal error).
int audio_backend_open(AudioBackend* ab, int preferred_rate, unsigned channels);
void audio_backend_close(AudioBackend* ab);

// Begin / stop pulling audio. Pause stops the underlying stream (Oboe) so no
// power is wasted in the background.
int audio_backend_start(AudioBackend* ab);
void audio_backend_pause(AudioBackend* ab);

// The rate audio_backend_open() settled on (0 if not open).
int audio_backend_rate(const AudioBackend* ab);

// Producer side (emulation thread).
size_t audio_backend_capacity(AudioBackend* ab);             // ring size in frames
size_t audio_backend_write(AudioBackend* ab, const int16_t* frames, size_t count);
size_t audio_backend_wait_space(AudioBackend* ab, size_t min_free, int timeout_ms);
void audio_backend_flush(AudioBackend* ab);                  // drop queued audio

// Stats for the on-screen performance overlay.
size_t audio_backend_fill(AudioBackend* ab);                 // frames currently queued
unsigned audio_backend_underruns(AudioBackend* ab);          // cumulative underrun count

#ifdef __cplusplus
}
#endif

#endif
