// gba_together_bridge.c — v2.2 I2.2: thread wrapper exposing the Together engine
// (gba_together.c) to the app with the same video/input handoff as a normal GbaEmu, so
// Flutter reuses its existing pipeline. The engine runs on its own thread (step() is heavy:
// two cores + snapshot every frame), paced to 59.7 fps, triple-buffering the LOCAL console's
// video; the app sets local keys, feeds remote inputs (from the transport), and acquires
// frames. Gated behind GBA_ENABLE_TOGETHER (OFF in release); stubs otherwise so the FFI
// symbols always resolve.

#include "gba_bridge.h" // GBA_API

#include <stdint.h>

#ifdef GBA_ENABLE_TOGETHER

#include "gba_together.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define PIXEL_COUNT (240 * 160)
#define REMOTE_Q 256
#define FRAME_NS (1000000000.0 / 59.727)

typedef struct GbaTogetherSession {
	GbaTogether* eng;
	pthread_t thread;
	_Atomic bool running;
	_Atomic uint32_t localKeys;

	// local-console video triple buffer (same handoff as gba_acquire_frame).
	uint32_t video[3][PIXEL_COUNT];
	int bufBack, bufReady, bufFront;
	bool bufHasNew;
	uint32_t bufSeq;
	pthread_mutex_t videoMtx;

	// remote-input intake queue (transport thread -> engine thread).
	struct { uint32_t frame; uint16_t keys; } rq[REMOTE_Q];
	int rqHead, rqTail;
	pthread_mutex_t rqMtx;

	_Atomic uint32_t headFrame, confirmedFrame, rollbacks;
	bool soloIdle; // one-phone debug: auto-feed idle remote input so it never stalls
} GbaTogetherSession;

static double now_ns(void) {
	struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double) ts.tv_sec * 1e9 + (double) ts.tv_nsec;
}

static void* together_thread(void* arg) {
	GbaTogetherSession* s = arg;
	double next = now_ns();
	while (atomic_load(&s->running)) {
		// drain remote inputs that arrived since last frame.
		pthread_mutex_lock(&s->rqMtx);
		while (s->rqHead != s->rqTail) {
			uint32_t f = s->rq[s->rqHead].frame; uint16_t k = s->rq[s->rqHead].keys;
			s->rqHead = (s->rqHead + 1) % REMOTE_Q;
			pthread_mutex_unlock(&s->rqMtx);
			gba_together_add_remote_input(s->eng, f, k);
			pthread_mutex_lock(&s->rqMtx);
		}
		pthread_mutex_unlock(&s->rqMtx);

		// Solo/debug (no transport): the partner sends idle input for the frame we're about
		// to simulate, so the engine never stalls waiting for a remote that never arrives.
		if (s->soloIdle) gba_together_add_remote_input(s->eng, gba_together_head_frame(s->eng), 0);
		int r = gba_together_step(s->eng, (uint16_t) atomic_load(&s->localKeys));
		if (r < 0) {
			// stalled on the remote: wait briefly, don't advance the deadline past now.
			struct timespec w = { 0, 1000000 }; nanosleep(&w, NULL);
			next = now_ns();
			continue;
		}
		atomic_store(&s->headFrame, gba_together_head_frame(s->eng));
		atomic_store(&s->confirmedFrame, gba_together_confirmed_frame(s->eng));
		atomic_store(&s->rollbacks, gba_together_rollbacks(s->eng));

		// publish the local console's latest frame.
		const uint32_t* v = gba_together_local_video(s->eng);
		if (v) {
			memcpy(s->video[s->bufBack], v, sizeof(uint32_t) * PIXEL_COUNT);
			pthread_mutex_lock(&s->videoMtx);
			int tmp = s->bufBack; s->bufBack = s->bufReady; s->bufReady = tmp;
			s->bufHasNew = true; s->bufSeq++;
			pthread_mutex_unlock(&s->videoMtx);
		}

		// pace to 59.7 fps.
		next += FRAME_NS;
		double slack = next - now_ns();
		if (slack > 0) { struct timespec w = { 0, (long) slack }; nanosleep(&w, NULL); }
		else { next = now_ns(); } // fell behind; resync
	}
	return NULL;
}

