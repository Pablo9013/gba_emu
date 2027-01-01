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
#include "gba_link_net.h" // reuse the v2.0 Wi-Fi transport for the input stream (§17)
#include "gba_link_net_internal.h" // BT: byte-ring transport + GbaNetLinkStartWithTransport
#include "audio_backend.h" // local-console audio output (Oboe on Android, silent null elsewhere)

#include <mgba-util/audio-buffer.h>
#include <mgba-util/audio-resampler.h>

#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define PIXEL_COUNT (240 * 160)
#define REMOTE_Q 256
#define FRAME_NS (1000000000.0 / 59.727)
#ifndef HASH_EVERY
#define HASH_EVERY 30     // cross-peer committed-hash cadence (frames); -D override for diagnostics
#endif
#define HASH_RING 128     // my-hash history for comparison (HASH_RING*HASH_EVERY frames)
#define TOGETHER_AUDIO_CHUNK 512    // frames per resample read
#define TOGETHER_RESAMPLE_DEST 8192 // device-rate resample scratch (frames)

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

	// local-console audio: resample the engine's local audio to the device rate and play it.
	AudioBackend* audio;
	struct mAudioResampler resampler;
	struct mAudioBuffer resampleDest;
	bool audioOk;
	unsigned audioCoreRate;

	_Atomic uint32_t headFrame, confirmedFrame, rollbacks;
	bool soloIdle; // one-phone debug: auto-feed idle remote input so it never stalls

	// --- networked session (I2.3): inputs over the real Wi-Fi transport --------
	GbaNetLink* link;            // NULL => solo; else the input stream runs over this
	void* btTransport;           // BT: ByteTransport* when the link runs over Bluetooth (else NULL)
	char *romA, *saveA, *romB, *saveB, *host, *name; // owned copies (engine built on the thread)
	int role, port, inputDelay;  // role = localPlayer (host 0 / guest 1); inputDelay<=0 => adaptive
	uint32_t appVersion;
	uint32_t nextRemoteFetch;    // next remote frame to pull from the word channel
	_Atomic int netState;        // 0 connecting, 1 running, 2 rejected, 3 lost/error, 4 ROM
	                             // mismatch, 5 desync-abort (terminal; see the hash-check loop)
	uint64_t romHashA, romHashB; // this peer's ROM identity, exchanged + compared at connect (§17)
	char partnerDisplay[128];    // partner's HELLO display name (hash suffix stripped), once known

	// observability for the networked session (read by Dart overlay / headless test).
	_Atomic int rttMs;           // RTT measured at setup (−1 if none)
	_Atomic int delay;           // chosen input delay D
	_Atomic uint32_t worstFrameUs; // worst per-frame work (µs) since start
	_Atomic uint64_t sumFrameUs;   // Σ per-frame work (µs); avg = sum/samples
	_Atomic uint32_t frameSamples;
	_Atomic uint32_t hashChecks, desyncs; // cross-peer committed-hash tripwire
	_Atomic uint64_t lastLocalHash;       // latest locally-computed committed hash (diagnostics)
	_Atomic uint32_t lastLocalHashFrame;  // the frame that hash covers
	// my committed hashes keyed by frame, to compare when the peer's arrives.
	uint64_t myHash[HASH_RING]; uint32_t myHashFrame[HASH_RING];
	uint32_t lastPeerHashSeq;
} GbaTogetherSession;

static char* dup_str(const char* s) {
	if (!s) s = "";
	size_t n = strlen(s) + 1;
	char* d = malloc(n);
	if (d) memcpy(d, s, n);
	return d;
}

// Whole-file FNV-1a (ROM identity for the §17 "I have A; do you have B?" match check).
// Run once synchronously before the HELLO goes out (same cost class as the existing
// synchronous engine warmup in the solo start path — not on the per-frame hot path).
static uint64_t hash_file(const char* path) {
	if (!path || !path[0]) return 0;
	FILE* f = fopen(path, "rb");
	if (!f) return 0;
	uint64_t h = 1469598103934665603ULL;
	uint8_t buf[65536];
	size_t n;
	while ((n = fread(buf, 1, sizeof buf, f)) > 0) {
		for (size_t i = 0; i < n; ++i) { h ^= buf[i]; h *= 1099511628211ULL; }
	}
	fclose(f);
	return h;
}

