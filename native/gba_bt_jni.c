// gba_bt_jni.c — BT1 item 3: JNI bridge between the Kotlin RFCOMM I/O pump
// (BluetoothLinkPump.kt) and the native byte-ring transport (gba_link_net_internal.h).
//
// The link's net thread only ever touches the lock-free ByteTransport rings; Kotlin's two
// dedicated threads do the blocking RFCOMM socket reads/writes and shuttle bytes through
// these three calls. So the emulation/net thread never blocks on Kotlin or JNI. The
// ByteTransport handle comes from gba_link_net_create_bt (an int64 pointer).
//
// Android only (NDK jni.h); compiled into libgbabridge, which Kotlin loads via
// System.loadLibrary("gbabridge"). JNIEXPORT symbols stay visible despite the library's
// hidden-visibility default.

#ifdef __ANDROID__

#include <jni.h>
#include <poll.h>
#include <stdint.h>

#include "gba_link_net_internal.h"

// Kotlin: inbound bytes from the socket → the net thread's recv ring.
JNIEXPORT void JNICALL
Java_com_whitebullstudio_gbabullemulator_BluetoothLinkPump_nativeBtPushIn(
		JNIEnv* env, jobject thiz, jlong handle, jbyteArray data, jint len) {
	(void) thiz;
	ByteTransport* t = (ByteTransport*) (intptr_t) handle;
	if (!t || len <= 0) return;
	jbyte* p = (*env)->GetByteArrayElements(env, data, NULL);
	if (!p) return;
	uint32_t off = 0;
	while (off < (uint32_t) len) {
		uint32_t w = byte_transport_push_in(t, (const uint8_t*) p + off, (uint32_t) len - off);
		if (w == 0) {
			// Inbound ring full: the net thread has stalled for ~tens of seconds (the ring is
			// 16KB and link frames are a few bytes). Silently dropping bytes here would desync
			// the message framing and silently corrupt the stream — instead mark the transport
			// closed so the link fails explicitly (LOST), matching the never-silently-drop
			// policy on the outbound side (gba_link_net.c outbox_push).
			byte_transport_mark_closed(t);
			break;
		}
		off += w;
	}
	(*env)->ReleaseByteArrayElements(env, data, p, JNI_ABORT); // read-only: no copy-back
}

// Kotlin writer: drain outbound bytes to write to the socket. Reads the ring first (so
// bytes left over from a size-capped read come back immediately), and only blocks (poll,
// ~100 ms) when the ring is empty — so the writer isn't a busy-spin but still rechecks
// its running flag promptly. Returns the byte count (0 if none this call).
JNIEXPORT jint JNICALL
Java_com_whitebullstudio_gbabullemulator_BluetoothLinkPump_nativeBtPopOut(
		JNIEnv* env, jobject thiz, jlong handle, jbyteArray buf, jint maxlen) {
	(void) thiz;
	ByteTransport* t = (ByteTransport*) (intptr_t) handle;
	if (!t || maxlen <= 0) return 0;
	jbyte* p = (*env)->GetByteArrayElements(env, buf, NULL);
	if (!p) return 0;
	uint32_t got = byte_transport_pop_out(t, (uint8_t*) p, (uint32_t) maxlen);
	if (got == 0) {
		struct pollfd pfd = { .fd = byte_transport_out_pollfd(t), .events = POLLIN };
		poll(&pfd, 1, 100);
		got = byte_transport_pop_out(t, (uint8_t*) p, (uint32_t) maxlen);
	}
	// Commit the buffer back to Java only if we wrote into it.
	(*env)->ReleaseByteArrayElements(env, buf, p, got > 0 ? 0 : JNI_ABORT);
	return (jint) got;
}

// Kotlin: the socket dropped (or we're tearing down) → mark the transport closed so the
// net thread's recv returns EOF and the link goes LOST.
JNIEXPORT void JNICALL
Java_com_whitebullstudio_gbabullemulator_BluetoothLinkPump_nativeBtClose(
		JNIEnv* env, jobject thiz, jlong handle) {
	(void) env; (void) thiz;
	ByteTransport* t = (ByteTransport*) (intptr_t) handle;
	if (t) byte_transport_mark_closed(t);
}

#endif // __ANDROID__
