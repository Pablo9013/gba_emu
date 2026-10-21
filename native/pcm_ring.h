// pcm_ring.h — a small thread-safe PCM ring buffer shared by the audio
// backends. Single producer (emulation thread) / single consumer (audio
// callback), interleaved int16 frames. Header-only so both the C null backend
// and the C++ Oboe backend can use it. pthreads only (Android NDK + Linux).

#ifndef PCM_RING_H
#define PCM_RING_H

#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PcmRing {
	int16_t* buf;       // cap_frames * channels samples
	size_t cap_frames;  // capacity, in frames
	unsigned channels;
	size_t head;        // next frame to read
	size_t count;       // frames currently stored
	bool aborting;      // set on shutdown to release any waiter
	pthread_mutex_t mtx;
	pthread_cond_t space; // signalled when frames are consumed
} PcmRing;

static inline bool pcm_ring_init(PcmRing* r, size_t cap_frames, unsigned channels) {
	memset(r, 0, sizeof(*r));
	r->buf = (int16_t*) calloc(cap_frames * channels, sizeof(int16_t));
	if (!r->buf) {
		return false;
	}
	r->cap_frames = cap_frames;
	r->channels = channels;
	pthread_mutex_init(&r->mtx, NULL);
	pthread_cond_init(&r->space, NULL);
	return true;
}

static inline void pcm_ring_deinit(PcmRing* r) {
	if (!r->buf) {
		return;
	}
	pthread_mutex_destroy(&r->mtx);
	pthread_cond_destroy(&r->space);
	free(r->buf);
	r->buf = NULL;
}

// Wake any thread blocked in pcm_ring_wait_space(). Used on shutdown.
static inline void pcm_ring_abort(PcmRing* r) {
	pthread_mutex_lock(&r->mtx);
	r->aborting = true;
	pthread_cond_broadcast(&r->space);
	pthread_mutex_unlock(&r->mtx);
}

static inline void pcm_ring_clear(PcmRing* r) {
	pthread_mutex_lock(&r->mtx);
	r->head = 0;
	r->count = 0;
	r->aborting = false;
	pthread_cond_broadcast(&r->space);
	pthread_mutex_unlock(&r->mtx);
}

static inline size_t pcm_ring_available(PcmRing* r) {
	pthread_mutex_lock(&r->mtx);
	size_t n = r->count;
	pthread_mutex_unlock(&r->mtx);
	return n;
}

// Copy up to `frames` frames in; returns the number actually written (fewer if
// the buffer filled). Never blocks.
static inline size_t pcm_ring_write(PcmRing* r, const int16_t* src, size_t frames) {
	pthread_mutex_lock(&r->mtx);
	size_t free_frames = r->cap_frames - r->count;
	size_t n = frames < free_frames ? frames : free_frames;
	size_t tail = (r->head + r->count) % r->cap_frames;
	for (size_t i = 0; i < n; ++i) {
		memcpy(&r->buf[tail * r->channels], &src[i * r->channels],
				r->channels * sizeof(int16_t));
		tail = (tail + 1) % r->cap_frames;
	}
	r->count += n;
	pthread_mutex_unlock(&r->mtx);
	return n;
}

// Copy up to `frames` frames out; returns the number actually read. Signals
// producers that space is free. Never blocks.
static inline size_t pcm_ring_read(PcmRing* r, int16_t* dst, size_t frames) {
	pthread_mutex_lock(&r->mtx);
	size_t n = frames < r->count ? frames : r->count;
	for (size_t i = 0; i < n; ++i) {
		memcpy(&dst[i * r->channels], &r->buf[r->head * r->channels],
				r->channels * sizeof(int16_t));
		r->head = (r->head + 1) % r->cap_frames;
	}
	r->count -= n;
	if (n > 0) {
		pthread_cond_broadcast(&r->space);
	}
	pthread_mutex_unlock(&r->mtx);
	return n;
}

// Block until at least `min_free` frames are free, the buffer is aborting, or
// `timeout_ms` elapses. Returns the free-frame count observed. This is what
// ties the emulation rate to audio consumption at 1.0x speed.
static inline size_t pcm_ring_wait_space(PcmRing* r, size_t min_free, int timeout_ms) {
	struct timespec deadline;
	clock_gettime(CLOCK_REALTIME, &deadline);
	deadline.tv_sec += timeout_ms / 1000;
	deadline.tv_nsec += (long) (timeout_ms % 1000) * 1000000L;
	if (deadline.tv_nsec >= 1000000000L) {
		deadline.tv_sec += 1;
		deadline.tv_nsec -= 1000000000L;
	}
	pthread_mutex_lock(&r->mtx);
	while (!r->aborting && (r->cap_frames - r->count) < min_free) {
		if (pthread_cond_timedwait(&r->space, &r->mtx, &deadline) != 0) {
			break; // timed out
		}
	}
	size_t free_frames = r->cap_frames - r->count;
	pthread_mutex_unlock(&r->mtx);
	return free_frames;
}

#ifdef __cplusplus
}
#endif

#endif
