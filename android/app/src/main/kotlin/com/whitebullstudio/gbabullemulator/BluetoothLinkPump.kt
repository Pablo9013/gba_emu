package com.whitebullstudio.gbabullemulator

import android.bluetooth.BluetoothSocket

// BT1 item 3: pumps bytes between a connected RFCOMM socket and the native byte-ring
// transport (handle from gba_link_net_create_bt), on two dedicated threads:
//   reader: socket.inputStream  -> nativeBtPushIn  (into the net thread's recv ring)
//   writer: nativeBtPopOut      -> socket.outputStream
// The emulation/net thread only ever touches the lock-free native rings — never Kotlin
// or JNI — so it never blocks on Bluetooth I/O. Any socket error marks the transport
// closed (the link then sees EOF and goes LOST). The actual connect + handle plumbing is
// wired by the connect flow (BT2); this is the reusable pump.
class BluetoothLinkPump(private val socket: BluetoothSocket, private val handle: Long) {
    companion object {
        init { System.loadLibrary("gbabridge") }
    }

    private external fun nativeBtPushIn(handle: Long, data: ByteArray, len: Int)
    private external fun nativeBtPopOut(handle: Long, buf: ByteArray, maxlen: Int): Int
    private external fun nativeBtClose(handle: Long)

    @Volatile private var running = false
    private var reader: Thread? = null
    private var writer: Thread? = null

    fun start() {
        if (running) return
        running = true
        reader = Thread({
            val b = ByteArray(2048)
            val inp = socket.inputStream
            try {
                while (running) {
                    val n = inp.read(b)   // blocks on the socket, never on the emu thread
                    if (n < 0) break      // stream closed
                    if (n > 0) nativeBtPushIn(handle, b, n)
                }
            } catch (_: Exception) {
                // socket dropped: fall through to close
            } finally {
                nativeBtClose(handle)
                running = false
            }
        }, "gba-bt-reader").also { it.start() }

        writer = Thread({
            val b = ByteArray(2048)
            val outp = socket.outputStream
            try {
                while (running) {
                    val n = nativeBtPopOut(handle, b, b.size) // blocks up to ~100 ms when idle
                    if (n > 0) {
                        outp.write(b, 0, n)
                        outp.flush()
                    }
                }
            } catch (_: Exception) {
            } finally {
                nativeBtClose(handle)
                running = false
            }
        }, "gba-bt-writer").also { it.start() }
    }

    // Stop the pump: mark the transport closed, close the socket (unblocks the reader's
    // blocking read), and join both threads. Call before the native link/transport is
    // destroyed so neither thread touches freed memory.
    fun stop() {
        running = false
        try { nativeBtClose(handle) } catch (_: Throwable) {}
        try { socket.close() } catch (_: Exception) {}
        reader?.join(800)
        writer?.join(800)
        reader = null
        writer = null
    }
}
