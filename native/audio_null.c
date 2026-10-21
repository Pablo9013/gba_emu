// audio_null.c — silent audio backend for desktop builds and the smoke test.
//
// It behaves like a real device for timing purposes: while started, a consumer
// thread drains the ring at the chosen sample rate in real time, so the
// emulation thread's audio_backend_wait_space() pacing path is exercised exactly
// as it would be on a device — important for the ASan/TSan tests. No sound is
// produced; the drained samples are discarded.

#include "audio_backend.h"
#include "pcm_ring.h"

#include <pthread.h>
#include <stdatomic.h>
#include <time.h>

#define NULL_DEFAULT_RATE 48000
#define RING_FRAMES 8192 // generous; ~170 ms at 48 kHz

struct AudioBackend {
	PcmRing ring;
	int rate;
	unsigned channels;
	atomic_bool running;
	pthread_t consumer;
	bool have_thread;
};

static void sleep_ms(long ms) {
	struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
	nanosleep(&ts, NULL);
}

// Drains ~10 ms of audio every ~10 ms, mimicking a device consuming at `rate`.
static void* consumer_main(void* arg) {
	AudioBackend* ab = (AudioBackend*) arg;
	const size_t chunk = (size_t) (ab->rate / 100); // 10 ms worth
	int16_t scratch[1024 * 2];
	while (atomic_load(&ab->running)) {
		size_t left = chunk;
		while (left > 0) {
			size_t want = left < 1024 ? left : 1024;
			size_t got = pcm_ring_read(&ab->ring, scratch, want);
			left -= want; // advance even on underrun (device would output silence)
			(void) got;
		}
		sleep_ms(10);
	}
	return NULL;
}

AudioBackend* audio_backend_create(void) {
	AudioBackend* ab = (AudioBackend*) calloc(1, sizeof(*ab));
	return ab;
}

void audio_backend_destroy(AudioBackend* ab) {
	if (!ab) {
		return;
	}
	audio_backend_close(ab);
	free(ab);
}

int audio_backend_open(AudioBackend* ab, int preferred_rate, unsigned channels) {
	if (!ab) {
		return -1;
	}
	ab->rate = preferred_rate > 0 ? preferred_rate : NULL_DEFAULT_RATE;
	ab->channels = channels;
	if (!pcm_ring_init(&ab->ring, RING_FRAMES, channels)) {
		return -1;
	}
	return ab->rate;
}

void audio_backend_close(AudioBackend* ab) {
	if (!ab) {
		return;
	}
	audio_backend_pause(ab);
	pcm_ring_deinit(&ab->ring);
	ab->rate = 0;
}

int audio_backend_start(AudioBackend* ab) {
	if (!ab || ab->have_thread) {
		return 0;
	}
	atomic_store(&ab->running, true);
	if (pthread_create(&ab->consumer, NULL, consumer_main, ab) != 0) {
		atomic_store(&ab->running, false);
		return -1;
	}
	ab->have_thread = true;
	return 0;
}

void audio_backend_pause(AudioBackend* ab) {
	if (!ab || !ab->have_thread) {
		return;
	}
	atomic_store(&ab->running, false);
	pcm_ring_abort(&ab->ring); // release the producer if it is waiting
	pthread_join(ab->consumer, NULL);
	ab->have_thread = false;
	pcm_ring_clear(&ab->ring); // clears the abort flag too
}

int audio_backend_rate(const AudioBackend* ab) {
	return ab ? ab->rate : 0;
}

size_t audio_backend_capacity(AudioBackend* ab) {
	return ab ? ab->ring.cap_frames : 0;
}

size_t audio_backend_write(AudioBackend* ab, const int16_t* frames, size_t count) {
	return ab ? pcm_ring_write(&ab->ring, frames, count) : 0;
}

size_t audio_backend_wait_space(AudioBackend* ab, size_t min_free, int timeout_ms) {
	return ab ? pcm_ring_wait_space(&ab->ring, min_free, timeout_ms) : 0;
}

void audio_backend_flush(AudioBackend* ab) {
	if (ab) {
		pcm_ring_clear(&ab->ring);
	}
}
