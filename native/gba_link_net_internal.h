// gba_link_net_internal.h — BT1 internals shared between gba_link_net.c, the Bluetooth
// bridge (JNI), and the desktop simulated-transport test. NOT part of the public API
// (gba_link_net.h stays clean); nothing here ships in a header apps depend on.

#ifndef GBA_LINK_NET_INTERNAL_H
#define GBA_LINK_NET_INTERNAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h> // ssize_t

#include "gba_link_net.h"

// Byte-stream transport the link protocol runs over (BT1). TCP for Wi-Fi, RFCOMM for
// Bluetooth; the protocol loop uses only these four ops, so it is transport-agnostic.
//   pollfd   : fd to poll POLLIN for inbound readiness, or -1.
//   recv     : non-blocking read; >0 bytes, 0 = closed/EOF (→ disconnect), <0 w/ errno
//              EAGAIN = none-now-still-open.
//   send_all : blocking write of all bytes; false on error/closed.
//   close    : release the transport (net-thread side).
struct NetTransport {
	void* ctx;
	int (*pollfd)(void* ctx);
	ssize_t (*recv)(void* ctx, uint8_t* buf, size_t n);
	bool (*send_all)(void* ctx, const uint8_t* buf, size_t n);
	void (*close)(void* ctx);
};

// Start a link over a caller-provided, already-connected transport instead of TCP
// connect/accept. Used by the Bluetooth bridge and the simulated-transport test. The
// link's net thread takes over the transport (and will call its close()).
GbaNetLink* GbaNetLinkStartWithTransport(enum GbaNetRole role, uint32_t appVersion,
		const char* name, struct NetTransport tx);

// --- generic byte-ring transport (BT1 item 1) -------------------------------
// A full-duplex byte pipe between the link's net thread and an EXTERNAL pump (the
// Kotlin RFCOMM I/O thread, or the desktop test harness). Two lock-free SPSC rings
// (one each way) plus wake pipes; the net thread never blocks on the external side
// beyond a brief, bounded back-pressure sleep. The external side reads outbound bytes
// and writes them to the real medium, and feeds inbound bytes from it.
typedef struct ByteTransport ByteTransport;

ByteTransport* byte_transport_create(void);
void byte_transport_destroy(ByteTransport* t);

// The NetTransport view the link uses (net-thread side).
struct NetTransport byte_transport_net(ByteTransport* t);

// External side. push_in: feed inbound bytes from the medium (→ net thread recv).
// pop_out: drain outbound bytes to write to the medium. out_pollfd: poll POLLIN for
// "outbound bytes available". mark_closed: the medium dropped (→ net thread sees EOF).
uint32_t byte_transport_push_in(ByteTransport* t, const uint8_t* src, uint32_t n);
uint32_t byte_transport_pop_out(ByteTransport* t, uint8_t* dst, uint32_t n);
int byte_transport_out_pollfd(ByteTransport* t);
void byte_transport_mark_closed(ByteTransport* t);

#endif // GBA_LINK_NET_INTERNAL_H