// Writes `which` console's battery save (if any) to `path`. Best-effort: a write failure
// just means the save isn't persisted this session (no transport to retry against).
static void writeback_save(GbaTogether* eng, int which, const char* path) {
	if (!eng || !path || !path[0]) return;
	uint8_t* buf = malloc(0x20000); // 128KB covers every GBA save type (SRAM/Flash/EEPROM)
	if (!buf) return;
	size_t n = gba_together_console_save(eng, which, buf, 0x20000);
	if (n > 0) {
		FILE* f = fopen(path, "wb");
		if (f) { fwrite(buf, 1, n, f); fclose(f); }
	}
	free(buf);
}

static double now_ns(void) {
	struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double) ts.tv_sec * 1e9 + (double) ts.tv_nsec;
}

// Publish the local console's latest frame into the triple buffer (shared by the
// solo and networked threads; same handoff as gba_acquire_frame).
static void publish_video(GbaTogetherSession* s, const uint32_t* v) {
	if (!v) return;
	memcpy(s->video[s->bufBack], v, sizeof(uint32_t) * PIXEL_COUNT);
	pthread_mutex_lock(&s->videoMtx);
	int tmp = s->bufBack; s->bufBack = s->bufReady; s->bufReady = tmp;
	s->bufHasNew = true; s->bufSeq++;
	pthread_mutex_unlock(&s->videoMtx);
}

// --- local-console audio (producer side; called on the engine thread) ----------------------
// Only the LOCAL console is played (the one we display). Setup opens the device and points a
// resampler at the engine's local audio buffer; pump resamples each frame's samples and writes
// them, lightly paced by the ring (the frame loop is the primary pacer, so the wait is bounded —
// audio must never hang the netplay loop). All non-fatal: a device-open failure just runs silent.
static void together_audio_setup(GbaTogetherSession* s) {
	if (!s->audio || !s->eng) return;
	int deviceRate = audio_backend_open(s->audio, 0, 2);
	if (deviceRate <= 0) return;
	s->audioCoreRate = gba_together_local_audio_rate(s->eng);
	mAudioBufferInit(&s->resampleDest, TOGETHER_RESAMPLE_DEST, 2);
	mAudioResamplerInit(&s->resampler, mINTERPOLATOR_COSINE);
	mAudioResamplerSetSource(&s->resampler, gba_together_local_audio_buffer(s->eng), s->audioCoreRate, true);
	mAudioResamplerSetDestination(&s->resampler, &s->resampleDest, deviceRate);
	// Pre-fill a silence cushion BEFORE starting playback. The frame loop (not audio) is the pacer
	// and produces audio in ~16.7ms bursts, so starting from an empty ring leaves it hovering near
	// empty — any frame-loop jitter or a brief remote-input stall then drains it and the device
	// callback underruns (fades to silence => a faint crackle). A cushion absorbs that. Bluetooth
	// has much larger input jitter than Wi-Fi (RTT p95 ~90ms vs ~4ms), so it stalls more often and
	// needs a deeper cushion (~125ms) than Wi-Fi (~62ms). Capped well under the ~170ms device ring
	// so there's still headroom for post-stall catch-up bursts.
	size_t cushion = (size_t) deviceRate / (s->btTransport ? 8 : 16); // ~125 ms (BT) / ~62 ms (Wi-Fi)
	int16_t sil[512 * 2] = { 0 };
	while (cushion > 0) {
		size_t n = cushion > 512 ? 512 : cushion;
		size_t w = audio_backend_write(s->audio, sil, n);
		if (!w) break;
		cushion -= w;
	}
	audio_backend_start(s->audio);
	s->audioOk = true;
}
static void together_audio_pump(GbaTogetherSession* s) {
	if (!s->audioOk) return;
	// re-point the resampler if the core's rate changed (e.g. FireRed -> 65536Hz at boot).
	unsigned nowRate = gba_together_local_audio_rate(s->eng);
	if (nowRate && nowRate != s->audioCoreRate) {
		mAudioResamplerSetSource(&s->resampler, gba_together_local_audio_buffer(s->eng), nowRate, true);
		s->audioCoreRate = nowRate;
	}
	mAudioResamplerProcess(&s->resampler);
	// Non-blocking: the frame loop is the pacer and the cushion absorbs jitter, so just write what
	// fits. A drop only happens if the ring is a full ~170ms ahead (we're running fast) — harmless
	// and rare; never waiting here keeps the netplay loop responsive.
	int16_t chunk[TOGETHER_AUDIO_CHUNK * 2];
	size_t got;
	while ((got = mAudioBufferRead(&s->resampleDest, chunk, TOGETHER_AUDIO_CHUNK)) > 0) {
		audio_backend_write(s->audio, chunk, got);
		if (got < TOGETHER_AUDIO_CHUNK) break;
	}
}
static void together_audio_teardown(GbaTogetherSession* s) {
	if (!s->audioOk) return;
	audio_backend_pause(s->audio);
	audio_backend_close(s->audio);
	mAudioResamplerDeinit(&s->resampler);
	mAudioBufferDeinit(&s->resampleDest);
	s->audioOk = false;
}

