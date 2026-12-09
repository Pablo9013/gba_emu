// gba_link_net.h — network transport for the emulated link cable (v2.0 M2).
//
// This module owns everything below the SIO driver: the TCP socket, the network
// thread, message framing, the HELLO handshake, keep-alives, liveness, and the
// primitives the emulation thread uses to exchange one GBA transfer (send a
// TRANSFER and block for its ACK; poll an incoming TRANSFER; send an ACK). It
// knows nothing about mGBA — it moves 32-bit words tagged with a seq and a frame
// number. The GBASIODriver that turns those words into SIO register state lives
// in gba_bridge.c; the desktop delay/jitter test drives this module the same way
// the bridge does. See docs/link-protocol.md (this is §3–§7 in code).
//
// Plain C, POSIX sockets. Compiled only where sockets + pthreads are available
// (Android NDK, Linux desktop test); the bridge #ifdefs it out on Windows.

#ifndef GBA_LINK_NET_H
#define GBA_LINK_NET_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Wire protocol version — bump on ANY change to the framing in §3. Both peers
// must match (HELLO handshake rejects a mismatch).
#define GBA_NET_PROTOCOL_VERSION 2

// Message type bytes (§3).
enum {
	GBA_NET_MSG_HELLO        = 0x01,
	GBA_NET_MSG_HELLO_OK     = 0x02,
	GBA_NET_MSG_HELLO_REJECT = 0x03,
	GBA_NET_MSG_TRANSFER     = 0x10,
	GBA_NET_MSG_TRANSFER_ACK = 0x11,
	GBA_NET_MSG_RBWORD       = 0x12, // v2.1 M3: speculative rollback word {gi, word}
	GBA_NET_MSG_RBHASH       = 0x13, // v2.1 M3: committed I/O-history hash {frame, hash}
	GBA_NET_MSG_RBFRONT      = 0x14, // v2.1 M3-A: confirmed-frontier {frame} (finality gate)
	GBA_NET_MSG_KEEPALIVE    = 0x20,
	GBA_NET_MSG_BYE          = 0x2F,
};

// TRANSFER.mode — mirrors the meaningful subset of enum GBASIOMode. Tells the
// receiver how many low bytes of `data` matter (MULTI 2, NORMAL8 1, NORMAL32 4).
enum {
	GBA_NET_MODE_MULTI    = 1, // GBA_SIO_MULTI
	GBA_NET_MODE_NORMAL8  = 2, // GBA_SIO_NORMAL_8
	GBA_NET_MODE_NORMAL32 = 3, // GBA_SIO_NORMAL_32
};

// HELLO_REJECT / BYE reasons.
enum {
	GBA_NET_REJECT_VERSION = 1, // protocolVersion mismatch
	GBA_NET_REJECT_ROLE    = 2, // both sides claimed the same player id
	GBA_NET_BYE_LEAVING    = 3, // graceful: user left the session
};

// Link state, read by Dart for the UI (atomic; cheap).
enum GbaNetState {
	GBA_NET_CONNECTING = 0, // socket opening / HELLO in flight
	GBA_NET_READY      = 1, // handshake done, transfers may flow
	GBA_NET_REJECTED   = 2, // peer sent HELLO_REJECT (terminal)
	GBA_NET_LOST       = 3, // connection broken or BYE (terminal)
};

// Roles are fixed for a session: host = parent/player 0 (listens), guest =
// child/player 1 (connects). Matches M1 and §1.
enum GbaNetRole {
	GBA_NET_HOST  = 0,
	GBA_NET_GUEST = 1,
};

// Frame-drift bound (§5a): the emulation thread must not start a new video frame
// while it is more than this many frames ahead of the peer's last-reported frame.
// Sized against the keep-alive cadence below: two synced 60 fps cores see the peer
// ~KEEPALIVE_MS stale (~3 frames at 50 ms), so the limit must clear that plus a
// little genuine lead, while staying small enough that a stalled transfer never
// waits long for the partner. During active play transfers refresh the peer frame
// every frame, so this only governs idle / speed-mismatch stretches.
#define GBA_NET_AHEAD_LIMIT 6

