// together_net_engine_test.c — v2.2 I2.3: the Together engine driven over the REAL
// Wi-Fi transport (GbaNetLink), not a simulated feed.
//
// Two gba_together engines (localPlayer 0 and 1) run the same two consoles. Each peer owns
// one end of a real GbaNetLink (host + guest over loopback TCP) and exchanges per-frame
// controller inputs through the transport's word channel — exactly as gba_together_bridge.c
// does on-device. The main thread drives both peers unpaced, so it races ahead of word
// delivery (the transport runs on its own net thread), forcing predictions + rollbacks. The
// test asserts the two peers stay BIT-IDENTICAL (committed EWRAM+IWRAM hash) at every frame
// both confirmed, with rollbacks actually exercised and no hang. Uses the keylink ROM (folds
// input into RAM, so a mispredict genuinely diverges — a real desync oracle).
//
// Build: part of GBA_BRIDGE_TESTS. Run:  together_net_engine_test keylink.gba [N]

#include "../gba_together.h"
#include "../gba_link_net.h"

#include <mgba/core/log.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#define PORT 47913
#define APPVER 1u

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)

static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

static uint32_t lcg(uint32_t* s) { *s = *s * 1664525u + 1013904223u; return *s; }
static void sleep_ms(int ms) { struct timespec t = { ms / 1000, (long) (ms % 1000) * 1000000L }; nanosleep(&t, NULL); }

// Bring up both ends of a real link over loopback; returns false if the handshake
// doesn't complete in time.
static bool links_up(GbaNetLink** host, GbaNetLink** guest) {
	*host = GbaNetLinkStart(GBA_NET_HOST, "127.0.0.1", PORT, APPVER, "hostA");
	if (!*host) return false;
	sleep_ms(400); // let the host reach listen() before the guest connects (no connect retry)
	*guest = GbaNetLinkStart(GBA_NET_GUEST, "127.0.0.1", PORT, APPVER, "guestB");
	if (!*guest) { GbaNetLinkStop(*host); return false; }
	for (int i = 0; i < 300; ++i) { // up to ~3s
		if (GbaNetLinkState(*host) == GBA_NET_READY && GbaNetLinkState(*guest) == GBA_NET_READY) return true;
		if (GbaNetLinkState(*host) == GBA_NET_REJECTED || GbaNetLinkState(*guest) == GBA_NET_REJECTED) break;
		sleep_ms(10);
	}
	return false;
}

static void run(const char* rom, int N, int D, int ratePct) {
	printf("--- engine two-peer over real transport: N=%d delay=%d mispredict~%d%% ---\n", N, D, ratePct);
	GbaNetLink *linkA = NULL, *linkB = NULL;
	if (!links_up(&linkA, &linkB)) { CHECK(0, "link handshake (both READY)"); if (linkA) GbaNetLinkStop(linkA); if (linkB) GbaNetLinkStop(linkB); return; }

	GbaTogether* A = gba_together_create(rom, NULL, rom, NULL, 0, D);
	GbaTogether* B = gba_together_create(rom, NULL, rom, NULL, 1, D);
	if (!A || !B) { CHECK(0, "create both engine peers"); goto cleanup; }

	uint16_t* inA = malloc(sizeof(uint16_t) * N);
	uint16_t* inB = malloc(sizeof(uint16_t) * N);
	uint64_t* hA = calloc(N, sizeof(uint64_t));
	uint64_t* hB = calloc(N, sizeof(uint64_t));
	char* gotA = calloc(N, 1);
	char* gotB = calloc(N, 1);
	uint32_t r1 = 0x1234, r2 = 0x9abc; uint16_t ca = 0, cb = 0;
	for (int i = 0; i < N; ++i) {
		if ((int) (lcg(&r1) % 100) < ratePct) ca = (uint16_t) (lcg(&r1) & 0x3FF);
		if ((int) (lcg(&r2) % 100) < ratePct) cb = (uint16_t) (lcg(&r2) & 0x3FF);
		inA[i] = ca; inB[i] = cb;
	}

	int headA = 0, headB = 0;         // next frame each peer will simulate
	uint32_t fetchA = 0, fetchB = 0;  // next remote frame each peer will pull from the channel
	uint32_t confA = 0, confB = 0;    // last-seen confirmed frontier (for hash capture)
	long idle = 0, stalls = 0;
	bool hung = false;

	while (headA < N || headB < N) {
		bool progressed = false;
		uint16_t w;

		// peer A: ingest B's inputs that arrived, step, publish A's input for the frame.
		while (GbaNetLinkGetWord(linkA, fetchA, &w)) { gba_together_add_remote_input(A, fetchA, w); fetchA++; }
		if (headA < N) {
			uint16_t k = inA[headA];
			if (gba_together_step(A, k) >= 0) { GbaNetLinkSendWord(linkA, (uint32_t) headA, k); headA++; progressed = true; }
			else stalls++;
		}
		uint32_t cA = gba_together_confirmed_frame(A);
		if (cA > confA) { uint32_t f = cA - 1; if (f < (uint32_t) N) { hA[f] = gba_together_committed_hash(A); gotA[f] = 1; } confA = cA; }

		// peer B: same, over its own link end.
		while (GbaNetLinkGetWord(linkB, fetchB, &w)) { gba_together_add_remote_input(B, fetchB, w); fetchB++; }
		if (headB < N) {
			uint16_t k = inB[headB];
			if (gba_together_step(B, k) >= 0) { GbaNetLinkSendWord(linkB, (uint32_t) headB, k); headB++; progressed = true; }
			else stalls++;
		}
		uint32_t cB = gba_together_confirmed_frame(B);
		if (cB > confB) { uint32_t f = cB - 1; if (f < (uint32_t) N) { hB[f] = gba_together_committed_hash(B); gotB[f] = 1; } confB = cB; }

		if (!progressed) {
			// both stalled waiting for the partner's words to be delivered by the net thread.
			sleep_ms(1);
			if (++idle > 5000) { hung = true; break; } // ~5s with no progress => stuck
		} else {
			idle = 0;
		}
	}

	int checks = 0, mism = 0;
	for (int f = 0; f < N; ++f) {
		if (gotA[f] && gotB[f]) { checks++; if (hA[f] != hB[f]) mism++; }
	}
	printf("       rollbacks A=%u B=%u; resim A=%llu B=%llu; checks=%d mism=%d stalls=%ld hung=%d\n",
			gba_together_rollbacks(A), gba_together_rollbacks(B),
			(unsigned long long) gba_together_resim_frames(A), (unsigned long long) gba_together_resim_frames(B),
			checks, mism, stalls, hung);
	CHECK(!hung, "no hang (ran to completion)");
	CHECK(checks > 0, "confirmed frames compared across the transport");
	CHECK(mism == 0, "two peers bit-identical at every confirmed frame");
	CHECK(gba_together_rollbacks(A) > 0 || ratePct == 0, "rollbacks exercised over the transport");

	free(inA); free(inB); free(hA); free(hB); free(gotA); free(gotB);
cleanup:
	if (A) gba_together_destroy(A);
	if (B) gba_together_destroy(B);
	GbaNetLinkStop(linkA);
	GbaNetLinkStop(linkB);
}

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 2) { fprintf(stderr, "usage: %s keylink.gba [N]\n", argv[0]); return 2; }
	int N = argc >= 3 ? atoi(argv[2]) : 180;
	printf("=== Together I2.3: engine driven over the real Wi-Fi transport ===\n");
	run(argv[1], N, 3, 5);
	run(argv[1], N, 3, 20);
	run(argv[1], N, 4, 50);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
