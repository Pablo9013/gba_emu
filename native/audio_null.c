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
#include <stdlib.h>
#include <time.h>

#define NULL_DEFAULT_RATE 48000
#define RING_FRAMES 8192 // generous; ~170 ms at 48 kHz

struct AudioBackend {
	PcmRing ring;
	int rate;
	unsigned channels;
	atomic_bool running;
	atomic_uint underruns;
	pthread_t consumer;
	bool have_thread;
};

// Drains `rate` frames per wall-clock second, mimicking a real device. Uses an
// absolute 10 ms deadline (clock_nanosleep) so there is no cumulative drift —
// important for the timing test, which counts frames over 10 real seconds.
static void* consumer_main(void* arg) {
	AudioBackend* ab = (AudioBackend*) arg;
	const double framesPer10ms = ab->rate / 100.0;
	double carry = 0.0;
	int16_t scratch[1024 * 2];
	struct timespec next;
	clock_gettime(CLOCK_MONOTONIC, &next);
	while (atomic_load(&ab->running)) {
		next.tv_nsec += 10 * 1000000L;
		while (next.tv_nsec >= 1000000000L) {
			next.tv_nsec -= 1000000000L;
			++next.tv_sec;
		}
		clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL);
		carry += framesPer10ms;
		size_t left = (size_t) carry;
		carry -= (double) left;
		while (left > 0) {
			size_t want = left < 1024 ? left : 1024;
			size_t got = pcm_ring_read(&ab->ring, scratch, want);
			if (got < want) {
				atomic_fetch_add(&ab->underruns, 1); // device would output silence
			}
			left -= want;
		}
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
	// GBA_NULL_RATE lets tests exercise the pacing at different device rates.
	int fallback = NULL_DEFAULT_RATE;
	const char* env = getenv("GBA_NULL_RATE");
	if (env) {
		int r = atoi(env);
		if (r > 0) fallback = r;
	}
	ab->rate = preferred_rate > 0 ? preferred_rate : fallback;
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

size_t audio_backend_fill(AudioBackend* ab) {
	return ab ? pcm_ring_available(&ab->ring) : 0;
}

unsigned audio_backend_underruns(AudioBackend* ab) {
	return ab ? atomic_load(&ab->underruns) : 0;
}