static void* together_thread(void* arg) {
	GbaTogetherSession* s = arg;
	together_audio_setup(s);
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

		// publish the local console's latest frame + play its audio.
		publish_video(s, gba_together_local_video(s->eng));
		together_audio_pump(s);

		// pace to 59.7 fps.
		next += FRAME_NS;
		double slack = next - now_ns();
		if (slack > 0) { struct timespec w = { 0, (long) slack }; nanosleep(&w, NULL); }
		else { next = now_ns(); } // fell behind; resync
	}
	together_audio_teardown(s);
	return NULL;
}

// Networked thread (I2.3): run the engine driven by inputs exchanged over the real
// Wi-Fi transport (GbaNetLink word channel). Waits for the handshake, measures RTT for
// the adaptive input delay, builds the engine, then each frame: ingest the partner's
// inputs, step, and publish OUR input for the just-simulated frame exactly once.
static void* together_net_thread(void* arg) {
	GbaTogetherSession* s = arg;

	// 1. wait for the HELLO handshake to complete (or fail). Bounded: the TCP connect can
	// succeed yet the HELLO exchange never complete — e.g. a reconnect that rebinds the same
	// port right after a teardown can land a half-stalled connection whose one direction just
	// retransmits (seen on-device: host advancing, joiner's HELLO_OK never arrives). Without a
	// deadline the joiner spins on "connecting…" forever with no way out. Time out so the UI
	// flips to the Reconnect screen (netState=3); a fresh retry gets new sockets / a clean path.
	double helloDeadline = now_ns() + 10e9; // 10s after the socket is up
	for (;;) {
		if (!atomic_load(&s->running)) return NULL;
		enum GbaNetState st = GbaNetLinkState(s->link);
		if (st == GBA_NET_READY) break;
		if (st == GBA_NET_REJECTED) { atomic_store(&s->netState, 2); return NULL; }
		if (st == GBA_NET_LOST) { atomic_store(&s->netState, 3); return NULL; }
		if (now_ns() > helloDeadline) { atomic_store(&s->netState, 3); return NULL; }
		struct timespec w = { 0, 10000000 }; nanosleep(&w, NULL); // 10ms
	}

	// 1.5. ROM-match check (§17: "I have A; do you have B?"): the partner's HELLO name
	// carries its own romHashA/romHashB (set in start_net below). Compare before building
	// anything — a hash mismatch means the two phones would simulate different game data
	// and silently diverge, so refuse clearly instead.
	{
		char buf[300];
		strncpy(buf, GbaNetLinkPartner(s->link), sizeof(buf) - 1);
		buf[sizeof(buf) - 1] = 0;
		char* sep1 = strchr(buf, '\x1f');
		char* sep2 = sep1 ? strchr(sep1 + 1, '\x1f') : NULL;
		if (sep1 && sep2) {
			*sep1 = 0; *sep2 = 0;
			uint64_t peerA = strtoull(sep1 + 1, NULL, 16);
			uint64_t peerB = strtoull(sep2 + 1, NULL, 16);
			strncpy(s->partnerDisplay, buf, sizeof(s->partnerDisplay) - 1);
			if (peerA != s->romHashA || peerB != s->romHashB) {
				atomic_store(&s->netState, 4); // ROM mismatch
				return NULL;
			}
		} else {
			strncpy(s->partnerDisplay, buf, sizeof(s->partnerDisplay) - 1); // unexpected format: no check
		}
	}

	// 2. adaptive input delay from measured RTT (§17): D ≈ clamp(round(RTT/16.7)+1, 1, 4).
	//    A fixed inputDelay (>0) overrides. Measure with the synthetic ping, then quiesce it.
	int D = s->inputDelay;
	int measuredRtt = -1;
	if (D <= 0) {
		GbaNetLinkPingStart(s->link);
		double t0 = now_ns();
		while (atomic_load(&s->running) && GbaNetLinkPingCount(s->link) < 8
				&& now_ns() - t0 < 1.5e9) {
			struct timespec w = { 0, 10000000 }; nanosleep(&w, NULL);
		}
		measuredRtt = GbaNetLinkRttPct(s->link, 5000); // median ms
		GbaNetLinkPingStop(s->link);
		int rtt = measuredRtt < 0 ? 0 : measuredRtt;
		D = (int) lround(rtt / 16.7) + 1;
		if (D < 1) D = 1;
		if (D > 4) D = 4;
	}
	atomic_store(&s->rttMs, measuredRtt);
	atomic_store(&s->delay, D);

	// 3. build the engine now that D is known (localPlayer = our network role).
	s->eng = gba_together_create(s->romA, s->saveA[0] ? s->saveA : NULL,
			s->romB, s->saveB[0] ? s->saveB : NULL, s->role, D);
	if (!s->eng) { atomic_store(&s->netState, 3); return NULL; }
	// Fixed input delay: the engine samples local input ahead and tags it for frame head+D, so the
	// partner's stream begins at frame D (the first D frames use neutral input with no network dep).
	// Start pulling the partner's words at D to match.
	s->nextRemoteFetch = (uint32_t) D;
	together_audio_setup(s);
	atomic_store(&s->netState, 1);

	// 4. the input-exchange loop.
	int64_t lastHashed = -1; // last confirmed frame whose committed hash we sent
	double next = now_ns();
	while (atomic_load(&s->running)) {
		double t0 = now_ns();
		// ingest the partner's inputs delivered since last frame (contiguous, in order).
		uint16_t rw;
		while (GbaNetLinkGetWord(s->link, s->nextRemoteFetch, &rw)) {
			gba_together_add_remote_input(s->eng, s->nextRemoteFetch, rw);
			s->nextRemoteFetch++;
		}
		enum GbaNetState st = GbaNetLinkState(s->link);
		if (st == GBA_NET_LOST || st == GBA_NET_REJECTED) { atomic_store(&s->netState, 3); break; }

		uint16_t keys = (uint16_t) atomic_load(&s->localKeys);
		int r = gba_together_step(s->eng, keys);
		if (r < 0) {
			// stalled: the partner's input for this frame hasn't arrived yet; wait briefly.
			struct timespec w = { 0, 1000000 }; nanosleep(&w, NULL);
			next = now_ns();
			continue;
		}
		// publish OUR input for the FUTURE frame it drives (head+D), exactly once per advanced
		// frame (a stalled step is a no-op, so this never double-sends). The engine picked the
		// frame tag; just forward it.
		uint32_t sendFrame; uint16_t sendKeys;
		gba_together_pending_send(s->eng, &sendFrame, &sendKeys);
		GbaNetLinkSendWord(s->link, sendFrame, sendKeys);
		GbaNetLinkSetFrame(s->link, sendFrame);

		uint32_t conf = gba_together_confirmed_frame(s->eng);
		atomic_store(&s->headFrame, gba_together_head_frame(s->eng));
		atomic_store(&s->confirmedFrame, conf);
		atomic_store(&s->rollbacks, gba_together_rollbacks(s->eng));
		publish_video(s, gba_together_local_video(s->eng));
		together_audio_pump(s);

		// desync tripwire: on a fresh confirmed frame at the cadence, hash our committed
		// state, send it, and compare against the peer's hash when it lands (§17 oracle).
		if (conf > 0) {
			int64_t cf = (int64_t) conf - 1; // newest confirmed frame
			if (cf > lastHashed && cf % HASH_EVERY == 0) {
				lastHashed = cf;
				uint64_t h = gba_together_committed_hash(s->eng);
				int idx = (int) ((cf / HASH_EVERY) % HASH_RING);
				s->myHash[idx] = h; s->myHashFrame[idx] = (uint32_t) cf;
				atomic_store(&s->lastLocalHash, h);
				atomic_store(&s->lastLocalHashFrame, (uint32_t) cf);
				GbaNetLinkSendHash(s->link, (uint32_t) cf, h);
			}
			uint32_t pf, pseq; uint64_t ph;
			if (GbaNetLinkGetPeerHash(s->link, &pf, &ph, &pseq) && pseq != s->lastPeerHashSeq) {
				s->lastPeerHashSeq = pseq;
				int idx = (int) ((pf / HASH_EVERY) % HASH_RING);
				if (s->myHashFrame[idx] == pf) {
					atomic_fetch_add(&s->hashChecks, 1);
					if (s->myHash[idx] != ph) atomic_fetch_add(&s->desyncs, 1);
				}
			}
		}

		// Desync abort (§17): once the hash oracle finds a real mismatch, the two peers'
		// simulations have already permanently diverged — every further frame races against
		// garbage, not a recoverable blip. Stop simulating immediately instead of running
		// forever (previously: silently corrupted the local video/state until the GAME ITSELF
		// noticed and errored, or a player gave up — see the live run 2026-12-18). netState=5
		// is terminal; the write-back in stop() checks it and refuses to persist this diverged
		// state as if it were a real save.
		if (atomic_load(&s->desyncs) > 0) { atomic_store(&s->netState, 5); break; }

		// per-frame work timing (for the overlay / headless perf report).
		uint32_t busyUs = (uint32_t) ((now_ns() - t0) / 1000.0);
		uint32_t prevWorst = atomic_load(&s->worstFrameUs);
		if (busyUs > prevWorst) atomic_store(&s->worstFrameUs, busyUs);
		atomic_fetch_add(&s->sumFrameUs, busyUs);
		atomic_fetch_add(&s->frameSamples, 1);

		next += FRAME_NS;
		double slack = next - now_ns();
		if (slack > 0) { struct timespec w = { 0, (long) slack }; nanosleep(&w, NULL); }
		else { next = now_ns(); }
	}
	together_audio_teardown(s);
	return NULL;
}

