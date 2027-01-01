// gba_link_net.c — TCP transport for the emulated link cable (v2.0 M2).
// See gba_link_net.h and docs/link-protocol.md §3–§7.

#ifndef _GNU_SOURCE
#define _GNU_SOURCE // getaddrinfo, MSG_NOSIGNAL (the CMake build also sets this)
#endif

#include "gba_link_net.h"
#include "gba_link_net_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h> // TCP_NODELAY
#include <arpa/inet.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#ifdef __ANDROID__
#include <android/log.h>
#endif

// One pending outgoing message (emulation thread fills, network thread sends).
// TRANSFER/ACK/KEEPALIVE/BYE are all small and fixed, so a tagged union is enough.
struct OutMsg {
	uint8_t type;
	uint32_t seq;
	uint8_t mode;
	uint32_t data;
	uint32_t frame;
	uint32_t cycle; // TRANSFER/KEEPALIVE: wrapping 32-bit emulated-cycle stamp / grant (§5)
	uint8_t reason; // BYE/HELLO_REJECT
	uint64_t hash;  // RBHASH: committed I/O-history hash (§13 rollback desync tripwire)
};

// Together (§17) streams one RBWORD (per-frame input) through here every emulated frame. A
// dropped word is permanently lost — there is no retry for this channel — so the two peers'
// simulations silently diverge from that exact frame with no error raised (found 2026-12-18:
// the old 64-slot cap could fill during nothing worse than a brief real-world network hiccup,
// ~1 second of backlog at 60fps). Sized generously enough that only a sustained outage could
// ever fill it — and a sustained outage is already caught explicitly by the 5s liveness
// timeout before this buffer could matter. See outbox_push: a genuine overflow now marks the
// link LOST (explicit failure) instead of silently dropping the message.
#define OUTBOX_CAP 4096
#define INBOX_CAP 64      // guest: pending incoming TRANSFERs
#define RECV_CAP 4096
#define NAME_CAP 256

// struct NetTransport is defined in gba_link_net_internal.h (shared with the BT bridge
// and the simulated-transport test).

struct GbaNetLink {
	enum GbaNetRole role;
	int port;
	char host[128];
	uint32_t appVersion;
	char name[NAME_CAP];

	pthread_t netThread;
	int sock;      // connected stream socket (-1 until connected; TCP transport)
	int listenSock;
	struct NetTransport transport; // byte stream the protocol runs over (set once connected)
	int wake[2];   // self-pipe: wake the poll() loop when the outbox gets a message

	// Shared state (mutex-guarded unless marked atomic).
	pthread_mutex_t mtx;
	pthread_cond_t ackCv; // host emulation thread waits here for an ACK

	struct OutMsg outbox[OUTBOX_CAP];
	int outHead, outTail;

	struct GbaNetTransfer inbox[INBOX_CAP]; // guest incoming TRANSFERs
	int inHead, inTail;

	// Single outstanding ACK slot (host sends transfer N and blocks until its
	// ACK; it never starts N+1 first, so one slot suffices).
	uint32_t ackSeq;
	uint32_t ackData;
	uint32_t ackFrame;
	bool ackReady;

	_Atomic int state;       // enum GbaNetState
	_Atomic int rttMs;       // -1 until first ACK
	_Atomic uint32_t peerFrame;
	_Atomic uint32_t myFrame; // net thread reads this for outgoing frame tags
	_Atomic uint32_t myCycle; // net thread reads this for keep-alive cycle grants (§5)
	_Atomic uint32_t peerGrant; // newest cycle the peer has granted us, wrapping (§5)
	pthread_cond_t grantCv;  // guest waits here at a grant boundary for the peer to advance
	_Atomic bool stopping;
	_Atomic bool abortWaits; // force WaitAck to return (detach, not a loss)

	// Handshake progress (mutex-guarded).
	bool sentHelloOk; // we validated the peer's HELLO and accepted it
	bool gotHelloOk;  // the peer accepted our HELLO
	char partner[NAME_CAP];

	// RTT timing (net thread only).
	int64_t transferSentMs; // when the current outstanding TRANSFER was sent

	// Synthetic ping load + RTT samples (§11, debug Link-test screen).
	_Atomic bool pingMode;
	uint32_t pingSeq;        // net thread only
	uint16_t rttSamples[2048]; // ring, mutex-guarded
	uint32_t rttWritten;    // total samples recorded (mutex-guarded)

	// v2.1 M3 rollback exchange (symmetric; each peer streams the words its core
	// produced, tagged by GLOBAL transfer index gi — TCP is in-order so gi arrives
	// monotonically). The net thread writes rbWord[gi % RB_WORD_RING] then publishes
	// rbRecvHi (release); the emu thread reads rbRecvHi (acquire) then the word.
	uint16_t rbWord[16384];
	_Atomic uint32_t rbRecvHi;        // highest received gi + 1 (0 = none yet)
	_Atomic uint64_t rbPeerHash;      // latest committed-I/O-history hash from the peer
	_Atomic uint32_t rbPeerHashFrame; // the frame that hash covers
	_Atomic uint32_t rbPeerHashSeq;   // increments on each new peer hash (so emu notices)
};

#define RTT_SAMPLE_CAP 2048
#define RB_WORD_RING 16384

// --- small helpers ----------------------------------------------------------

static int64_t now_ms(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t) ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void put_u16(uint8_t* p, uint16_t v) { p[0] = v; p[1] = v >> 8; }
static void put_u32(uint8_t* p, uint32_t v) { p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24; }
static uint16_t get_u16(const uint8_t* p) { return p[0] | (p[1] << 8); }
static uint32_t get_u32(const uint8_t* p) { return (uint32_t) p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t) p[3] << 24); }

