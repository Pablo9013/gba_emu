// bt_transport_test.c — BT1 item 2: the link protocol over a NON-TCP byte transport.
//
// Proves the transport abstraction (struct NetTransport) carries the full link protocol
// — HELLO handshake, TRANSFER/ACK, keep-alives, liveness/disconnect — over the generic
// byte-ring transport (the same one the Kotlin RFCOMM pump will feed), at Bluetooth-like
// latency. Two GbaNetLinks (host + guest) are started over two ByteTransports; a pump
// thread shuttles bytes between them with a fixed one-way delay + jitter (in order — a
// stream transport never reorders). We then:
//   - confirm both reach READY (handshake survived the latency),
//   - run N transfers host→guest with the guest echoing a transform, and verify every
//     ACK round-trips bit-exact (zero mismatches = the transport didn't corrupt/drop),
//   - drop the transport and confirm both links detect the loss in well under 2 s.
// Run at 20 / 40 / 80 ms RTT + jitter. Desktop-only; compiles gba_link_net.c directly
// (its BT1 internals aren't exported from libgbabridge). Build: -DGBA_BRIDGE_TESTS=ON.

#include "../gba_link_net.h"
#include "../gba_link_net_internal.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int failures = 0;
#define CHECK(c, m) do { if (c) printf("  ok   %s\n", m); else { printf("  FAIL %s\n", m); ++failures; } } while (0)

static int64_t now_ms(void) {
	struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t) ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
static void sleep_ms(int ms) { struct timespec ts = { ms / 1000, (long) (ms % 1000) * 1000000L }; nanosleep(&ts, NULL); }

// --- delay/jitter pump: moves bytes A.out→B.in and B.out→A.in, in order --------
#define CHUNKS 256
#define CHUNKSZ 1024
struct TimedChunk { int64_t deliver; uint32_t len; uint8_t data[CHUNKSZ]; };
struct Dir { // one direction of the pump
	ByteTransport* from;
	ByteTransport* to;
	struct TimedChunk q[CHUNKS];
	int head, tail;
	int64_t lastDeliver; // keeps deliver times monotonic (jitter without reordering)
	uint32_t rng;
};
struct Pump {
	struct Dir ab, ba;
	int onewayMs, jitterMs;
	_Atomic bool running;
	pthread_t th;
};

static uint32_t lcg(uint32_t* s) { *s = *s * 1664525u + 1013904223u; return *s; }

static void dir_pull(struct Dir* d, int onewayMs, int jitterMs) {
	uint8_t buf[CHUNKSZ];
	uint32_t n = byte_transport_pop_out(d->from, buf, sizeof(buf));
	if (n == 0) return;
	int next = (d->tail + 1) % CHUNKS;
	if (next == d->head) return; // queue full (shouldn't happen at these sizes)
	int64_t base = now_ms() + onewayMs;
	int64_t jit = jitterMs ? (int64_t) (lcg(&d->rng) % (uint32_t) (jitterMs + 1)) : 0;
	int64_t deliver = (base > d->lastDeliver ? base : d->lastDeliver) + jit;
	d->lastDeliver = deliver;
	struct TimedChunk* c = &d->q[d->tail];
	c->deliver = deliver; c->len = n; memcpy(c->data, buf, n);
	d->tail = next;
}
static void dir_deliver(struct Dir* d) {
	int64_t t = now_ms();
	while (d->head != d->tail && d->q[d->head].deliver <= t) {
		struct TimedChunk* c = &d->q[d->head];
		uint32_t off = 0;
		while (off < c->len) { // push the whole chunk (ring is large; retry if momentarily full)
			uint32_t w = byte_transport_push_in(d->to, c->data + off, c->len - off);
			if (w == 0) { sleep_ms(1); continue; }
			off += w;
		}
		d->head = (d->head + 1) % CHUNKS;
	}
}
static void* pump_main(void* arg) {
	struct Pump* p = arg;
	while (atomic_load(&p->running)) {
		dir_pull(&p->ab, p->onewayMs, p->jitterMs);
		dir_pull(&p->ba, p->onewayMs, p->jitterMs);
		dir_deliver(&p->ab);
		dir_deliver(&p->ba);
		sleep_ms(1);
	}
	return NULL;
}

// --- guest echo thread: reply to each TRANSFER with a transform of its data ------
#define ECHO_XOR 0xA5A5A5A5u
struct Echo { GbaNetLink* link; _Atomic bool running; pthread_t th; };
static void* echo_main(void* arg) {
	struct Echo* e = arg;
	while (atomic_load(&e->running)) {
		struct GbaNetTransfer t;
		if (GbaNetLinkPollTransfer(e->link, &t)) {
			GbaNetLinkSendAck(e->link, t.seq, t.data ^ ECHO_XOR, t.frame);
		} else {
			sleep_ms(1);
		}
	}
	return NULL;
}