GBA_API GbaTogetherSession* gba_together_session_start(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int localPlayer, int inputDelay, int soloIdle) {
	GbaTogetherSession* s = calloc(1, sizeof(*s));
	if (!s) return NULL;
	s->eng = gba_together_create(romA, saveA, romB, saveB, localPlayer, inputDelay);
	if (!s->eng) { free(s); return NULL; }
	s->soloIdle = soloIdle != 0;
	// kept only for the save write-back at stop() — solo mode owns both consoles locally.
	s->saveA = dup_str(saveA); s->saveB = dup_str(saveB);
	s->audio = audio_backend_create(); // opened on the engine thread; NULL => silent
	s->bufBack = 0; s->bufReady = 1; s->bufFront = 2;
	pthread_mutex_init(&s->videoMtx, NULL);
	pthread_mutex_init(&s->rqMtx, NULL);
	atomic_store(&s->running, true);
	atomic_store(&s->netState, 1); // solo: no transport to wait on
	if (pthread_create(&s->thread, NULL, together_thread, s) != 0) {
		if (s->audio) audio_backend_destroy(s->audio);
		gba_together_destroy(s->eng); free(s->saveA); free(s->saveB); free(s); return NULL;
	}
	return s;
}

// Networked session (I2.3): host (role 0) or guest (role 1) exchange per-frame inputs
// over the Wi-Fi transport. The engine is built on the thread once the handshake lands
// and RTT is known (adaptive delay); `host` is the peer address for a guest (ignored by a
// host, which binds). inputDelay<=0 => adaptive. Path strings are copied (engine is
// deferred). Returns NULL only on an immediate allocation/thread-spawn failure.
GBA_API GbaTogetherSession* gba_together_session_start_net(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int role, const char* host, int port,
		uint32_t appVersion, const char* name, int inputDelay) {
	if (role < 0 || role > 1) return NULL;
	GbaTogetherSession* s = calloc(1, sizeof(*s));
	if (!s) return NULL;
	s->role = role; s->port = port; s->appVersion = appVersion; s->inputDelay = inputDelay;
	s->romA = dup_str(romA); s->saveA = dup_str(saveA);
	s->romB = dup_str(romB); s->saveB = dup_str(saveB);
	s->host = dup_str(host); s->name = dup_str(name);
	s->audio = audio_backend_create(); // opened on the net thread once the engine is built
	s->bufBack = 0; s->bufReady = 1; s->bufFront = 2;
	pthread_mutex_init(&s->videoMtx, NULL);
	pthread_mutex_init(&s->rqMtx, NULL);
	atomic_store(&s->netState, 0);
	// ROM identity, piggybacked on the HELLO name (display name + two hex hashes, \x1f-joined)
	// so the net thread can do the §17 ROM-match check as soon as the handshake lands.
	s->romHashA = hash_file(s->romA);
	s->romHashB = hash_file(s->romB);
	char hello[300];
	snprintf(hello, sizeof(hello), "%.200s\x1f%016llx\x1f%016llx", s->name,
			(unsigned long long) s->romHashA, (unsigned long long) s->romHashB);
	s->link = GbaNetLinkStart((enum GbaNetRole) role, s->host, port, appVersion, hello);
	if (!s->link) {
		pthread_mutex_destroy(&s->videoMtx); pthread_mutex_destroy(&s->rqMtx);
		free(s->romA); free(s->saveA); free(s->romB); free(s->saveB); free(s->host); free(s->name);
		free(s); return NULL;
	}
	atomic_store(&s->running, true);
	if (pthread_create(&s->thread, NULL, together_net_thread, s) != 0) {
		GbaNetLinkStop(s->link);
		if (s->audio) audio_backend_destroy(s->audio);
		pthread_mutex_destroy(&s->videoMtx); pthread_mutex_destroy(&s->rqMtx);
		free(s->romA); free(s->saveA); free(s->romB); free(s->saveB); free(s->host); free(s->name);
		free(s); return NULL;
	}
	return s;
}