// Records a cycle grant from the peer (TRANSFER/KEEPALIVE) and wakes a guest that
// is parked at the grant boundary. Cycles wrap, so advance only on a wrap-aware
// forward step; grants arrive in TCP order so this never moves backward in practice.
static void note_grant(GbaNetLink* link, uint32_t cycle) {
	uint32_t cur = atomic_load(&link->peerGrant);
	if ((int32_t) (cycle - cur) > 0) {
		atomic_store(&link->peerGrant, cycle);
	}
	pthread_mutex_lock(&link->mtx);
	pthread_cond_broadcast(&link->grantCv);
	pthread_mutex_unlock(&link->mtx);
}

static void set_state(GbaNetLink* link, enum GbaNetState s) {
	atomic_store(&link->state, s);
}

// Marks the link terminally lost and wakes a host blocked in WaitAck.
static void mark_lost(GbaNetLink* link, const char* reason) {
#ifdef __ANDROID__
#	ifdef GBA_DEBUG_LOG
	__android_log_print(ANDROID_LOG_INFO, "gba.netlink",
			"role=%d LOST: %s (state was %d)", link->role, reason, atomic_load(&link->state));
#	endif
#else
	fprintf(stderr, "gba.netlink: role=%d LOST: %s\n", link->role, reason);
#endif
	int cur = atomic_load(&link->state);
	if (cur != GBA_NET_REJECTED) {
		set_state(link, GBA_NET_LOST);
	}
	pthread_mutex_lock(&link->mtx);
	pthread_cond_broadcast(&link->ackCv);
	pthread_cond_broadcast(&link->grantCv); // wake a guest parked at a grant boundary
	pthread_mutex_unlock(&link->mtx);
}

// --- outbox / inbox (thread-safe ring buffers) ------------------------------

static void outbox_push(GbaNetLink* link, const struct OutMsg* m) {
	pthread_mutex_lock(&link->mtx);
	int next = (link->outTail + 1) % OUTBOX_CAP;
	bool full = next == link->outHead;
	if (!full) {
		link->outbox[link->outTail] = *m;
		link->outTail = next;
	}
	pthread_mutex_unlock(&link->mtx);
	// Never silently drop: a full outbox after OUTBOX_CAP's generous sizing means the
	// connection is genuinely broken (the net thread can't keep up / the socket is stuck), not
	// a transient blip — treat it exactly like any other transport failure (explicit LOST),
	// not a silently corrupted input stream.
	if (full) { mark_lost(link, "outbox overflow (would have dropped a message)"); return; }
	uint8_t b = 1;
	ssize_t w = write(link->wake[1], &b, 1); // nudge the poll() loop
	(void) w;
}

static bool outbox_pop(GbaNetLink* link, struct OutMsg* out) {
	bool got = false;
	pthread_mutex_lock(&link->mtx);
	if (link->outHead != link->outTail) {
		*out = link->outbox[link->outHead];
		link->outHead = (link->outHead + 1) % OUTBOX_CAP;
		got = true;
	}
	pthread_mutex_unlock(&link->mtx);
	return got;
}

// --- transport abstraction (BT1) --------------------------------------------
// The link protocol (handshake / transfers / keep-alives / drift bound / liveness)
// runs over a plain byte stream. For Wi-Fi that stream is a TCP socket; for Bluetooth
// it is an RFCOMM socket owned by a Kotlin I/O thread, bridged to native code through
// byte ring buffers (see bt_transport_* / the JNI entry points below). A transport
// provides exactly four things (see `struct NetTransport` defined before GbaNetLink); the
// protocol loop uses only these, so it is identical for both. Establishing the connection
// is transport-specific (TCP connect/accept here; the Bluetooth socket is handed in
// already-connected by BT2).

// --- message send (network thread) ------------------------------------------

// Blocking write of the whole buffer to a raw fd; returns false on a socket error/FIN.
static bool send_all_fd(int fd, const uint8_t* buf, size_t len) {
	size_t off = 0;
	while (off < len) {
		ssize_t n = send(fd, buf + off, len - off, MSG_NOSIGNAL);
		if (n > 0) {
			off += (size_t) n;
		} else if (n < 0 && (errno == EINTR)) {
			continue;
		} else {
			return false;
		}
	}
	return true;
}

// TCP transport: the byte stream is link->sock, exactly as before BT1.
static int tcp_pollfd(void* c) { return ((GbaNetLink*) c)->sock; }
static ssize_t tcp_recv(void* c, uint8_t* b, size_t n) {
	return recv(((GbaNetLink*) c)->sock, b, n, 0);
}
static bool tcp_send_all(void* c, const uint8_t* b, size_t n) {
	return send_all_fd(((GbaNetLink*) c)->sock, b, n);
}
static void tcp_close(void* c) {
	int s = ((GbaNetLink*) c)->sock;
	if (s >= 0) { close(s); ((GbaNetLink*) c)->sock = -1; }
}

// Convenience wrappers so the protocol code reads the same as before.
static bool tx_send_all(GbaNetLink* link, const uint8_t* buf, size_t len) {
	return link->transport.send_all(link->transport.ctx, buf, len);
}

// --- generic byte-ring transport (BT1 item 1) -------------------------------
// Two lock-free SPSC byte rings (one each direction) bridge the net thread and an
// external pump. head/tail are free-running uint32 (wrap at 2^32); (tail - head) is the
// used count and is correct mod 2^32 as long as it never exceeds the capacity, which the
// write path enforces. Producer: load head (acquire) + tail (relaxed), copy, publish tail
// (release). Consumer: load tail (acquire) + head (relaxed), copy, publish head (release).
#define BT_RING_CAP 16384u
#define BT_RING_MASK (BT_RING_CAP - 1u)
typedef struct { _Atomic uint32_t head, tail; uint8_t buf[BT_RING_CAP]; } ByteRing;

