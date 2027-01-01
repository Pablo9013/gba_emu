// together_bridge_p2p.c — v2.2 I2.3b: verify the PRODUCTION bridge networked path
// (gba_together_session_start_net) end-to-end over real Wi-Fi, headless.
//
// Each endpoint starts a real networked Together session via the shipping bridge API — the
// same code path the app uses — pointed at the other endpoint. Inputs cross the real
// GbaNetLink transport; the bridge runs both consoles, measures RTT for the adaptive delay,
// and exchanges committed-state hashes as a desync tripwire. This driver just feeds a churn
// of local inputs (so mispredicts/rollbacks occur) and, after N seconds, reports the bridge's
// counters: sustained fps, per-frame work (avg/worst), rollback rate, RTT, delay, and
// bit-identity (desyncs across the hash checks).
//
// Cross-compiled for arm64 (native/bench_android) and x86-64 (desktop/WSL). Run:
//   host:  together_bridge_p2p host 0.0.0.0 <port> <rom> 60
//   join:  together_bridge_p2p join <hostWifiIP> <port> <rom> 60
// Supply your own ROM (NOT committed). Loopback self-test: two processes on 127.0.0.1.

#include <mgba/core/log.h>

#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// Shipping bridge API (gba_together_bridge.c) — declared here so this driver needs no header.
typedef struct GbaTogetherSession GbaTogetherSession;
extern GbaTogetherSession* gba_together_session_start_net(const char* romA, const char* saveA,
		const char* romB, const char* saveB, int role, const char* host, int port,
		uint32_t appVersion, const char* name, int inputDelay);
extern void gba_together_session_stop(GbaTogetherSession*);
extern void gba_together_session_set_keys(GbaTogetherSession*, uint32_t);
extern int gba_together_session_net_state(GbaTogetherSession*);
extern uint32_t gba_together_session_head(GbaTogetherSession*);
extern uint32_t gba_together_session_rollbacks(GbaTogetherSession*);
extern int gba_together_session_rtt_ms(GbaTogetherSession*);
extern int gba_together_session_delay(GbaTogetherSession*);
extern uint32_t gba_together_session_worst_us(GbaTogetherSession*);
extern uint32_t gba_together_session_avg_us(GbaTogetherSession*);
extern uint32_t gba_together_session_hash_checks(GbaTogetherSession*);
extern uint32_t gba_together_session_desyncs(GbaTogetherSession*);
extern uint64_t gba_together_session_local_hash(GbaTogetherSession*, uint32_t* frame);
extern const char* gba_together_session_partner_name(GbaTogetherSession*);

#define APPVER 1u

static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

