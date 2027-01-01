package com.whitebullstudio.gbabullemulator

import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID

// BT2: connecting two phones over Bluetooth RFCOMM for link play. Mirrors the Wi-Fi
// connect flow (NsdHelper + gba_link_net), but the byte stream is an RFCOMM socket fed
// through the BT1 byte-ring transport (BluetoothLinkPump + gba_link_net_create_bt).
//
// Host: opens an RFCOMM server socket on the app's service UUID, (optionally) makes the
// device discoverable, generates a 4-digit session code, accepts one client, and writes
// the code. Join: lists paired + freshly-discovered devices, connects (pairing on
// demand), reads the code. Both sides show the code; the joiner confirms it matches the
// host's screen (defends against connecting to the wrong same-app device). On confirm,
// Dart creates the native BT link (gba_link_net_create_bt) and hands the handle back via
// attach(), which starts the pump on the held socket. All socket I/O is off the main
// thread; events go to Dart over an EventChannel.
class BluetoothLink(private val activity: Activity, messenger: io.flutter.plugin.common.BinaryMessenger) {
    companion object {
        private const val METHOD_CHANNEL = "gba/bt_link"
        private const val EVENT_CHANNEL = "gba/bt_link_events"
        // The real link's RFCOMM service UUID (distinct from BT0's measurement UUID).
        private val SERVICE_UUID: UUID = UUID.fromString("b17e57a0-9c4e-4b1a-9c0d-1114b17e57a1")
        private const val SERVICE_NAME = "PocketGBALink"
        private const val CODE_LEN = 4
    }

    private val main = Handler(Looper.getMainLooper())
    private val adapter: BluetoothAdapter? = BluetoothAdapter.getDefaultAdapter()
    private var events: EventChannel.EventSink? = null

    @Volatile private var worker: Thread? = null
    @Volatile private var server: BluetoothServerSocket? = null
    @Volatile private var socket: BluetoothSocket? = null   // held between connect and attach()
    @Volatile private var pump: BluetoothLinkPump? = null
    @Volatile private var discovering = false
    private var discoveryReceiver: BroadcastReceiver? = null