// Networked Together over BLUETOOTH. Same engine + net thread as start_net, but the input stream
// runs over a byte-ring transport fed by a connected RFCOMM socket (the Kotlin BluetoothLinkPump)
// instead of TCP. The caller must already have a connected RFCOMM socket, then: call this, read
// the transport handle via gba_together_session_bt_transport(), and attach the Kotlin pump to it.
// Together only ships small per-frame inputs within the fixed delay, so BT's ~30ms RTT stays full
// speed (unlike the v2.0 synchronous link) and it sidesteps Wi-Fi AP isolation entirely.
GBA_API GbaTogetherSession* gba_together_session_start_net_bt(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int role, uint32_t appVersion, const char* name,
		int inputDelay) {
	if (role < 0 || role > 1) return NULL;
	GbaTogetherSession* s = calloc(1, sizeof(*s));
	if (!s) return NULL;
	s->role = role; s->appVersion = appVersion; s->inputDelay = inputDelay;
	s->romA = dup_str(romA); s->saveA = dup_str(saveA);
	s->romB = dup_str(romB); s->saveB = dup_str(saveB);
	s->host = dup_str(""); s->name = dup_str(name);
	s->audio = audio_backend_create();
	s->bufBack = 0; s->bufReady = 1; s->bufFront = 2;
	pthread_mutex_init(&s->videoMtx, NULL);
	pthread_mutex_init(&s->rqMtx, NULL);
	atomic_store(&s->netState, 0);
	s->romHashA = hash_file(s->romA);
	s->romHashB = hash_file(s->romB);
	char hello[300];
	snprintf(hello, sizeof(hello), "%.200s\x1f%016llx\x1f%016llx", s->name,
			(unsigned long long) s->romHashA, (unsigned long long) s->romHashB);
	ByteTransport* bt = byte_transport_create();
	if (bt) {
		s->btTransport = bt;
		s->link = GbaNetLinkStartWithTransport((enum GbaNetRole) role, appVersion, hello,
				byte_transport_net(bt));
	}
	if (!s->link) {
		if (bt) byte_transport_destroy(bt);
		if (s->audio) audio_backend_destroy(s->audio);
		pthread_mutex_destroy(&s->videoMtx); pthread_mutex_destroy(&s->rqMtx);
		free(s->romA); free(s->saveA); free(s->romB); free(s->saveB); free(s->host); free(s->name);
		free(s); return NULL;
	}
	atomic_store(&s->running, true);
	if (pthread_create(&s->thread, NULL, together_net_thread, s) != 0) {
		byte_transport_mark_closed(bt);
		GbaNetLinkStop(s->link);
		byte_transport_destroy(bt);
		if (s->audio) audio_backend_destroy(s->audio);
		pthread_mutex_destroy(&s->videoMtx); pthread_mutex_destroy(&s->rqMtx);
		free(s->romA); free(s->saveA); free(s->romB); free(s->saveB); free(s->host); free(s->name);
		free(s); return NULL;
	}
	return s;
}