static uint32_t ring_write(ByteRing* r, const uint8_t* src, uint32_t n) {
	uint32_t head = atomic_load_explicit(&r->head, memory_order_acquire);
	uint32_t tail = atomic_load_explicit(&r->tail, memory_order_relaxed);
	uint32_t space = BT_RING_CAP - (tail - head);
	if (n > space) n = space;
	for (uint32_t i = 0; i < n; ++i) r->buf[(tail + i) & BT_RING_MASK] = src[i];
	atomic_store_explicit(&r->tail, tail + n, memory_order_release);
	return n;
}
static uint32_t ring_read(ByteRing* r, uint8_t* dst, uint32_t n) {
	uint32_t tail = atomic_load_explicit(&r->tail, memory_order_acquire);
	uint32_t head = atomic_load_explicit(&r->head, memory_order_relaxed);
	uint32_t avail = tail - head;
	if (n > avail) n = avail;
	for (uint32_t i = 0; i < n; ++i) dst[i] = r->buf[(head + i) & BT_RING_MASK];
	atomic_store_explicit(&r->head, head + n, memory_order_release);
	return n;
}

struct ByteTransport {
	ByteRing in;    // external -> net thread (drained by recv)
	ByteRing out;   // net thread -> external (filled by send_all)
	int inPipe[2];  // net thread polls inPipe[0]; external nudges inPipe[1] on inbound
	int outPipe[2]; // external polls outPipe[0]; net thread nudges outPipe[1] on outbound
	_Atomic bool closed;
};

static void pipe_nudge(int fd) { uint8_t b = 1; ssize_t w = write(fd, &b, 1); (void) w; }
static void pipe_drain(int fd) { uint8_t d[64]; while (read(fd, d, sizeof(d)) > 0) { } }

static int byte_pollfd(void* c) { return ((ByteTransport*) c)->inPipe[0]; }

static ssize_t byte_recv(void* c, uint8_t* buf, size_t n) {
	ByteTransport* t = c;
	pipe_drain(t->inPipe[0]); // drain wake BEFORE reading the ring (no lost wakeups)
	uint32_t cap = n > 0x100000u ? 0x100000u : (uint32_t) n;
	uint32_t got = ring_read(&t->in, buf, cap);
	if (got > 0) return (ssize_t) got;
	if (atomic_load(&t->closed)) return 0;      // closed + drained → EOF → disconnect
	errno = EAGAIN; return -1;                    // none now, still open
}

static bool byte_send_all(void* c, const uint8_t* buf, size_t len) {
	ByteTransport* t = c;
	size_t off = 0;
	int spins = 0;
	while (off < len) {
		if (atomic_load(&t->closed)) return false;
		uint32_t w = ring_write(&t->out, buf + off, (uint32_t) (len - off));
		if (w > 0) { off += w; pipe_nudge(t->outPipe[1]); spins = 0; }
		else if (++spins > 25000) { return false; } // ~5s of back-pressure: treat as error
		else { struct timespec ts = { 0, 200000 }; nanosleep(&ts, NULL); } // 0.2 ms
	}
	return true;
}

static void byte_close(void* c) {
	ByteTransport* t = c;
	atomic_store(&t->closed, true);
	pipe_nudge(t->outPipe[1]); // wake the external consumer so it notices the close
}

ByteTransport* byte_transport_create(void) {
	ByteTransport* t = calloc(1, sizeof(*t));
	if (!t) return NULL;
	if (pipe(t->inPipe) != 0) { free(t); return NULL; }
	if (pipe(t->outPipe) != 0) { close(t->inPipe[0]); close(t->inPipe[1]); free(t); return NULL; }
	for (int i = 0; i < 2; ++i) {
		fcntl(t->inPipe[i], F_SETFL, O_NONBLOCK);
		fcntl(t->outPipe[i], F_SETFL, O_NONBLOCK);
	}
	return t;
}

void byte_transport_destroy(ByteTransport* t) {
	if (!t) return;
	close(t->inPipe[0]); close(t->inPipe[1]);
	close(t->outPipe[0]); close(t->outPipe[1]);
	free(t);
}

struct NetTransport byte_transport_net(ByteTransport* t) {
	return (struct NetTransport){ .ctx = t, .pollfd = byte_pollfd, .recv = byte_recv,
			.send_all = byte_send_all, .close = byte_close };
}

uint32_t byte_transport_push_in(ByteTransport* t, const uint8_t* src, uint32_t n) {
	uint32_t w = ring_write(&t->in, src, n);
	if (w > 0) pipe_nudge(t->inPipe[1]); // wake the net thread
	return w;
}
uint32_t byte_transport_pop_out(ByteTransport* t, uint8_t* dst, uint32_t n) {
	pipe_drain(t->outPipe[0]);
	return ring_read(&t->out, dst, n);
}
int byte_transport_out_pollfd(ByteTransport* t) { return t->outPipe[0]; }
void byte_transport_mark_closed(ByteTransport* t) {
	atomic_store(&t->closed, true);
	pipe_nudge(t->inPipe[1]); // wake the net thread so recv returns EOF
}

static bool send_hello(GbaNetLink* link) {
	uint8_t buf[9 + NAME_CAP];
	size_t nameLen = strlen(link->name);
	if (nameLen > 255) nameLen = 255;
	buf[0] = GBA_NET_MSG_HELLO;
	put_u16(buf + 1, GBA_NET_PROTOCOL_VERSION);
	put_u32(buf + 3, link->appVersion);
	buf[7] = (uint8_t) link->role;
	buf[8] = (uint8_t) nameLen;
	memcpy(buf + 9, link->name, nameLen);
	return tx_send_all(link, buf, 9 + nameLen);
}