static int wait_ready(GbaNetLink* a, GbaNetLink* b, int timeoutMs) {
	for (int i = 0; i < timeoutMs / 10; ++i) {
		if (GbaNetLinkState(a) == GBA_NET_READY && GbaNetLinkState(b) == GBA_NET_READY) return 1;
		if (GbaNetLinkState(a) == GBA_NET_LOST || GbaNetLinkState(b) == GBA_NET_LOST) return 0;
		sleep_ms(10);
	}
	return 0;
}

static void run_scenario(int rttMs, int jitterMs, int nTransfers) {
	printf("--- simulated Bluetooth transport: RTT %dms (jitter %dms), %d transfers ---\n",
			rttMs, jitterMs, nTransfers);
	ByteTransport* a = byte_transport_create();
	ByteTransport* b = byte_transport_create();
	if (!a || !b) { CHECK(0, "create byte transports"); return; }

	struct Pump* pump = calloc(1, sizeof(*pump)); // ~0.5 MB: heap, not the stack
	if (!pump) { CHECK(0, "alloc pump"); return; }
	pump->ab.from = a; pump->ab.to = b; pump->ab.rng = 0x1234u + (uint32_t) rttMs;
	pump->ba.from = b; pump->ba.to = a; pump->ba.rng = 0x9876u + (uint32_t) rttMs;
	pump->onewayMs = rttMs / 2; pump->jitterMs = jitterMs;
	atomic_store(&pump->running, true);
	pthread_create(&pump->th, NULL, pump_main, pump);

	GbaNetLink* host = GbaNetLinkStartWithTransport(GBA_NET_HOST, 1, "host-sim", byte_transport_net(a));
	GbaNetLink* guest = GbaNetLinkStartWithTransport(GBA_NET_GUEST, 1, "guest-sim", byte_transport_net(b));
	if (!host || !guest) { CHECK(0, "start links over transport"); return; }

	int ready = wait_ready(host, guest, 5000);
	CHECK(ready, "both reach READY (HELLO handshake over the simulated BT transport)");

	int mism = 0, acked = 0;
	if (ready) {
		struct Echo echo = { .link = guest };
		atomic_store(&echo.running, true);
		pthread_create(&echo.th, NULL, echo_main, &echo);

		for (int i = 0; i < nTransfers; ++i) {
			uint32_t data = (uint32_t) (i * 2654435761u) & 0xFFFFu; // MULTI: low 16 meaningful
			GbaNetLinkSendTransfer(host, (uint32_t) i, GBA_NET_MODE_MULTI, data, (uint32_t) i, 0);
			uint32_t out = 0; uint32_t frame = 0;
			if (!GbaNetLinkWaitAck(host, (uint32_t) i, &out, &frame)) { mism++; break; }
			acked++;
			if (out != (data ^ ECHO_XOR)) mism++;
		}
		atomic_store(&echo.running, false);
		pthread_join(echo.th, NULL);
		printf("       transfers acked %d/%d; mismatches %d\n", acked, nTransfers, mism);
		CHECK(acked == nTransfers, "every transfer round-tripped (no lost/stalled transfer)");
		CHECK(mism == 0, "every ACK is bit-exact (zero mismatches over the transport)");
	}

	// Disconnect: the medium drops → both pumps would mark their transport closed. The
	// links must notice (recv EOF) well within 2 s — not wait out the 5 s liveness.
	int64_t t0 = now_ms();
	byte_transport_mark_closed(a);
	byte_transport_mark_closed(b);
	int lost = 0;
	for (int i = 0; i < 400; ++i) { // up to 4 s, but expect < 2 s
		if (GbaNetLinkState(host) == GBA_NET_LOST && GbaNetLinkState(guest) == GBA_NET_LOST) { lost = 1; break; }
		sleep_ms(10);
	}
	int64_t dt = now_ms() - t0;
	printf("       disconnect detected in %lldms\n", (long long) dt);
	CHECK(lost, "both links detect the dropped transport");
	CHECK(lost && dt < 2000, "disconnect detected within 2 s");

	GbaNetLinkStop(host);
	GbaNetLinkStop(guest);
	atomic_store(&pump->running, false);
	pthread_join(pump->th, NULL);
	free(pump);
	byte_transport_destroy(a);
	byte_transport_destroy(b);
}

int main(void) {
	setvbuf(stdout, NULL, _IONBF, 0);
	run_scenario(20, 5, 40);
	run_scenario(40, 10, 40);
	run_scenario(80, 20, 30);
	printf(failures ? "\n%d check(s) failed\n" : "\nall checks passed\n", failures);
	return failures ? 1 : 0;
}
