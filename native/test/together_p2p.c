// together_p2p.c — v2.2 Together netplay, Phase I1 FINAL: two real phones, real Wi-Fi.
//
// Each peer runs BOTH cores in-process (M1 local lockstep, §16.4) with input rollback
// (§16.5) and the mGBA lockstep event-leak workaround (§16.6, raw lockstep snapshot). The
// ONLY thing crossing the network is per-frame controller input, over a plain TCP socket
// (the existing Wi-Fi transport mechanism). Host = player 0 (drives console A, predicts B);
// join = player 1 (drives console B, predicts A); both simulate both consoles from the same
// two input streams, so they must stay bit-identical. Paced to 59.7 fps; measures sustained
// fps, worst-frame ms (two REAL cores + occasional resim), rollback rate, real RTT, and a
// periodic EWRAM+IWRAM cross-peer hash (desync tripwire).
//
// Cross-compiled for arm64 (native/bench_android), pushed to /data/local/tmp on both phones,
// run via adb shell:  host:  together_p2p host 0.0.0.0 47900 <rom> 60
//                     join:  together_p2p join <hostWifiIP> 47900 <rom> 60
// Supply your own ROM (NOT committed). Desktop: two processes over 127.0.0.1 to self-test.

#include <mgba/core/core.h>
#include <mgba/core/log.h>
#include <mgba/core/serialize.h>
#include <mgba/gba/core.h>
#include <mgba/core/lockstep.h>
#include <mgba/internal/gba/sio/lockstep.h>
#include <mgba-util/vfs.h>

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>

#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define SCREEN_W 240
#define SCREEN_H 160
#define RB_FLAGS (SAVESTATE_SAVEDATA | SAVESTATE_RTC)
#define RING 32
#define MAX_AHEAD 10        // cap speculation lead over confirmed-remote
#define HASH_EVERY 30       // cross-peer desync check cadence (frames)
#define FPS 59.727
#define FRAME_MS (1000.0 / FPS)

static void silent_log(struct mLogger* l, int c, enum mLogLevel v, const char* f, va_list a) {
	(void) l; (void) c; (void) v; (void) f; (void) a;
}
static struct mLogger gLog = { .log = silent_log };

static double now_ms(void) {
	struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double) ts.tv_sec * 1000.0 + (double) ts.tv_nsec / 1e6;
}
static void sleep_ms(double ms) {
	if (ms <= 0) return;
	struct timespec ts = { (time_t) (ms / 1000), (long) ((ms - (long) (ms / 1000) * 1000) * 1e6) };
	nanosleep(&ts, NULL);
}

// ---- the local lockstep pair (single-threaded cooperative, §16.1) ----------
typedef struct {
	int id; struct mCore* core; mColor video[SCREEN_W * SCREEN_H];
	struct GBASIOLockstepDriver drv; struct mLockstepUser user; bool asleep;
} Core;
typedef struct { struct GBASIOLockstepCoordinator coord; Core c[2]; } Pair;

static void coopSleep(struct mLockstepUser* u) { ((Core*) ((char*) u - offsetof(Core, user)))->asleep = true; }
static void coopWake(struct mLockstepUser* u) { ((Core*) ((char*) u - offsetof(Core, user)))->asleep = false; }
static int coopRequestedId(struct mLockstepUser* u) { return ((Core*) ((char*) u - offsetof(Core, user)))->id; }
static void coopIdChanged(struct mLockstepUser* u, int id) { (void) u; (void) id; }