// Encodes and sends one queued OutMsg. Records RTT send time for a TRANSFER.
static bool send_outmsg(GbaNetLink* link, const struct OutMsg* m) {
	uint8_t buf[24];
	size_t len = 0;
	switch (m->type) {
	case GBA_NET_MSG_TRANSFER:
		buf[0] = m->type;
		put_u32(buf + 1, m->seq);
		buf[5] = m->mode;
		put_u32(buf + 6, m->data);
		put_u32(buf + 10, m->frame);
		put_u32(buf + 14, m->cycle);
		len = 18;
		link->transferSentMs = now_ms();
		break;
	case GBA_NET_MSG_TRANSFER_ACK:
		buf[0] = m->type;
		put_u32(buf + 1, m->seq);
		put_u32(buf + 5, m->data);
		put_u32(buf + 9, m->frame);
		len = 13;
		break;
	case GBA_NET_MSG_RBWORD: // {gi (seq), word (low 16 of data)}
		buf[0] = m->type;
		put_u32(buf + 1, m->seq);
		put_u16(buf + 5, (uint16_t) m->data);
		len = 7;
		break;
	case GBA_NET_MSG_RBHASH: // {frame, hash (64-bit)}
		buf[0] = m->type;
		put_u32(buf + 1, m->frame);
		put_u32(buf + 5, (uint32_t) m->hash);
		put_u32(buf + 9, (uint32_t) (m->hash >> 32));
		len = 13;
		break;
	case GBA_NET_MSG_KEEPALIVE:
		buf[0] = m->type;
		put_u32(buf + 1, m->frame);
		put_u32(buf + 5, m->cycle);
		len = 9;
		break;
	case GBA_NET_MSG_BYE:
		buf[0] = m->type;
		buf[1] = m->reason;
		len = 2;
		break;
	default:
		return true;
	}
	return tx_send_all(link, buf, len);
}

// --- message parse (network thread) -----------------------------------------

// Bytes a message of this type needs given what's buffered, or 0 if we need more
// bytes before its length is even known, or -1 for an unknown type.
static int msg_needed(const uint8_t* buf, size_t avail) {
	switch (buf[0]) {
	case GBA_NET_MSG_HELLO_OK:     return 1;
	case GBA_NET_MSG_HELLO_REJECT: return 2;
	case GBA_NET_MSG_BYE:          return 2;
	case GBA_NET_MSG_KEEPALIVE:    return 9;
	case GBA_NET_MSG_TRANSFER_ACK: return 13;
	case GBA_NET_MSG_TRANSFER:     return 18;
	case GBA_NET_MSG_RBWORD:       return 7;
	case GBA_NET_MSG_RBHASH:       return 13;
	case GBA_NET_MSG_HELLO:
		if (avail < 9) return 0;         // need the fixed prefix to know nameLen
		return 9 + buf[8];
	default:
		return -1;
	}
}

// Handles one fully-received message. Returns false to tear the link down.
static bool handle_msg(GbaNetLink* link, const uint8_t* buf, size_t len) {
	(void) len; // each type's length is fixed by msg_needed() before we get here
	switch (buf[0]) {
	case GBA_NET_MSG_HELLO: {
		uint16_t proto = get_u16(buf + 1);
		uint8_t peerId = buf[7];
		uint8_t nameLen = buf[8];
		if (proto != GBA_NET_PROTOCOL_VERSION) {
			struct OutMsg r = { .type = GBA_NET_MSG_HELLO_REJECT, .reason = GBA_NET_REJECT_VERSION };
			send_outmsg(link, &r);
			set_state(link, GBA_NET_REJECTED);
			return false;
		}
		if (peerId == (uint8_t) link->role) { // both claimed the same id
			struct OutMsg r = { .type = GBA_NET_MSG_HELLO_REJECT, .reason = GBA_NET_REJECT_ROLE };
			send_outmsg(link, &r);
			set_state(link, GBA_NET_REJECTED);
			return false;
		}
		pthread_mutex_lock(&link->mtx);
		size_t n = nameLen < NAME_CAP - 1 ? nameLen : NAME_CAP - 1;
		memcpy(link->partner, buf + 9, n);
		link->partner[n] = '\0';
		link->sentHelloOk = true;
		bool ready = link->gotHelloOk;
		pthread_mutex_unlock(&link->mtx);
		struct OutMsg ok = { .type = GBA_NET_MSG_HELLO_OK };
		uint8_t okbuf[1] = { GBA_NET_MSG_HELLO_OK };
		if (!tx_send_all(link, okbuf, 1)) return false;
		(void) ok;
		if (ready) set_state(link, GBA_NET_READY);
		return true;
	}
	case GBA_NET_MSG_HELLO_OK: {
		pthread_mutex_lock(&link->mtx);
		link->gotHelloOk = true;
		bool ready = link->sentHelloOk;
		pthread_mutex_unlock(&link->mtx);
		if (ready) set_state(link, GBA_NET_READY);
		return true;
	}
	case GBA_NET_MSG_HELLO_REJECT:
		set_state(link, GBA_NET_REJECTED);
		return false;
	case GBA_NET_MSG_BYE:
		mark_lost(link, "peer BYE");
		return false;
	case GBA_NET_MSG_KEEPALIVE:
		atomic_store(&link->peerFrame, get_u32(buf + 1));
		note_grant(link, get_u32(buf + 5)); // §5: idle-gap cycle grant
		return true;
	case GBA_NET_MSG_TRANSFER: {
		struct GbaNetTransfer t = {
			.seq = get_u32(buf + 1),
			.mode = buf[5],
			.data = get_u32(buf + 6),
			.frame = get_u32(buf + 10),
			.cycle = get_u32(buf + 14),
		};
		atomic_store(&link->peerFrame, t.frame);
		note_grant(link, t.cycle); // §5: a transfer also grants its own cycle
		if (atomic_load(&link->pingMode)) {
			// Ping load: echo straight back, no game involved (§11).
			struct OutMsg m = { .type = GBA_NET_MSG_TRANSFER_ACK, .seq = t.seq,
					.data = t.data, .frame = atomic_load(&link->myFrame) };
			outbox_push(link, &m);
			return true;
		}
		pthread_mutex_lock(&link->mtx);
		int next = (link->inTail + 1) % INBOX_CAP;
		if (next != link->inHead) {
			link->inbox[link->inTail] = t;
			link->inTail = next;
		}
		pthread_cond_broadcast(&link->grantCv); // wake a guest parked at a grant boundary
		pthread_mutex_unlock(&link->mtx);
		return true;
	}
	case GBA_NET_MSG_RBWORD: {
		// Speculative rollback word: store by gi, publish the high-water mark. gi is
		// monotonic (each peer streams in order), so everything < rbRecvHi is present.
		uint32_t gi = get_u32(buf + 1);
		uint16_t word = get_u16(buf + 5);
		link->rbWord[gi % RB_WORD_RING] = word;
		atomic_store(&link->rbRecvHi, gi + 1); // release: publishes the word write above
		return true;
	}
	case GBA_NET_MSG_RBHASH: {
		uint32_t frame = get_u32(buf + 1);
		uint64_t hash = (uint64_t) get_u32(buf + 5) | ((uint64_t) get_u32(buf + 9) << 32);
		// Publish the (frame, hash, seq) triple as a unit under the mutex. Without this, the
		// reader (GbaNetLinkGetPeerHash) could tear across the three stores — e.g. read a new
		// `hash` with an old `frame` — producing a FALSE desync. That was always a latent race,
		// but it became able to kill a healthy session once a detected desync became a hard
		// abort (gba_together_bridge, 2026-12-18). The reader takes the same mutex.
		pthread_mutex_lock(&link->mtx);
		atomic_store(&link->rbPeerHash, hash);
		atomic_store(&link->rbPeerHashFrame, frame);
		atomic_fetch_add(&link->rbPeerHashSeq, 1);
		pthread_mutex_unlock(&link->mtx);
		return true;
	}
	case GBA_NET_MSG_TRANSFER_ACK: {
		uint32_t seq = get_u32(buf + 1);
		uint32_t data = get_u32(buf + 5);
		uint32_t frame = get_u32(buf + 9);
		atomic_store(&link->peerFrame, frame);
		int64_t rtt = now_ms() - link->transferSentMs;
		int prev = atomic_load(&link->rttMs);
		atomic_store(&link->rttMs, prev < 0 ? (int) rtt : (prev * 3 + (int) rtt) / 4);
		if (atomic_load(&link->pingMode)) {
			// Record the sample and fire the next ping (one in flight — a serial
			// round-trip, like the real synchronous link).
			pthread_mutex_lock(&link->mtx);
			link->rttSamples[link->rttWritten % RTT_SAMPLE_CAP] = rtt > 65535 ? 65535 : (uint16_t) rtt;
			link->rttWritten++;
			pthread_mutex_unlock(&link->mtx);
			struct OutMsg m = { .type = GBA_NET_MSG_TRANSFER, .seq = ++link->pingSeq,
					.mode = GBA_NET_MODE_MULTI, .data = 0, .frame = atomic_load(&link->myFrame) };
			outbox_push(link, &m);
			return true;
		}
		pthread_mutex_lock(&link->mtx);
		link->ackSeq = seq;
		link->ackData = data;
		link->ackFrame = frame;
		link->ackReady = true;
		pthread_cond_broadcast(&link->ackCv);
		pthread_mutex_unlock(&link->mtx);
		return true;
	}
	default:
		return false; // unknown type: protocol error
	}
}