// Timeouts (§6), milliseconds. The keep-alive doubles as the idle frame-sync for
// the drift bound, so it is frequent (not just liveness warmth); liveness is still
// a generous multiple of it.
#define GBA_NET_KEEPALIVE_MS 50   // send a KEEPALIVE after this much send-idle
// Declare the link lost after this much recv-idle. A clean disconnect (socket
// FIN/error) is detected immediately regardless; this covers a peer that vanishes
// without closing (Wi-Fi yanked). Kept generous so a transient real-Wi-Fi gap
// (power-save blip, CPU/scheduling hiccup) doesn't false-positive a live session.
#define GBA_NET_LIVENESS_MS  5000

// One decoded incoming TRANSFER handed to the emulation thread (guest side).
struct GbaNetTransfer {
	uint32_t seq;
	uint8_t mode;  // GBA_NET_MODE_*
	uint32_t data; // peer's outgoing shift-register value, right-aligned
	uint32_t frame;
	uint32_t cycle; // host's emulated cycle when it sampled (§5 cycle-exact lockstep).
	                // mTimingCurrentTime: a free-running 32-bit counter; compare with
	                // wrap-aware (int32_t)(a - b) deltas, never as absolute magnitudes.
};

typedef struct GbaNetLink GbaNetLink;

// --- lifecycle --------------------------------------------------------------

// Starts the network thread and returns immediately (non-blocking): the thread
// does listen()/accept() (host) or connect() (guest) then the HELLO handshake.
// `name` (<=255 bytes, UTF-8: device + game) is sent in HELLO for the partner UI;
// copied. `appVersion` is the build, informational across a matching protocol.
// Returns NULL only on an immediate allocation/thread-spawn failure.
GbaNetLink* GbaNetLinkStart(enum GbaNetRole role, const char* host, int port,
		uint32_t appVersion, const char* name);

// Sends BYE if still connected, stops and joins the network thread, closes the
// socket, frees the link. Safe once; never call concurrently with its own API.
void GbaNetLinkStop(GbaNetLink* link);

// --- status (any thread; atomic reads) --------------------------------------

enum GbaNetState GbaNetLinkState(const GbaNetLink* link);
// Smoothed round-trip time in ms for the overlay, or -1 before the first ACK.
int GbaNetLinkRttMs(const GbaNetLink* link);
// Partner's HELLO name (device + game), or "" until the handshake completes.
const char* GbaNetLinkPartner(const GbaNetLink* link);
// The peer's most recently reported video frame (for the §5a drift bound).
uint32_t GbaNetLinkPeerFrame(const GbaNetLink* link);

// --- transfer exchange (emulation thread) -----------------------------------

// Host: queue TRANSFER{seq, mode, data, frame, cycle} for the network thread to
// send. `cycle` is the host's emulated-cycle stamp (mTimingGlobalTime) at the
// moment it sampled its send register — the guest maps it through a fixed offset
// and samples its own register at exactly that cycle (§5). Non-blocking; follow
// with GbaNetLinkWaitAck to get the reply.
void GbaNetLinkSendTransfer(GbaNetLink* link, uint32_t seq, uint8_t mode,
		uint32_t data, uint32_t frame, uint32_t cycle);

// Host: block until the TRANSFER_ACK with exactly `seq` arrives, filling
// *outData with the guest's word and *outFrame with its frame. Returns true on
// the ACK; false if the link is lost/rejected (so the caller completes the
// transfer with 0xFF.. fill and tears down). A stale/mismatched seq is dropped
// by the network thread, never delivered here.
bool GbaNetLinkWaitAck(GbaNetLink* link, uint32_t seq, uint32_t* outData, uint32_t* outFrame);

// Guest: pop the next incoming TRANSFER, if any (non-blocking). Returns true and
// fills *out, or false if none is pending. The emulation thread drains these
// between run-loop slices and completes its own SIO for each.
bool GbaNetLinkPollTransfer(GbaNetLink* link, struct GbaNetTransfer* out);

// Guest: whether an incoming TRANSFER is waiting to be serviced (peek, no pop).
// The drift bound uses this so it never parks the guest while the host is blocked
// on its ACK (which would deadlock both).
bool GbaNetLinkHasPending(const GbaNetLink* link);