static void run_one(Pair* p, uint32_t kA, uint32_t kB) {
	uint32_t b0 = p->c[0].core->frameCounter(p->c[0].core);
	uint32_t b1 = p->c[1].core->frameCounter(p->c[1].core);
	p->c[0].core->setKeys(p->c[0].core, kA & 0x3FF);
	p->c[1].core->setKeys(p->c[1].core, kB & 0x3FF);
	long guard = 0;
	for (;;) {
		bool lo0 = p->c[0].core->frameCounter(p->c[0].core) - b0 < 1;
		bool lo1 = p->c[1].core->frameCounter(p->c[1].core) - b1 < 1;
		if (!lo0 && !lo1) break;
		bool ran = false;
		for (int i = 0; i < 2; ++i) if (!p->c[i].asleep) { p->c[i].core->runLoop(p->c[i].core); ran = true; }
		if (!ran) p->c[0].core->runLoop(p->c[0].core);
		if (++guard > 50000000L) break;
	}
}
static struct mCore* make_core(const char* rom, mColor* video) {
	struct mCore* core = GBACoreCreate();
	if (!core || !core->init(core)) return NULL;
	mCoreInitConfig(core, NULL);
	struct VFile* vf = VFileOpen(rom, O_RDONLY);
	if (!vf || !core->loadROM(core, vf)) return NULL;
	core->setVideoBuffer(core, video, SCREEN_W);
	core->reset(core);
	return core;
}
static void save(struct mCore* core, uint8_t** buf, size_t* cap, size_t* len) {
	struct VFile* vf = VFileMemChunk(NULL, 0);
	mCoreSaveStateNamed(core, vf, RB_FLAGS);
	ssize_t sz = vf->size(vf);
	if ((size_t) sz > *cap) { *buf = realloc(*buf, (size_t) sz); *cap = (size_t) sz; }
	vf->seek(vf, 0, SEEK_SET); vf->read(vf, *buf, (size_t) sz); vf->close(vf);
	*len = (size_t) sz;
}
static void load(struct mCore* core, const uint8_t* buf, size_t len) {
	struct VFile* vf = VFileFromConstMemory(buf, len);
	mCoreLoadStateNamed(core, vf, SAVESTATE_RTC); vf->close(vf);
}
static uint64_t hash_ram(struct mCore* core) {
	uint64_t h = 1469598103934665603ULL;
	for (uint32_t a = 0x02000000u; a < 0x02040000u; a += 4) {
		uint32_t v = core->busRead32(core, a);
		for (int k = 0; k < 4; ++k) { h ^= (v >> (8 * k)) & 0xFF; h *= 1099511628211ULL; }
	}
	for (uint32_t a = 0x03000000u; a < 0x03008000u; a += 4) {
		uint32_t v = core->busRead32(core, a);
		for (int k = 0; k < 4; ++k) { h ^= (v >> (8 * k)) & 0xFF; h *= 1099511628211ULL; }
	}
	return h;
}
// mGBA lockstep event-leak workaround (§16.6): raw-snapshot/restore the live lockstep.
typedef struct {
	uint8_t coord[sizeof(struct GBASIOLockstepCoordinator)];
	uint8_t pl[2][sizeof(struct GBASIOLockstepPlayer)];
} LockRaw;
static struct GBASIOLockstepCoordinator* g_coord;
static struct GBASIOLockstepPlayer* g_pl[2];
static void lock_capture(LockRaw* r) {
	memcpy(r->coord, g_coord, sizeof(*g_coord));
	memcpy(r->pl[0], g_pl[0], sizeof(struct GBASIOLockstepPlayer));
	memcpy(r->pl[1], g_pl[1], sizeof(struct GBASIOLockstepPlayer));
}
static void lock_restore(const LockRaw* r) {
	memcpy(g_coord, r->coord, sizeof(*g_coord));
	memcpy(g_pl[0], r->pl[0], sizeof(struct GBASIOLockstepPlayer));
	memcpy(g_pl[1], r->pl[1], sizeof(struct GBASIOLockstepPlayer));
}
typedef struct { uint8_t* s0; size_t cap0, len0; uint8_t* s1; size_t cap1, len1; LockRaw lk; } Slot;
static void slot_save(Slot* r, Pair* p) {
	save(p->c[0].core, &r->s0, &r->cap0, &r->len0);
	save(p->c[1].core, &r->s1, &r->cap1, &r->len1);
	lock_capture(&r->lk);
}
static void slot_load(Slot* r, Pair* p) {
	load(p->c[0].core, r->s0, r->len0);
	load(p->c[1].core, r->s1, r->len1);
	lock_restore(&r->lk);
}