// --- connection setup (network thread) --------------------------------------

static void set_nodelay(int fd) {
	int one = 1;
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
}

// Guest: connect to host:port. Returns a connected fd or -1.
//
// Retries for a few seconds (the host's own do_accept below polls, so it's always the one
// waiting — a bare single attempt here spuriously fails the whole session if the guest's
// connect() lands in the brief window before the host has gotten around to listen()ing, e.g.
// right after a preceding handshake on another port, as Together's save-sync pre-phase does:
// both peers finish that exchange at nearly the same instant and immediately proceed straight
// to this connect/listen with no further user-driven delay to cover the race).
static int do_connect(GbaNetLink* link) {
	char portStr[16];
	snprintf(portStr, sizeof(portStr), "%d", link->port);
	struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM };
	struct addrinfo* res = NULL;
	if (getaddrinfo(link->host, portStr, &hints, &res) != 0) {
		return -1;
	}
	int fd = -1;
	for (int attempt = 0; attempt < 50 && !atomic_load(&link->stopping); ++attempt) {
		for (struct addrinfo* ai = res; ai; ai = ai->ai_next) {
			fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
			if (fd < 0) continue;
			if (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0) goto connected;
			close(fd);
			fd = -1;
		}
		struct timespec w = { 0, 100000000L }; // 100ms
		nanosleep(&w, NULL);
	}
connected:
	freeaddrinfo(res);
	if (fd >= 0) set_nodelay(fd);
	return fd;
}

// Host: listen on port and accept one guest. Returns the accepted fd or -1.
static int do_accept(GbaNetLink* link) {
	int ls = socket(AF_INET, SOCK_STREAM, 0);
	if (ls < 0) return -1;
	int one = 1;
	setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
	struct sockaddr_in addr = { .sin_family = AF_INET, .sin_addr.s_addr = INADDR_ANY };
	addr.sin_port = htons((uint16_t) link->port);
	if (bind(ls, (struct sockaddr*) &addr, sizeof(addr)) != 0 || listen(ls, 1) != 0) {
		close(ls);
		return -1;
	}
	link->listenSock = ls;
	// Poll so a stop during accept doesn't block forever.
	while (!atomic_load(&link->stopping)) {
		struct pollfd pfd = { .fd = ls, .events = POLLIN };
		int r = poll(&pfd, 1, 200);
		if (r > 0 && (pfd.revents & POLLIN)) {
			int fd = accept(ls, NULL, NULL);
			if (fd >= 0) {
				set_nodelay(fd);
				return fd;
			}
		}
	}
	return -1;
}

