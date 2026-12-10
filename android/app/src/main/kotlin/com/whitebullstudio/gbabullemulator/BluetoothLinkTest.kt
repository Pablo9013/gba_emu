package com.whitebullstudio.gbabullemulator

import android.Manifest
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.plugin.common.MethodChannel
import java.io.DataInputStream
import java.io.DataOutputStream
import java.util.UUID

// BT0 (docs/link-protocol.md §15): Bluetooth Classic (RFCOMM) RTT measurement for the
// Link-test screen — the gate that decides whether a Bluetooth link is worth building.
// This is measurement ONLY: it opens its own RFCOMM channel between two already-paired
// phones and ping-pongs tiny packets to measure round-trip time, exactly the serial
// round-trip the synchronous link does once per SIO transfer. It does NOT touch the
// native link / emulator (that transport abstraction is BT1); no mGBA, no C changes.
//
// All socket I/O runs on a dedicated worker thread (never the main/UI thread). The host
// is the initiator (sends a packet, times the echo); the guest echoes. Stats are read
// by Dart by polling `stats`. Paired-devices-only here, so the only runtime permission
// needed is BLUETOOTH_CONNECT (Android 12+); discovery/pairing is BT2.
class BluetoothLinkTest(
    private val activity: Activity,
    messenger: io.flutter.plugin.common.BinaryMessenger,
) {
    companion object {
        private const val METHOD_CHANNEL = "gba/bt_linktest"
        // App-private RFCOMM service UUID (same on both ends). BT0-only; the real link
        // service UUID for BT2 is chosen separately.
        private val SERVICE_UUID: UUID = UUID.fromString("b17e57a0-9c4e-4b1a-9c0d-9b7a1e0c0b70")
        private const val SERVICE_NAME = "PocketGBALinkTest"
        private const val PKT = 16            // bytes per ping (approximates one transfer msg)
        private const val SAMPLE_CAP = 20000  // most-recent RTT samples kept for percentiles
        private const val REQ_BT_CONNECT = 0x7B01

        // state codes shared with Dart
        private const val S_IDLE = 0
        private const val S_CONNECTING = 1
        private const val S_RUNNING = 2
        private const val S_ERROR = 3
    }

    private val adapter: BluetoothAdapter? = BluetoothAdapter.getDefaultAdapter()

    @Volatile private var worker: Thread? = null
    @Volatile private var server: BluetoothServerSocket? = null
    @Volatile private var socket: BluetoothSocket? = null
    @Volatile private var running = false

    @Volatile private var state = S_IDLE
    @Volatile private var error = ""
    @Volatile private var partner = ""

    private val samplesUs = IntArray(SAMPLE_CAP)
    @Volatile private var sampleCount = 0L      // total pings timed (host side)
    private var sampleWrite = 0
    private val sampleLock = Any()

    init {
        MethodChannel(messenger, METHOD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "available" -> result.success(mapOf(
                    "supported" to (adapter != null),
                    "enabled" to (adapter?.isEnabled == true)))
                "paired" -> result.success(pairedDevices())
                "startHost" -> { startHost(); result.success(null) }
                "startGuest" -> { startGuest(call.argument<String>("address")); result.success(null) }
                "stats" -> result.success(statsMap())
                "stop" -> { stop(); result.success(null) }
                else -> result.notImplemented()
            }
        }
    }

    // --- permission (paired-only → BLUETOOTH_CONNECT on 12+) ---------------------
    private fun hasConnectPerm(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true // legacy BLUETOOTH in manifest
        return activity.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun requestConnectPerm() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            activity.requestPermissions(arrayOf(Manifest.permission.BLUETOOTH_CONNECT), REQ_BT_CONNECT)
        }
    }

    private fun pairedDevices(): List<Map<String, String>> {
        if (adapter == null || !hasConnectPerm()) return emptyList()
        return try {
            adapter.bondedDevices.orEmpty().map {
                mapOf("name" to (deviceName(it) ?: "(unnamed)"), "address" to it.address)
            }
        } catch (_: SecurityException) { emptyList() }
    }

    private fun deviceName(d: BluetoothDevice): String? = try { d.name } catch (_: SecurityException) { null }

    private fun statsMap(): Map<String, Any?> {
        val (med, p95, max) = percentiles()
        return mapOf(
            "state" to state, "error" to error, "partner" to partner,
            "count" to sampleCount, "median" to med, "p95" to p95, "max" to max)
    }

    // median / p95 / max in ms over the most-recent samples, or -1 if none yet.
    private fun percentiles(): Triple<Int, Int, Int> {
        val copy: IntArray
        synchronized(sampleLock) {
            val n = minOf(sampleCount, SAMPLE_CAP.toLong()).toInt()
            if (n == 0) return Triple(-1, -1, -1)
            copy = samplesUs.copyOf(n)
        }
        copy.sort()
        fun pct(p: Double): Int {
            val idx = ((copy.size - 1) * p).toInt().coerceIn(0, copy.size - 1)
            return (copy[idx] + 500) / 1000 // us → ms, rounded
        }
        return Triple(pct(0.50), pct(0.95), pct(1.0))
    }

    private fun addSample(us: Int) {
        synchronized(sampleLock) {
            samplesUs[sampleWrite] = us
            sampleWrite = (sampleWrite + 1) % SAMPLE_CAP
            sampleCount++
        }
    }

    // --- host: listen, accept, be the ping initiator ----------------------------
    private fun startHost() {
        if (!precheck()) return
        reset(S_CONNECTING)
        worker = Thread({
            try {
                val srv = adapter!!.listenUsingRfcommWithServiceRecord(SERVICE_NAME, SERVICE_UUID)
                server = srv
                val sock = srv.accept() // blocks until the guest connects (or close() throws)
                socket = sock
                try { srv.close() } catch (_: Exception) {}
                server = null
                partner = deviceName(sock.remoteDevice) ?: sock.remoteDevice.address
                state = S_RUNNING
                runInitiator(sock)
            } catch (e: Exception) {
                fail(e)
            }
        }, "gba-bt-host").also { it.start() }
    }

    // --- guest: connect to a paired device, echo ---------------------------------
    private fun startGuest(address: String?) {
        if (!precheck()) return
        if (address.isNullOrEmpty()) { error = "No device selected."; state = S_ERROR; return }
        reset(S_CONNECTING)
        worker = Thread({
            try {
                val dev = adapter!!.getRemoteDevice(address)
                val sock = dev.createRfcommSocketToServiceRecord(SERVICE_UUID)
                try { adapter.cancelDiscovery() } catch (_: SecurityException) {}
                sock.connect() // blocks until connected (or throws)
                socket = sock
                partner = deviceName(dev) ?: dev.address
                state = S_RUNNING
                runResponder(sock)
            } catch (e: Exception) {
                fail(e)
            }
        }, "gba-bt-guest").also { it.start() }
    }

    private fun precheck(): Boolean {
        if (adapter == null) { error = "Bluetooth not available on this device."; state = S_ERROR; return false }
        if (!adapter.isEnabled) { error = "Bluetooth is off — turn it on and retry."; state = S_ERROR; return false }
        if (!hasConnectPerm()) {
            error = "Needs the Nearby devices permission — grant it and retry."
            state = S_ERROR
            requestConnectPerm()
            return false
        }
        return true
    }

    // Host loop: write a packet stamped with send-time, read the echo, record RTT.
    private fun runInitiator(sock: BluetoothSocket) {
        val out = DataOutputStream(sock.outputStream)
        val din = DataInputStream(sock.inputStream)
        val buf = ByteArray(PKT)
        val echo = ByteArray(PKT)
        var seq = 0
        while (running) {
            val t0 = System.nanoTime()
            // first 4 bytes = seq (lets us sanity-check the echo); rest zero
            buf[0] = (seq ushr 24).toByte(); buf[1] = (seq ushr 16).toByte()
            buf[2] = (seq ushr 8).toByte(); buf[3] = seq.toByte()
            out.write(buf); out.flush()
            din.readFully(echo)
            val us = ((System.nanoTime() - t0) / 1000L).toInt()
            if (us in 0..60_000_000) addSample(us)
            seq++
        }
    }

    // Guest loop: read a packet, echo it straight back (as fast as possible).
    private fun runResponder(sock: BluetoothSocket) {
        val out = DataOutputStream(sock.outputStream)
        val din = DataInputStream(sock.inputStream)
        val buf = ByteArray(PKT)
        while (running) {
            din.readFully(buf)
            out.write(buf); out.flush()
        }
    }

    private fun reset(newState: Int) {
        error = ""; partner = ""
        synchronized(sampleLock) { sampleCount = 0; sampleWrite = 0 }
        running = true
        state = newState
    }

    private fun fail(e: Exception) {
        if (running) { error = e.message ?: e.javaClass.simpleName; state = S_ERROR }
        else state = S_IDLE // a clean stop closed the socket
    }

    fun stop() {
        running = false
        try { server?.close() } catch (_: Exception) {}
        try { socket?.close() } catch (_: Exception) {}
        server = null; socket = null
        worker = null
        if (state != S_ERROR) state = S_IDLE
    }

    fun dispose() { stop() }
}