    // Only log connect/host failures in debuggable (dev) builds — release builds stay silent (and
    // never emit the paired device's BT address to logcat). Uses the debuggable flag rather than
    // BuildConfig.DEBUG, which Flutter's Android build doesn't generate by default.
    private val logDebug: Boolean =
        (activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
    private fun logBt(msg: String, e: Throwable) { if (logDebug) Log.e("gba.bt", msg, e) }

    init {
        MethodChannel(messenger, METHOD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "available" -> result.success(mapOf(
                    "supported" to (adapter != null), "enabled" to (adapter?.isEnabled == true)))
                "ensurePermissions" -> result.success(ensurePermissions())
                "paired" -> result.success(pairedDevices())
                "startDiscovery" -> { startDiscovery(); result.success(null) }
                "stopDiscovery" -> { stopDiscovery(); result.success(null) }
                "host" -> { startHost(call.argument<String>("code") ?: "0000"); result.success(null) }
                "join" -> { startJoin(call.argument<String>("address")); result.success(null) }
                "exchangeSaves" -> exchangeSaves(call.argument<Boolean>("isHost") ?: false,
                    call.argument<String>("saveA"), call.argument<String>("saveB"), result)
                "attach" -> { attach(call.argument<Long>("handle") ?: 0L); result.success(null) }
                "stop" -> { stop(); result.success(null) }
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, EVENT_CHANNEL).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(args: Any?, sink: EventChannel.EventSink?) { events = sink }
            override fun onCancel(args: Any?) { events = null }
        })
    }

    private fun emit(map: Map<String, Any?>) { main.post { events?.success(map) } }

    // --- permissions ------------------------------------------------------------
    // Returns true if everything needed is already granted; otherwise requests the
    // missing ones (the caller retries after the grant). CONNECT: host/join. SCAN:
    // discovery (31+). ADVERTISE: making the host discoverable (31+). On < 31 the legacy
    // BLUETOOTH/BLUETOOTH_ADMIN cover connect, and discovery needs fine location.
    private fun ensurePermissions(): Boolean {
        val need = ArrayList<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            for (p in arrayOf("android.permission.BLUETOOTH_CONNECT",
                    "android.permission.BLUETOOTH_SCAN", "android.permission.BLUETOOTH_ADVERTISE")) {
                if (activity.checkSelfPermission(p) != PackageManager.PERMISSION_GRANTED) need.add(p)
            }
        } else {
            val loc = "android.permission.ACCESS_FINE_LOCATION"
            if (activity.checkSelfPermission(loc) != PackageManager.PERMISSION_GRANTED) need.add(loc)
        }
        if (need.isEmpty()) return true
        activity.requestPermissions(need.toTypedArray(), 0x7B02)
        return false
    }

    private fun hasConnect(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        return activity.checkSelfPermission("android.permission.BLUETOOTH_CONNECT") ==
            PackageManager.PERMISSION_GRANTED
    }
    private fun deviceName(d: BluetoothDevice): String = try { d.name ?: d.address } catch (_: SecurityException) { d.address }

    private fun pairedDevices(): List<Map<String, String>> {
        if (adapter == null || !hasConnect()) return emptyList()
        return try {
            adapter.bondedDevices.orEmpty().map { mapOf("name" to deviceName(it), "address" to it.address, "paired" to "1") }
        } catch (_: SecurityException) { emptyList() }
    }

    // --- discovery (nearby, unpaired) ------------------------------------------
    private fun startDiscovery() {
        val a = adapter ?: return
        if (!hasConnect()) return
        stopDiscovery()
        val filter = IntentFilter(BluetoothDevice.ACTION_FOUND)
        discoveryReceiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) {
                if (intent.action == BluetoothDevice.ACTION_FOUND) {
                    val dev: BluetoothDevice? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
                        intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
                    else @Suppress("DEPRECATION") intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
                    if (dev != null) emit(mapOf("event" to "found",
                        "name" to deviceName(dev), "address" to dev.address, "paired" to
                        (if (dev.bondState == BluetoothDevice.BOND_BONDED) "1" else "0")))
                }
            }
        }
        activity.registerReceiver(discoveryReceiver, filter)
        try { a.startDiscovery(); discovering = true } catch (_: SecurityException) { stopDiscovery() }
    }

    private fun stopDiscovery() {
        discovering = false
        val a = adapter
        if (a != null) try { a.cancelDiscovery() } catch (_: SecurityException) {}
        discoveryReceiver?.let { try { activity.unregisterReceiver(it) } catch (_: Exception) {} }
        discoveryReceiver = null
    }

    // --- host: RFCOMM server, accept, write the code ----------------------------
    private fun startHost(code: String) {
        val a = adapter ?: run { emit(err("Bluetooth not available")); return }
        if (!a.isEnabled) { emit(err("Bluetooth is off")); return }
        if (!hasConnect()) { emit(err("Needs the Nearby devices permission")); return }
        resetLinkState() // drop any leftover socket/server/pump from a previous role (role-swap reconnect)
        requestDiscoverable()
        val th = Thread({
            try {
                val srv = a.listenUsingRfcommWithServiceRecord(SERVICE_NAME, SERVICE_UUID)
                server = srv
                val sock = srv.accept() // blocks until a client connects (or close() throws)
                try { srv.close() } catch (_: Exception) {}; server = null
                socket = sock
                sock.outputStream.write(code.toByteArray(Charsets.US_ASCII)) // send the session code
                sock.outputStream.flush()
                emit(mapOf("event" to "connected", "remote" to deviceName(sock.remoteDevice), "code" to code))
            } catch (e: Exception) {
                logBt("host failed", e)
                emit(err(e.message ?: "host failed"))
            }
        }, "gba-bt-host")
        worker = th
        th.start()
    }

    // Make this phone discoverable for ~2 min so an unpaired joiner can find it.
    private fun requestDiscoverable() {
        try {
            val intent = Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE)
                .putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, 120)
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            activity.startActivity(intent)
        } catch (_: Exception) { /* user can still connect from the paired list */ }
    }

    // --- join: connect to a device, read the code -------------------------------
    private fun startJoin(address: String?) {
        val a = adapter ?: run { emit(err("Bluetooth not available")); return }
        if (address.isNullOrEmpty()) { emit(err("No device selected")); return }
        if (!hasConnect()) { emit(err("Needs the Nearby devices permission")); return }
        stopDiscovery()
        resetLinkState() // drop any leftover socket/server/pump from a previous role (role-swap reconnect)
        val th = Thread({
            val dev = a.getRemoteDevice(address)
            // Retry the connect: the host's accept() may not be listening yet right after a reconnect,
            // and on a role swap (this phone was the host last session) Android can hand back a stale
            // SDP/RFCOMM channel for the reverse-direction connect — a single attempt then fails and
            // the joiner never gets the code. Each attempt makes a FRESH socket (a failed
            // BluetoothSocket can't be reused) which re-runs SDP, so a retry picks up the right record.
            var lastErr: Exception? = null
            for (attempt in 0 until 6) {
                if (Thread.currentThread() !== worker) return@Thread // superseded by a newer call / stop()
                var sock: BluetoothSocket? = null
                try {
                    a.cancelDiscovery() // active discovery starves RFCOMM connects
                    sock = dev.createRfcommSocketToServiceRecord(SERVICE_UUID)
                    sock.connect() // triggers OS pairing if not yet bonded; blocks until connected
                    socket = sock
                    val buf = ByteArray(CODE_LEN)
                    var off = 0
                    while (off < CODE_LEN) { val n = sock.inputStream.read(buf, off, CODE_LEN - off); if (n < 0) break; off += n }
                    val code = String(buf, 0, off, Charsets.US_ASCII)
                    emit(mapOf("event" to "codeReceived", "remote" to deviceName(dev), "code" to code))
                    return@Thread
                } catch (e: Exception) {
                    lastErr = e
                    logBt("join connect attempt $attempt to $address failed", e)
                    try { sock?.close() } catch (_: Exception) {}
                    try { Thread.sleep(500) } catch (_: InterruptedException) { return@Thread }
                }
            }
            emit(err(lastErr?.message ?: "connect failed"))
        }, "gba-bt-join")
        worker = th
        th.start()
    }

    // Close any leftover socket/server/pump before starting a new host/join. stop() already does this
    // on a clean teardown, but re-starting in the OTHER role reuses this one Kotlin object, so be
    // defensive: a lingering server record or half-open socket from the previous role breaks the
    // reverse-direction RFCOMM connect.
    private fun resetLinkState() {
        pump?.stop(); pump = null
        try { server?.close() } catch (_: Exception) {}; server = null
        try { socket?.close() } catch (_: Exception) {}; socket = null
    }

    // Save-sync over the held RFCOMM socket, BEFORE attach (Together needs both consoles' current
    // saves equalized or the two phones desync — same exchange as together_save_sync.dart, but BT
    // has no TCP so it runs here on the socket). Length-prefixed (4B big-endian) per file; 0 = no
    // save (the receiver deletes its local copy so both start that console fresh). Fixed order:
    // host sends A then receives B; join receives A then sends B. Runs on a worker; completes the
    // method result when done. Must happen after the code exchange and before attach (sequential
    // on the same stream, matched on both sides).
    private fun exchangeSaves(isHost: Boolean, saveA: String?, saveB: String?, result: MethodChannel.Result) {
        val sock = socket
        if (sock == null) { result.error("no_socket", "not connected", null); return }
        Thread({
            try {
                if (isHost) { sendFile(sock, saveA); recvFile(sock, saveB) }
                else { recvFile(sock, saveA); sendFile(sock, saveB) }
                main.post { result.success(null) }
            } catch (e: Exception) {
                main.post { result.error("exchange_failed", e.message ?: "save sync failed", null) }
            }
        }, "gba-bt-savesync").start()
    }

    private fun sendFile(sock: BluetoothSocket, path: String?) {
        val f = if (path != null) File(path) else null
        val bytes = if (f != null && f.exists()) f.readBytes() else ByteArray(0)
        val len = ByteBuffer.allocate(4).order(ByteOrder.BIG_ENDIAN).putInt(bytes.size).array()
        sock.outputStream.write(len)
        if (bytes.isNotEmpty()) sock.outputStream.write(bytes)
        sock.outputStream.flush()
    }

    private fun recvFile(sock: BluetoothSocket, path: String?) {
        val len = ByteBuffer.wrap(readN(sock, 4)).order(ByteOrder.BIG_ENDIAN).int
        if (len < 0) throw java.io.IOException("bad save length")
        if (len == 0) { if (path != null) File(path).delete(); return }
        val data = readN(sock, len)
        if (path != null) File(path).writeBytes(data)
    }

    private fun readN(sock: BluetoothSocket, n: Int): ByteArray {
        val buf = ByteArray(n)
        var off = 0
        while (off < n) {
            val r = sock.inputStream.read(buf, off, n - off)
            if (r < 0) throw java.io.IOException("socket closed before all bytes arrived")
            off += r
        }
        return buf
    }

    // Dart created the native link and gives us the ByteTransport handle: start pumping
    // the held socket. The link's net thread now exchanges bytes through the rings.
    private fun attach(handle: Long) {
        val sock = socket
        if (sock == null || handle == 0L) { emit(err("no socket to attach")); return }
        val p = BluetoothLinkPump(sock, handle)
        pump = p
        p.start()
        emit(mapOf("event" to "attached"))
    }

    fun stop() {
        stopDiscovery()
        pump?.stop(); pump = null
        try { server?.close() } catch (_: Exception) {}; server = null
        try { socket?.close() } catch (_: Exception) {}; socket = null
        worker = null
    }

    fun dispose() { stop(); events = null }

    private fun err(msg: String) = mapOf("event" to "error", "message" to msg)
}