// --- network thread ---------------------------------------------------------

static void* net_thread_main(void* arg) {
	GbaNetLink* link = arg;

	// Establish the byte stream. If a transport was pre-installed before the thread
	// started (Bluetooth, or the desktop test), it is already connected; otherwise this
	// is the TCP path: connect/accept and wrap the socket in the TCP transport.
	if (link->transport.ctx == NULL) {
		int fd = (link->role == GBA_NET_HOST) ? do_accept(link) : do_connect(link);
		if (fd < 0 || atomic_load(&link->stopping)) {
			mark_lost(link, "connect/accept failed");
			return NULL;
		}
		link->sock = fd;
		link->transport = (struct NetTransport){ .ctx = link, .pollfd = tcp_pollfd,
				.recv = tcp_recv, .send_all = tcp_send_all, .close = tcp_close };
	}

	if (!send_hello(link)) {
		mark_lost(link, "hello send failed");
		return NULL;
	}

	uint8_t rbuf[RECV_CAP];
	size_t rlen = 0;
	int64_t lastSend = now_ms();
	int64_t lastRecv = now_ms();

	while (!atomic_load(&link->stopping)) {
		struct pollfd pfds[2] = {
			{ .fd = link->transport.pollfd(link->transport.ctx), .events = POLLIN },
			{ .fd = link->wake[0], .events = POLLIN },
		};
		int r = poll(pfds, 2, 100);
		int64_t t = now_ms();

		if (r > 0 && (pfds[1].revents & POLLIN)) {
			uint8_t drain[64];
			while (read(link->wake[0], drain, sizeof(drain)) > 0) { }
		}

		// Flush queued outgoing messages.
		struct OutMsg m;
		while (outbox_pop(link, &m)) {
			if (!send_outmsg(link, &m)) { mark_lost(link, "send failed (flush)"); return NULL; }
			lastSend = t;
		}

		// Read + parse incoming.
		if (r > 0 && (pfds[0].revents & (POLLIN | POLLHUP | POLLERR))) {
			ssize_t n = link->transport.recv(link->transport.ctx, rbuf + rlen, sizeof(rbuf) - rlen);
			if (n > 0) {
				rlen += (size_t) n;
				lastRecv = t;
				size_t off = 0;
				while (off < rlen) {
					int need = msg_needed(rbuf + off, rlen - off);
					if (need < 0) { mark_lost(link, "bad message type"); return NULL; }
					if (need == 0 || (size_t) need > rlen - off) break; // want more
					if (!handle_msg(link, rbuf + off, (size_t) need)) return NULL;
					off += (size_t) need;
				}
				if (off > 0) {
					memmove(rbuf, rbuf + off, rlen - off);
					rlen -= off;
				}
			} else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) {
				mark_lost(link, n == 0 ? "peer closed (TCP FIN)" : "recv error");
				return NULL;
			}
		}

		// Keep-alive + liveness (§6).
		if (t - lastSend >= GBA_NET_KEEPALIVE_MS) {
			struct OutMsg ka = { .type = GBA_NET_MSG_KEEPALIVE, .frame = atomic_load(&link->myFrame),
					.cycle = atomic_load(&link->myCycle) };
			if (!send_outmsg(link, &ka)) { mark_lost(link, "send failed (keepalive)"); return NULL; }
			lastSend = t;
		}
		// Ping-load recovery: the host's measurement loop keeps one ping in flight
		// and sends the next only on each ACK. If a ping goes unanswered far longer
		// than any real RTT — e.g. the first ping raced the guest enabling echo at
		// startup — the loop would stall at zero round-trips. Resend to restart it.
		// The 300 ms threshold is well above any real RTT, so a merely-slow ACK
		// never triggers a spurious second in-flight ping.
		if (atomic_load(&link->pingMode) && link->role == GBA_NET_HOST &&
				link->transferSentMs && t - link->transferSentMs >= 300) {
			struct OutMsg m = { .type = GBA_NET_MSG_TRANSFER, .seq = ++link->pingSeq,
					.mode = GBA_NET_MODE_MULTI, .data = 0, .frame = atomic_load(&link->myFrame) };
			if (!send_outmsg(link, &m)) { mark_lost(link, "send failed (ping)"); return NULL; }
			lastSend = t;
		}
		if (t - lastRecv >= GBA_NET_LIVENESS_MS) {
			char buf[64];
			snprintf(buf, sizeof(buf), "liveness: %lldms since last recv",
					(long long) (t - lastRecv));
			mark_lost(link, buf);
			return NULL;
		}
	}
	return NULL;
}

// --- public API -------------------------------------------------------------

// Allocate + init a link (everything except the connection + the net thread).
static GbaNetLink* link_alloc(enum GbaNetRole role, uint32_t appVersion, const char* name) {
	GbaNetLink* link = calloc(1, sizeof(*link));
	if (!link) return NULL;
	link->role = role;
	link->sock = -1;
	link->listenSock = -1;
	link->appVersion = appVersion;
	snprintf(link->name, sizeof(link->name), "%s", name ? name : "");
	atomic_store(&link->state, GBA_NET_CONNECTING);
	atomic_store(&link->rttMs, -1);
	pthread_mutex_init(&link->mtx, NULL);
	pthread_cond_init(&link->ackCv, NULL);
	pthread_cond_init(&link->grantCv, NULL);
	if (pipe(link->wake) != 0) {
		free(link);
		return NULL;
	}
	// Non-blocking: the net thread's drain loop reads the wake pipe until EAGAIN,
	// and a push never blocks if a wake is already pending.
	fcntl(link->wake[0], F_SETFL, O_NONBLOCK);
	fcntl(link->wake[1], F_SETFL, O_NONBLOCK);
	return link;
}