// ---- tiny TCP transport (the existing Wi-Fi transport = TCP over Wi-Fi) -----
static int g_sock = -1;
static int net_listen_accept(const char* bind_ip, int port) {
	int ls = socket(AF_INET, SOCK_STREAM, 0);
	int one = 1; setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons((uint16_t) port) };
	a.sin_addr.s_addr = (!bind_ip || !strcmp(bind_ip, "0.0.0.0")) ? INADDR_ANY : inet_addr(bind_ip);
	if (bind(ls, (struct sockaddr*) &a, sizeof(a)) || listen(ls, 1)) { perror("bind/listen"); return -1; }
	fprintf(stderr, "host: waiting for peer on port %d...\n", port);
	int fd = accept(ls, NULL, NULL); close(ls);
	return fd;
}
static int net_connect(const char* ip, int port) {
	int fd = socket(AF_INET, SOCK_STREAM, 0);
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons((uint16_t) port) };
	a.sin_addr.s_addr = inet_addr(ip);
	fprintf(stderr, "join: connecting to %s:%d...\n", ip, port);
	for (int i = 0; i < 100; ++i) { if (connect(fd, (struct sockaddr*) &a, sizeof(a)) == 0) return fd; sleep_ms(100); }
	perror("connect"); return -1;
}
static bool send_all(const void* buf, size_t n) {
	const uint8_t* p = buf; size_t off = 0;
	while (off < n) { ssize_t w = send(g_sock, p + off, n - off, MSG_NOSIGNAL); if (w <= 0) return false; off += (size_t) w; }
	return true;
}
// Message framing: 0x01 INPUT{frame u32, keys u16}; 0x02 HASH{frame u32, hA u64, hB u64}.
static void send_input(uint32_t frame, uint16_t keys) {
	uint8_t m[7]; m[0] = 1; memcpy(m + 1, &frame, 4); memcpy(m + 5, &keys, 2); send_all(m, 7);
}
static void send_hash(uint32_t frame, uint64_t hA, uint64_t hB) {
	uint8_t m[21]; m[0] = 2; memcpy(m + 1, &frame, 4); memcpy(m + 5, &hA, 8); memcpy(m + 13, &hB, 8); send_all(m, 21);
}

// Received remote state.
#define MAXN 4096
static uint16_t rin[MAXN]; static bool rgot[MAXN];
static uint64_t peerHA[MAXN], peerHB[MAXN]; static bool peerGot[MAXN];
static uint64_t myHA[MAXN], myHB[MAXN]; static bool myGot[MAXN], checked[MAXN];
static uint32_t confirmedRemote; // highest contiguous received remote frame + 1
static uint8_t rbuf[4096]; static size_t rlen;

static void drain_socket(void) {
	for (;;) {
		ssize_t n = recv(g_sock, rbuf + rlen, sizeof(rbuf) - rlen, 0);
		if (n > 0) { rlen += (size_t) n; }
		else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
		else { return; } // closed/error: let the loop time out
		// parse complete messages
		size_t off = 0;
		while (off < rlen) {
			uint8_t t = rbuf[off];
			size_t need = t == 1 ? 7 : t == 2 ? 21 : 0;
			if (need == 0) { rlen = 0; return; } // protocol error
			if (rlen - off < need) break;
			if (t == 1) {
				uint32_t f; uint16_t k; memcpy(&f, rbuf + off + 1, 4); memcpy(&k, rbuf + off + 5, 2);
				if (f < MAXN) { rin[f] = k; rgot[f] = true; }
			} else {
				uint32_t f; uint64_t ha, hb; memcpy(&f, rbuf + off + 1, 4);
				memcpy(&ha, rbuf + off + 5, 8); memcpy(&hb, rbuf + off + 13, 8);
				if (f < MAXN) { peerHA[f] = ha; peerHB[f] = hb; peerGot[f] = true; }
			}
			off += need;
		}
		if (off > 0) { memmove(rbuf, rbuf + off, rlen - off); rlen -= off; }
	}
	while (confirmedRemote < MAXN && rgot[confirmedRemote]) confirmedRemote++;
}

static uint32_t lcg(uint32_t* s) { *s = *s * 1664525u + 1013904223u; return *s; }
static int cmp_d(const void* a, const void* b) { double x = *(const double*) a, y = *(const double*) b; return x < y ? -1 : x > y ? 1 : 0; }