GBA_API GbaTogetherSession* gba_together_session_start(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int localPlayer, int inputDelay, int soloIdle) {
	GbaTogetherSession* s = calloc(1, sizeof(*s));
	if (!s) return NULL;
	s->eng = gba_together_create(romA, saveA, romB, saveB, localPlayer, inputDelay);
	if (!s->eng) { free(s); return NULL; }
	s->soloIdle = soloIdle != 0;
	s->bufBack = 0; s->bufReady = 1; s->bufFront = 2;
	pthread_mutex_init(&s->videoMtx, NULL);
	pthread_mutex_init(&s->rqMtx, NULL);
	atomic_store(&s->running, true);
	if (pthread_create(&s->thread, NULL, together_thread, s) != 0) {
		gba_together_destroy(s->eng); free(s); return NULL;
	}
	return s;
}

GBA_API void gba_together_session_stop(GbaTogetherSession* s) {
	if (!s) return;
	atomic_store(&s->running, false);
	pthread_join(s->thread, NULL);
	gba_together_destroy(s->eng);
	pthread_mutex_destroy(&s->videoMtx);
	pthread_mutex_destroy(&s->rqMtx);
	free(s);
}

GBA_API void gba_together_session_set_keys(GbaTogetherSession* s, uint32_t keys) {
	if (s) atomic_store(&s->localKeys, keys);
}

GBA_API void gba_together_session_feed_remote(GbaTogetherSession* s, uint32_t frame, uint32_t keys) {
	if (!s) return;
	pthread_mutex_lock(&s->rqMtx);
	int next = (s->rqTail + 1) % REMOTE_Q;
	if (next != s->rqHead) { s->rq[s->rqTail].frame = frame; s->rq[s->rqTail].keys = (uint16_t) keys; s->rqTail = next; }
	pthread_mutex_unlock(&s->rqMtx);
}

GBA_API const uint32_t* gba_together_session_acquire_frame(GbaTogetherSession* s, uint32_t* seq) {
	if (!s) return NULL;
	pthread_mutex_lock(&s->videoMtx);
	if (s->bufHasNew) { int tmp = s->bufFront; s->bufFront = s->bufReady; s->bufReady = tmp; s->bufHasNew = false; }
	uint32_t sq = s->bufSeq; int front = s->bufFront;
	pthread_mutex_unlock(&s->videoMtx);
	if (seq) *seq = sq;
	return s->video[front];
}

GBA_API uint32_t gba_together_session_head(GbaTogetherSession* s) { return s ? atomic_load(&s->headFrame) : 0; }
GBA_API uint32_t gba_together_session_confirmed(GbaTogetherSession* s) { return s ? atomic_load(&s->confirmedFrame) : 0; }
GBA_API uint32_t gba_together_session_rollbacks(GbaTogetherSession* s) { return s ? atomic_load(&s->rollbacks) : 0; }

#else // !GBA_ENABLE_TOGETHER — stubs so FFI lookups resolve in release (no-op / NULL).

typedef struct GbaTogetherSession GbaTogetherSession;
GBA_API GbaTogetherSession* gba_together_session_start(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int localPlayer, int inputDelay, int soloIdle) {
	(void) romA; (void) saveA; (void) romB; (void) saveB; (void) localPlayer; (void) inputDelay; (void) soloIdle; return NULL;
}
GBA_API void gba_together_session_stop(GbaTogetherSession* s) { (void) s; }
GBA_API void gba_together_session_set_keys(GbaTogetherSession* s, uint32_t keys) { (void) s; (void) keys; }
GBA_API void gba_together_session_feed_remote(GbaTogetherSession* s, uint32_t frame, uint32_t keys) { (void) s; (void) frame; (void) keys; }
GBA_API const uint32_t* gba_together_session_acquire_frame(GbaTogetherSession* s, uint32_t* seq) { (void) s; if (seq) *seq = 0; return NULL; }
GBA_API uint32_t gba_together_session_head(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API uint32_t gba_together_session_confirmed(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API uint32_t gba_together_session_rollbacks(GbaTogetherSession* s) { (void) s; return 0; }

#endif