// Start the net thread on an initialised link; frees + returns NULL on failure.
static GbaNetLink* link_spawn(GbaNetLink* link) {
	if (pthread_create(&link->netThread, NULL, net_thread_main, link) != 0) {
		close(link->wake[0]);
		close(link->wake[1]);
		free(link);
		return NULL;
	}
	return link;
}

GbaNetLink* GbaNetLinkStart(enum GbaNetRole role, const char* host, int port,
		uint32_t appVersion, const char* name) {
	GbaNetLink* link = link_alloc(role, appVersion, name);
	if (!link) return NULL;
	link->port = port;
	snprintf(link->host, sizeof(link->host), "%s", host ? host : "127.0.0.1");
	// transport stays zeroed → the net thread does TCP connect/accept.
	return link_spawn(link);
}

// BT1: start over a caller-provided, already-connected transport (Bluetooth / test).
// The net thread skips connect/accept because link->transport.ctx is non-NULL.
GbaNetLink* GbaNetLinkStartWithTransport(enum GbaNetRole role, uint32_t appVersion,
		const char* name, struct NetTransport tx) {
	GbaNetLink* link = link_alloc(role, appVersion, name);
	if (!link) return NULL;
	link->transport = tx;
	return link_spawn(link);
}

void GbaNetLinkStop(GbaNetLink* link) {
	if (!link) return;
	if (atomic_load(&link->state) == GBA_NET_READY) {
		struct OutMsg bye = { .type = GBA_NET_MSG_BYE, .reason = GBA_NET_BYE_LEAVING };
		outbox_push(link, &bye); // best-effort; net thread sends before stopping
	}
	atomic_store(&link->stopping, true);
	uint8_t b = 1;
	ssize_t w = write(link->wake[1], &b, 1);
	(void) w;
	pthread_join(link->netThread, NULL);
	if (link->transport.close) link->transport.close(link->transport.ctx);
	else if (link->sock >= 0) close(link->sock);
	if (link->listenSock >= 0) close(link->listenSock);
	close(link->wake[0]);
	close(link->wake[1]);
	pthread_mutex_destroy(&link->mtx);
	pthread_cond_destroy(&link->ackCv);
	pthread_cond_destroy(&link->grantCv);
	free(link);
}

enum GbaNetState GbaNetLinkState(const GbaNetLink* link) {
	return (enum GbaNetState) atomic_load(&((GbaNetLink*) link)->state);
}

int GbaNetLinkRttMs(const GbaNetLink* link) {
	return atomic_load(&((GbaNetLink*) link)->rttMs);
}

const char* GbaNetLinkPartner(const GbaNetLink* link) {
	return ((GbaNetLink*) link)->partner;
}

uint32_t GbaNetLinkPeerFrame(const GbaNetLink* link) {
	return atomic_load(&((GbaNetLink*) link)->peerFrame);
}

void GbaNetLinkSetFrame(GbaNetLink* link, uint32_t frame) {
	atomic_store(&link->myFrame, frame);
}

void GbaNetLinkSendTransfer(GbaNetLink* link, uint32_t seq, uint8_t mode,
		uint32_t data, uint32_t frame, uint32_t cycle) {
	struct OutMsg m = { .type = GBA_NET_MSG_TRANSFER, .seq = seq, .mode = mode,
			.data = data, .frame = frame, .cycle = cycle };
	atomic_store(&link->myFrame, frame);
	atomic_store(&link->myCycle, cycle);
	outbox_push(link, &m);
}

void GbaNetLinkSetCycle(GbaNetLink* link, uint32_t cycle) {
	atomic_store(&link->myCycle, cycle);
}

uint32_t GbaNetLinkPeerGrant(const GbaNetLink* link) {
	return atomic_load(&((GbaNetLink*) link)->peerGrant);
}

void GbaNetLinkWaitGrant(GbaNetLink* link, uint32_t beyond, int timeoutMs) {
	struct timespec deadline;
	clock_gettime(CLOCK_REALTIME, &deadline);
	deadline.tv_nsec += (long) (timeoutMs % 1000) * 1000000L;
	deadline.tv_sec += timeoutMs / 1000 + deadline.tv_nsec / 1000000000L;
	deadline.tv_nsec %= 1000000000L;
	pthread_mutex_lock(&link->mtx);
	// Wrap-aware: wait until a grant lands strictly after `beyond`. Also return the
	// instant a TRANSFER is pending so the guest never parks while it owes the host
	// an ACK — that would be a mutual deadlock (host blocked on the ACK, its cycle
	// clock frozen, so no grant ever advances to wake us).
	while ((int32_t) (atomic_load(&link->peerGrant) - beyond) <= 0 &&
			link->inHead == link->inTail &&
			atomic_load(&link->state) == GBA_NET_READY &&
			!atomic_load(&link->stopping)) {
		if (pthread_cond_timedwait(&link->grantCv, &link->mtx, &deadline) == ETIMEDOUT) {
			break;
		}
	}
	pthread_mutex_unlock(&link->mtx);
}

bool GbaNetLinkWaitAck(GbaNetLink* link, uint32_t seq, uint32_t* outData, uint32_t* outFrame) {
	bool ok = false;
	pthread_mutex_lock(&link->mtx);
	while (!(link->ackReady && link->ackSeq == seq)) {
		if (atomic_load(&link->state) >= GBA_NET_REJECTED || // LOST or REJECTED
				atomic_load(&link->abortWaits)) {
			break;
		}
		pthread_cond_wait(&link->ackCv, &link->mtx);
	}
	if (link->ackReady && link->ackSeq == seq) {
		if (outData) *outData = link->ackData;
		if (outFrame) *outFrame = link->ackFrame;
		link->ackReady = false;
		ok = true;
	}
	pthread_mutex_unlock(&link->mtx);
	return ok;
}

bool GbaNetLinkPollTransfer(GbaNetLink* link, struct GbaNetTransfer* out) {
	bool got = false;
	pthread_mutex_lock(&link->mtx);
	if (link->inHead != link->inTail) {
		*out = link->inbox[link->inHead];
		link->inHead = (link->inHead + 1) % INBOX_CAP;
		got = true;
	}
	pthread_mutex_unlock(&link->mtx);
	return got;
}