// Guest: queue TRANSFER_ACK{seq, data, frame} in reply to a polled TRANSFER.
void GbaNetLinkSendAck(GbaNetLink* link, uint32_t seq, uint32_t data, uint32_t frame);

// Force any in-progress GbaNetLinkWaitAck to return false immediately (without
// tearing the socket down). Used when the bridge detaches the driver so a host
// blocked on an ACK unblocks, returns from start(), and can process the detach.
void GbaNetLinkAbortWaits(GbaNetLink* link);

// --- v2.1 M3 rollback exchange (emulation thread) ---------------------------
// Rollback is symmetric: each peer streams the words its core produced, tagged by
// GLOBAL transfer index `gi` (never blocks). The partner delivers them in order.
void GbaNetLinkSendWord(GbaNetLink* link, uint32_t gi, uint16_t word);
// 1 + *out if the peer's word for `gi` has arrived; 0 if not yet (flow-control).
int GbaNetLinkGetWord(GbaNetLink* link, uint32_t gi, uint16_t* out);
// Highest received gi + 1 (0 = none) — how far the peer's word stream has arrived.
uint32_t GbaNetLinkRecvHi(const GbaNetLink* link);
// Periodic committed-I/O-history hash exchange (desync tripwire, §13.6).
void GbaNetLinkSendHash(GbaNetLink* link, uint32_t frame, uint64_t hash);
int GbaNetLinkGetPeerHash(const GbaNetLink* link, uint32_t* frame, uint64_t* hash, uint32_t* seq);
// §13.8 single-owner: exchange the confirmed-frame frontier. A peer only confirms a
// frame once the partner's frontier shows that frame's words are final (won't be
// re-sent), so a confirm never commits a non-final word.
void GbaNetLinkSendFrontier(GbaNetLink* link, int32_t frame);
int32_t GbaNetLinkPartnerFrontier(const GbaNetLink* link); // -1 = none yet

// --- RTT measurement (debug Link-test screen, §11) --------------------------
// A self-contained synthetic ping load that needs no emulated game: the host
// streams TRANSFERs and the guest echoes them, one in flight at a time — the
// same serial round-trip pattern a real synchronous link produces. Call once on
// each side after the link is READY; it runs on the network thread until stop.
void GbaNetLinkPingStart(GbaNetLink* link);

// RTT (ms) at percentile [pctX100] (5000 = median, 9500 = p95, 10000 = max) over
// the recent sample window, or -1 if no samples yet. Cheap enough to poll.
int GbaNetLinkRttPct(GbaNetLink* link, int pctX100);

// Total ping round-trips measured so far.
uint32_t GbaNetLinkPingCount(const GbaNetLink* link);

// Update the local frame number the network thread piggybacks on outgoing
// messages + keep-alives (§5a). Cheap; call once per emulated frame.
void GbaNetLinkSetFrame(GbaNetLink* link, uint32_t frame);

// --- cycle-exact lockstep (§5) ----------------------------------------------
// Update the local emulated cycle the network thread stamps onto keep-alives, so
// the peer gets a steady stream of "you may advance to here" grants even when no
// transfer is in flight (idle gaps between SIO bursts). Cheap; call per frame.
void GbaNetLinkSetCycle(GbaNetLink* link, uint32_t cycle);

// The peer's latest granted cycle (wrapping 32-bit): the newest emulated cycle it
// stamped on a TRANSFER or KEEPALIVE. The guest must not run its core past this
// (mapped through its offset) so it never samples a transfer's register too late.
uint32_t GbaNetLinkPeerGrant(const GbaNetLink* link);

// Block (guest) until the peer grants a cycle strictly after `beyond` (wrap-aware),
// the link ends, or `timeoutMs` elapses. Lets the clamped guest sleep instead of
// busy-polling at a grant boundary. Returns at once if already satisfied.
void GbaNetLinkWaitGrant(GbaNetLink* link, uint32_t beyond, int timeoutMs);

#ifdef __cplusplus
}
#endif

#endif