// The BT byte-ring transport handle for a BT session (0 otherwise), to hand to the Kotlin pump's
// attach() so it starts pumping the connected RFCOMM socket <-> this session's input stream.
GBA_API int64_t gba_together_session_bt_transport(GbaTogetherSession* s) {
	return s ? (int64_t) (intptr_t) s->btTransport : 0;
}

// Connection/engine state of a networked session: 0 connecting/handshake, 1 running,
// 2 rejected (role/version), 3 lost/error, 4 ROM mismatch, 5 desync-abort (confirmed diverged
// from the partner — terminal, stops simulating, does NOT write back the console save).
// Always 1 for a solo session once started.
GBA_API int gba_together_session_net_state(GbaTogetherSession* s) {
	return s ? atomic_load(&s->netState) : 3;
}

// Networked-session observability (−1 / 0 before/without a networked session).
GBA_API int gba_together_session_rtt_ms(GbaTogetherSession* s) { return s ? atomic_load(&s->rttMs) : -1; }
GBA_API int gba_together_session_delay(GbaTogetherSession* s) { return s ? atomic_load(&s->delay) : 0; }
GBA_API uint32_t gba_together_session_worst_us(GbaTogetherSession* s) { return s ? atomic_load(&s->worstFrameUs) : 0; }
GBA_API uint32_t gba_together_session_avg_us(GbaTogetherSession* s) {
	if (!s) return 0;
	uint32_t n = atomic_load(&s->frameSamples);
	return n ? (uint32_t) (atomic_load(&s->sumFrameUs) / n) : 0;
}
GBA_API uint32_t gba_together_session_hash_checks(GbaTogetherSession* s) { return s ? atomic_load(&s->hashChecks) : 0; }
GBA_API uint32_t gba_together_session_desyncs(GbaTogetherSession* s) { return s ? atomic_load(&s->desyncs) : 0; }