int main(int argc, char** argv) {
	setvbuf(stdout, NULL, _IONBF, 0);
	mLogSetDefaultLogger(&gLog);
	if (argc < 5) { fprintf(stderr, "usage: %s host|join <ip> <port> <rom> [seconds]\n", argv[0]); return 2; }
	bool host = !strcmp(argv[1], "host");
	const char* ip = argv[2]; int port = atoi(argv[3]); const char* rom = argv[4];
	int seconds = argc >= 6 ? atoi(argv[5]) : 60;
	int N = (int) (seconds * FPS); if (N > MAXN) N = MAXN;

	g_sock = host ? net_listen_accept(ip, port) : net_connect(ip, port);
	if (g_sock < 0) return 2;
	int one = 1; setsockopt(g_sock, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

	// RTT ping-pong (host pings, join echoes).
	double rtt = 0;
	if (host) {
		double t0 = now_ms(); uint8_t b = 0xAA; send_all(&b, 1);
		uint8_t r; while (recv(g_sock, &r, 1, 0) != 1) {} rtt = now_ms() - t0;
		send_all(&b, 1); // go
	} else {
		uint8_t r; while (recv(g_sock, &r, 1, 0) != 1) {} send_all(&r, 1); // echo
		while (recv(g_sock, &r, 1, 0) != 1) {} // go
	}
	fcntl(g_sock, F_SETFL, O_NONBLOCK);
	printf("=== Together Phase I1 P2P (%s) rom=%s %ds ===\n", host ? "host/player0" : "join/player1", rom, seconds);
	if (host) printf("    measured RTT: %.1f ms\n", rtt);

	// Build the local lockstep pair with the real ROM.
	Pair* p = calloc(1, sizeof(*p));
	GBASIOLockstepCoordinatorInit(&p->coord);
	for (int i = 0; i < 2; ++i) {
		Core* c = &p->c[i]; c->id = i;
		c->core = make_core(rom, c->video);
		if (!c->core) { fprintf(stderr, "ROM load failed: %s\n", rom); return 2; }
		c->user.sleep = coopSleep; c->user.wake = coopWake;
		c->user.requestedId = coopRequestedId; c->user.playerIdChanged = coopIdChanged;
		GBASIOLockstepDriverCreate(&c->drv, &c->user);
		GBASIOLockstepCoordinatorAttach(&p->coord, &c->drv);
		c->core->setPeripheral(c->core, mPERIPH_GBA_LINK_PORT, &c->drv.d);
	}
	g_coord = &p->coord;
	for (int i = 0; i < 2; ++i) g_pl[i] = TableLookup(&p->coord.players, p->c[i].drv.lockstepId);

	// Identical warmup on both phones (same ROM + zero input) → identical start state.
	for (int f = 0; f < 180; ++f) run_one(p, 0, 0);
	// Baseline snapshot for a rollback that reaches frame 0.
	uint8_t *w0 = NULL, *w1 = NULL; size_t wc0 = 0, wl0 = 0, wc1 = 0, wl1 = 0;
	save(p->c[0].core, &w0, &wc0, &wl0); save(p->c[1].core, &w1, &wc1, &wl1);
	LockRaw wlk; lock_capture(&wlk);

	// Each phone generates its OWN local player's input stream (deterministic per role so
	// both ends agree on what was pressed); console A = inputA (player0), B = inputB (player1).
	static uint16_t localIn[MAXN]; uint32_t rng = host ? 0xA11CE : 0xB0B;
	{ uint16_t cur = 0; for (int i = 0; i < N; ++i) { if (lcg(&rng) % 100 < 12) cur = (uint16_t) (lcg(&rng) & 0x3FF); localIn[i] = cur; } }

	static Slot ring[RING]; static uint16_t used[MAXN]; static double frameMs[MAXN];
	uint32_t rollbacks = 0; uint64_t resimFrames = 0; uint32_t stalls = 0;
	int desyncAt = -1; uint32_t hashChecks = 0;
	int head = 0;        // next frame to simulate
	int lastConfirmed = -1;

	double worst = 0; int nmeasured = 0;
	double startWall = now_ms();
	while (head < N) {
		double t0 = now_ms();
		// 1. send our input for `head`, then take in whatever arrived.
		send_input((uint32_t) head, localIn[head]);
		drain_socket();
		// 2. stall if too far ahead of confirmed remote (bounded speculation).
		if ((uint32_t) head > confirmedRemote + MAX_AHEAD) {
			stalls++;
			double busy = now_ms() - t0;
			sleep_ms(FRAME_MS - busy);
			continue;
		}
		// 3. simulate frame `head` with local + predicted/known remote.
		uint16_t rem = rgot[head] ? rin[head] : (confirmedRemote > 0 ? rin[confirmedRemote - 1] : 0);
		uint16_t kA = host ? localIn[head] : rem;
		uint16_t kB = host ? rem : localIn[head];
		run_one(p, kA, kB);
		slot_save(&ring[head % RING], p);
		used[head] = rem;
		int simd = head; head++;

		// 4. confirm newly-arrived remote frames; rollback on mispredict.
		while (lastConfirmed + 1 < head && rgot[lastConfirmed + 1]) {
			int f = lastConfirmed + 1;
			if (used[f] != rin[f]) {
				rollbacks++;
				if (f == 0) { load(p->c[0].core, w0, wl0); load(p->c[1].core, w1, wl1); lock_restore(&wlk); }
				else slot_load(&ring[(f - 1) % RING], p);
				int oldHead = head; head = f;
				while (head < oldHead) {
					uint16_t r = rgot[head] ? rin[head] : rin[f];
					uint16_t a = host ? localIn[head] : r, b = host ? r : localIn[head];
					run_one(p, a, b); slot_save(&ring[head % RING], p); used[head] = r; resimFrames++; head++;
				}
			}
			lastConfirmed = f;
			// 5. periodic cross-peer desync check on a confirmed frame: record our committed
			// EWRAM+IWRAM hashes for f and send them; comparison happens in the sweep below.
			if (f % HASH_EVERY == 0) {
				slot_load(&ring[f % RING], p);
				myHA[f] = hash_ram(p->c[0].core); myHB[f] = hash_ram(p->c[1].core); myGot[f] = true;
				slot_load(&ring[(head - 1) % RING], p); // back to speculative head
				send_hash((uint32_t) f, myHA[f], myHB[f]);
			}
		}
		// Compare any frames where BOTH our hash and the peer's are now in hand.
		for (int f = 0; f <= lastConfirmed; f += HASH_EVERY) {
			if (myGot[f] && peerGot[f] && !checked[f]) {
				checked[f] = true; hashChecks++;
				if ((myHA[f] != peerHA[f] || myHB[f] != peerHB[f]) && desyncAt < 0) desyncAt = f;
			}
		}
		(void) simd;

		double dt = now_ms() - t0;
		frameMs[nmeasured++] = dt; if (dt > worst) worst = dt;
		sleep_ms(FRAME_MS - dt);
	}
	double wall = now_ms() - startWall;

	// drain a moment so the peer's last hashes arrive, and compare them.
	for (int i = 0; i < 40; ++i) {
		drain_socket();
		for (int f = 0; f <= lastConfirmed; f += HASH_EVERY) {
			if (myGot[f] && peerGot[f] && !checked[f]) {
				checked[f] = true; hashChecks++;
				if ((myHA[f] != peerHA[f] || myHB[f] != peerHB[f]) && desyncAt < 0) desyncAt = f;
			}
		}
		sleep_ms(5);
	}

	double sum = 0; for (int i = 0; i < nmeasured; ++i) sum += frameMs[i];
	double avg = nmeasured ? sum / nmeasured : 0;
	double* srt = malloc(sizeof(double) * (nmeasured ? nmeasured : 1));
	memcpy(srt, frameMs, sizeof(double) * nmeasured);
	qsort(srt, nmeasured, sizeof(double), cmp_d);
	double p99 = nmeasured ? srt[(int) (nmeasured * 0.99)] : 0;
	int over = 0; for (int i = 0; i < nmeasured; ++i) if (frameMs[i] > 16.7) over++;
	double achievedFps = wall > 0 ? nmeasured / (wall / 1000.0) : 0;

	printf("\n--- RESULT (%s, %d frames, %.1fs wall) ---\n", host ? "host" : "join", nmeasured, wall / 1000.0);
	if (host) printf("  measured RTT: %.1f ms\n", rtt);
	printf("  work per frame ms: avg %.2f  p99 %.2f  worst %.2f\n", avg, p99, worst);
	printf("  achieved fps: %.1f / %.1f   frames over 16.7ms work: %d (%.1f%%)\n",
			achievedFps, FPS, over, nmeasured ? 100.0 * over / nmeasured : 0);
	printf("  rollbacks: %u (%.1f%%); resim frames: %llu; stalls: %u\n",
			rollbacks, nmeasured ? 100.0 * rollbacks / nmeasured : 0, (unsigned long long) resimFrames, stalls);
	printf("  cross-peer hash checks: %u; BIT-IDENTICAL: %s%s\n", hashChecks,
			desyncAt < 0 ? "YES" : "NO", desyncAt < 0 ? "" : " (first desync frame shown)");
	if (desyncAt >= 0) printf("  !! DESYNC at frame %d\n", desyncAt);
	printf("done\n");
	close(g_sock);
	return desyncAt < 0 ? 0 : 1;
}