static double now_ms(void) {
	struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double) ts.tv_sec * 1000.0 + (double) ts.tv_nsec / 1e6;
}
static void sleep_ms(int ms) { struct timespec t = { ms / 1000, (long) (ms % 1000) * 1000000L }; nanosleep(&t, NULL); }
static uint32_t lcg(uint32_t* s) { *s = *s * 1664525u + 1013904223u; return *s; }

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 7) { fprintf(stderr, "usage: %s host|join <ip> <port> <romA> <romB> <seconds> [saveA] [saveB]\n", argv[0]); return 2; }
	bool host = !strcmp(argv[1], "host");
	const char* ip = argv[2];
	int port = atoi(argv[3]);
	const char* romA = argv[4];
	const char* romB = argv[5];
	int seconds = atoi(argv[6]);
	// Optional saveA/saveB: load real saves to reproduce the APP's with-save config exactly.
	const char* saveA = (argc >= 8 && argv[7][0]) ? argv[7] : NULL;
	const char* saveB = (argc >= 9 && argv[8][0]) ? argv[8] : NULL;
	int role = host ? 0 : 1;

	printf("=== Together I2.3b bridge P2P (%s) romA=%s romB=%s %ds saveA=%s saveB=%s ===\n",
			host ? "host/player0" : "join/player1", romA, romB, seconds,
			saveA ? saveA : "(none)", saveB ? saveB : "(none)");

	// Both endpoints must run the SAME (romA, romB) pair → consoles match cross-peer.
	GbaTogetherSession* s = gba_together_session_start_net(romA, saveA, romB, saveB, role,
			ip, port, APPVER, host ? "bridge-host" : "bridge-join", 0 /* adaptive delay */);
	if (!s) { fprintf(stderr, "start_net failed (release build? alloc?)\n"); return 2; }

	// Wait for the handshake + ROM-match check + RTT probe + engine warmup
	// (netState: 0 connecting -> 1 running, 2 rejected, 3 lost, 4 ROM mismatch).
	double t0 = now_ms();
	int st = 0;
	while ((st = gba_together_session_net_state(s)) == 0) {
		if (now_ms() - t0 > 20000) { fprintf(stderr, "timed out waiting for the peer\n"); gba_together_session_stop(s); return 2; }
		sleep_ms(20);
	}
	if (st != 1) {
		static const char* why[] = { "connecting", "running", "rejected (role/version)", "lost", "ROM MISMATCH" };
		fprintf(stderr, "session not running (state=%d: %s)\n", st, st >= 0 && st <= 4 ? why[st] : "?");
		gba_together_session_stop(s); return 2;
	}
	printf("    connected to \"%s\": RTT %d ms, input delay D=%d\n",
			gba_together_session_partner_name(s), gba_together_session_rtt_ms(s), gba_together_session_delay(s));

	// Diagnostic run: ZERO input on both ends (matches together_fingerprint exactly, so a
	// divergence here is purely the live/networked path). Print each new per-frame committed
	// hash so the two peers' sequences can be diffed to find the exact first live-divergence
	// frame. (void) lcg to keep it available without the input churn.
	(void) lcg;
	uint32_t head0 = gba_together_session_head(s);
	double wall0 = now_ms();
	double end = wall0 + seconds * 1000.0;
	uint32_t lastHashFrame = 0xFFFFFFFFu;
	while (now_ms() < end) {
		uint32_t hf;
		uint64_t h = gba_together_session_local_hash(s, &hf);
		if (hf != lastHashFrame) { lastHashFrame = hf; printf("frame %5u  hash %016llx\n", hf, (unsigned long long) h); }
		if (gba_together_session_net_state(s) != 1) { fprintf(stderr, "link state=%d mid-run\n", gba_together_session_net_state(s)); break; }
		sleep_ms(4);
	}
	double wall = (now_ms() - wall0) / 1000.0;
	uint32_t head1 = gba_together_session_head(s);
	uint32_t frames = head1 - head0;
	uint32_t rb = gba_together_session_rollbacks(s);
	uint32_t checks = gba_together_session_hash_checks(s);
	uint32_t desync = gba_together_session_desyncs(s);

	printf("\n--- RESULT (%s, %.1fs wall) ---\n", host ? "host" : "join", wall);
	printf("  RTT: %d ms;  input delay D=%d\n", gba_together_session_rtt_ms(s), gba_together_session_delay(s));
	printf("  sustained fps: %.1f / 59.7   (%u frames)\n", wall > 0 ? frames / wall : 0, frames);
	printf("  per-frame work: avg %.2f ms  worst %.2f ms\n",
			gba_together_session_avg_us(s) / 1000.0, gba_together_session_worst_us(s) / 1000.0);
	printf("  rollbacks: %u (%.1f%% of frames)\n", rb, frames ? 100.0 * rb / frames : 0);
	printf("  cross-peer hash checks: %u;  BIT-IDENTICAL: %s\n", checks,
			(checks > 0 && desync == 0) ? "YES" : (desync > 0 ? "NO" : "n/a (no checks yet)"));
	if (desync > 0) printf("  !! %u DESYNC(es)\n", desync);

	gba_together_session_stop(s);
	printf("done\n");
	return desync == 0 ? 0 : 1;
}