// Latest locally-computed committed hash + the frame it covers (diagnostics: diff two peers'
// per-frame sequences to find the exact first live-divergence frame).
GBA_API uint64_t gba_together_session_local_hash(GbaTogetherSession* s, uint32_t* frame) {
	if (!s) { if (frame) *frame = 0; return 0; }
	if (frame) *frame = atomic_load(&s->lastLocalHashFrame);
	return atomic_load(&s->lastLocalHash);
}

// Partner's HELLO display name (hash suffix stripped), once the handshake + ROM-match check
// land; "" before then / for a solo session.
GBA_API const char* gba_together_session_partner_name(GbaTogetherSession* s) {
	return s ? s->partnerDisplay : "";
}

GBA_API void gba_together_session_stop(GbaTogetherSession* s) {
	if (!s) return;
	atomic_store(&s->running, false);
	// BT: mark the byte-ring closed so the net thread's recv returns EOF and the Kotlin pump (which
	// the caller joins via BtLink.stop() BEFORE calling this) winds down; also unblocks any wait.
	if (s->btTransport) byte_transport_mark_closed((ByteTransport*) s->btTransport);
	if (s->link) GbaNetLinkAbortWaits(s->link); // unblock a thread parked in the transport
	pthread_join(s->thread, NULL); // engine thread has fully stopped past this point
	// Per-console save write-back (§17): networked — only OUR local console is ours to keep
	// (the remote console's canonical save lives on the other phone); solo — this phone owns
	// both. Safe here (not before): the engine thread that was mutating the cores has joined.
	// Skipped entirely if the session ended via desync-abort (netState==5): that state is
	// known-diverged garbage, not a real save, and must never overwrite the player's actual
	// progress (found live 2026-12-18 — a diverged session's write-back was contaminating the
	// NEXT session's "fresh" starting data, compounding the original problem on every retry).
	if (atomic_load(&s->netState) == 5) {
		// desynced: leave whatever save already existed on disk untouched.
	} else if (s->link) {
		writeback_save(s->eng, s->role, s->role == 0 ? s->saveA : s->saveB);
	} else if (s->eng) {
		writeback_save(s->eng, 0, s->saveA);
		writeback_save(s->eng, 1, s->saveB);
	}
	if (s->link) GbaNetLinkStop(s->link);
	if (s->btTransport) byte_transport_destroy((ByteTransport*) s->btTransport); // after the net thread joined + pump stopped
	if (s->audio) audio_backend_destroy(s->audio); // thread already tore down the stream + resampler
	gba_together_destroy(s->eng);
	pthread_mutex_destroy(&s->videoMtx);
	pthread_mutex_destroy(&s->rqMtx);
	free(s->romA); free(s->saveA); free(s->romB); free(s->saveB); free(s->host); free(s->name);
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
GBA_API GbaTogetherSession* gba_together_session_start_net(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int role, const char* host, int port,
		uint32_t appVersion, const char* name, int inputDelay) {
	(void) romA; (void) saveA; (void) romB; (void) saveB; (void) role; (void) host; (void) port;
	(void) appVersion; (void) name; (void) inputDelay; return NULL;
}
GBA_API GbaTogetherSession* gba_together_session_start_net_bt(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int role, uint32_t appVersion, const char* name,
		int inputDelay) {
	(void) romA; (void) saveA; (void) romB; (void) saveB; (void) role;
	(void) appVersion; (void) name; (void) inputDelay; return NULL;
}
GBA_API int64_t gba_together_session_bt_transport(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API int gba_together_session_net_state(GbaTogetherSession* s) { (void) s; return 3; }
GBA_API int gba_together_session_rtt_ms(GbaTogetherSession* s) { (void) s; return -1; }
GBA_API int gba_together_session_delay(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API uint32_t gba_together_session_worst_us(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API uint32_t gba_together_session_avg_us(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API uint32_t gba_together_session_hash_checks(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API uint32_t gba_together_session_desyncs(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API uint64_t gba_together_session_local_hash(GbaTogetherSession* s, uint32_t* frame) { (void) s; if (frame) *frame = 0; return 0; }
GBA_API const char* gba_together_session_partner_name(GbaTogetherSession* s) { (void) s; return ""; }
GBA_API void gba_together_session_stop(GbaTogetherSession* s) { (void) s; }
GBA_API void gba_together_session_set_keys(GbaTogetherSession* s, uint32_t keys) { (void) s; (void) keys; }
GBA_API void gba_together_session_feed_remote(GbaTogetherSession* s, uint32_t frame, uint32_t keys) { (void) s; (void) frame; (void) keys; }
GBA_API const uint32_t* gba_together_session_acquire_frame(GbaTogetherSession* s, uint32_t* seq) { (void) s; if (seq) *seq = 0; return NULL; }
GBA_API uint32_t gba_together_session_head(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API uint32_t gba_together_session_confirmed(GbaTogetherSession* s) { (void) s; return 0; }
GBA_API uint32_t gba_together_session_rollbacks(GbaTogetherSession* s) { (void) s; return 0; }

#endif