bool GbaNetLinkHasPending(const GbaNetLink* link) {
	GbaNetLink* l = (GbaNetLink*) link;
	pthread_mutex_lock(&l->mtx);
	bool pending = l->inHead != l->inTail;
	pthread_mutex_unlock(&l->mtx);
	return pending;
}

void GbaNetLinkSendAck(GbaNetLink* link, uint32_t seq, uint32_t data, uint32_t frame) {
	struct OutMsg m = { .type = GBA_NET_MSG_TRANSFER_ACK, .seq = seq, .data = data, .frame = frame };
	atomic_store(&link->myFrame, frame);
	outbox_push(link, &m);
}

// --- v2.1 M3 rollback word/hash exchange ------------------------------------

void GbaNetLinkSendWord(GbaNetLink* link, uint32_t gi, uint16_t word) {
	struct OutMsg m = { .type = GBA_NET_MSG_RBWORD, .seq = gi, .data = word };
	outbox_push(link, &m);
}

// Returns 1 and fills *out if the peer's word for global index `gi` has arrived.
// Words arrive in gi order, so any gi < rbRecvHi is present in the ring.
int GbaNetLinkGetWord(GbaNetLink* link, uint32_t gi, uint16_t* out) {
	uint32_t hi = atomic_load(&link->rbRecvHi); // acquire: see the word write below
	if (hi == 0 || (int32_t) (gi - hi) >= 0) {
		return 0; // not delivered yet
	}
	if (out) *out = link->rbWord[gi % RB_WORD_RING];
	return 1;
}

// Highest received gi + 1 (0 = none). Flow control: don't speculate so far ahead
// that a to-be-confirmed transfer's word hasn't been delivered.
uint32_t GbaNetLinkRecvHi(const GbaNetLink* link) {
	return atomic_load(&((GbaNetLink*) link)->rbRecvHi);
}

void GbaNetLinkSendHash(GbaNetLink* link, uint32_t frame, uint64_t hash) {
	struct OutMsg m = { .type = GBA_NET_MSG_RBHASH, .frame = frame, .hash = hash };
	outbox_push(link, &m);
}

// Latest committed-I/O-history hash the peer sent, with its frame and a sequence
// number that increments on each new hash (so the caller can tell when it changed).
int GbaNetLinkGetPeerHash(const GbaNetLink* link, uint32_t* frame, uint64_t* hash, uint32_t* seq) {
	GbaNetLink* l = (GbaNetLink*) link;
	// Read the triple atomically as a unit (see the RBHASH handler) so frame/hash/seq are
	// always from the SAME peer message — never a torn mix that reads as a false desync.
	pthread_mutex_lock(&l->mtx);
	uint32_t s = atomic_load(&l->rbPeerHashSeq);
	bool have = s != 0;
	if (have) {
		if (frame) *frame = atomic_load(&l->rbPeerHashFrame);
		if (hash) *hash = atomic_load(&l->rbPeerHash);
		if (seq) *seq = s;
	}
	pthread_mutex_unlock(&l->mtx);
	return have ? 1 : 0;
}

void GbaNetLinkAbortWaits(GbaNetLink* link) {
	atomic_store(&link->abortWaits, true);
	pthread_mutex_lock(&link->mtx);
	pthread_cond_broadcast(&link->ackCv);
	pthread_cond_broadcast(&link->grantCv);
	pthread_mutex_unlock(&link->mtx);
}

void GbaNetLinkPingStop(GbaNetLink* link) {
	// Clear ping mode: the host's ACK handler won't fire the next ping and the
	// guest won't echo further TRANSFERs. Any message already in flight is
	// harmless (a stray ACK falls through to the unused ack path; a stray
	// TRANSFER lands in the unused inbox).
	atomic_store(&link->pingMode, false);
}

void GbaNetLinkPingStart(GbaNetLink* link) {
	if (atomic_exchange(&link->pingMode, true)) {
		return; // already pinging
	}
	// The host kicks off the loop with the first ping; each ACK fires the next.
	// The guest just echoes incoming pings (handled in handle_msg), so it waits.
	if (link->role == GBA_NET_HOST) {
		struct OutMsg m = { .type = GBA_NET_MSG_TRANSFER, .seq = ++link->pingSeq,
				.mode = GBA_NET_MODE_MULTI, .data = 0, .frame = atomic_load(&link->myFrame) };
		outbox_push(link, &m);
	}
}

static int cmp_u16(const void* a, const void* b) {
	return (int) *(const uint16_t*) a - (int) *(const uint16_t*) b;
}

int GbaNetLinkRttPct(GbaNetLink* link, int pctX100) {
	uint16_t tmp[RTT_SAMPLE_CAP];
	pthread_mutex_lock(&link->mtx);
	uint32_t n = link->rttWritten < RTT_SAMPLE_CAP ? link->rttWritten : RTT_SAMPLE_CAP;
	memcpy(tmp, link->rttSamples, n * sizeof(uint16_t));
	pthread_mutex_unlock(&link->mtx);
	if (n == 0) {
		return -1;
	}
	qsort(tmp, n, sizeof(uint16_t), cmp_u16);
	if (pctX100 < 0) pctX100 = 0;
	if (pctX100 > 10000) pctX100 = 10000;
	uint32_t idx = (uint32_t) ((uint64_t) pctX100 * (n - 1) / 10000);
	return tmp[idx];
}

uint32_t GbaNetLinkPingCount(const GbaNetLink* link) {
	GbaNetLink* l = (GbaNetLink*) link;
	pthread_mutex_lock(&l->mtx);
	uint32_t n = l->rttWritten;
	pthread_mutex_unlock(&l->mtx);
	return n;
}
