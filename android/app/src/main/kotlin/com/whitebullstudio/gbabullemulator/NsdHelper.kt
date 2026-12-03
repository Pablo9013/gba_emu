package com.whitebullstudio.gbabullemulator

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

// LAN discovery for Wi-Fi link play (v2.0 M3): the host advertises a small mDNS
// service so the joiner can find it without typing an IP. Host advertises
// {name, port} under SERVICE_TYPE; the joiner browses, resolves each found
// service to a host:port, and streams them to Dart over an EventChannel. The net
// link itself (gba_link_net.c) still carries the game — this only trades contact
// info. Pure convenience: a manual-IP fallback stays in the UI.
//
// All NSD callbacks arrive on binder threads; every EventSink / Flutter touch is
// posted to the main thread. resolveService can only run one at a time on most
// Android versions ("listener already in use"), so resolves are queued.
class NsdHelper(private val context: Context, messenger: io.flutter.plugin.common.BinaryMessenger) {
    companion object {
        private const val SERVICE_TYPE = "_gbapocket._tcp."
        private const val METHOD_CHANNEL = "gba/nsd"
        private const val EVENT_CHANNEL = "gba/nsd_events"
    }

    private val main = Handler(Looper.getMainLooper())
    private val nsd: NsdManager? = context.getSystemService(Context.NSD_SERVICE) as? NsdManager
    private var events: EventChannel.EventSink? = null

    private var registrationListener: NsdManager.RegistrationListener? = null
    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null

    // Serialize resolves (NsdManager rejects concurrent ones).
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false

    init {
        MethodChannel(messenger, METHOD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "advertise" -> {
                    val name = call.argument<String>("name") ?: "GBA player"
                    val port = call.argument<Int>("port") ?: 0
                    advertise(name, port)
                    result.success(null)
                }
                "stopAdvertise" -> { stopAdvertise(); result.success(null) }
                "startDiscovery" -> { startDiscovery(); result.success(null) }
                "stopDiscovery" -> { stopDiscovery(); result.success(null) }
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, EVENT_CHANNEL).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(args: Any?, sink: EventChannel.EventSink?) { events = sink }
            override fun onCancel(args: Any?) { events = null }
        })
    }

    private fun emit(map: Map<String, Any?>) {
        main.post { events?.success(map) }
    }

    // --- host: advertise ------------------------------------------------------

    private fun advertise(name: String, port: Int) {
        val manager = nsd ?: return
        stopAdvertise()
        val info = NsdServiceInfo().apply {
            serviceName = name
            serviceType = SERVICE_TYPE
            setPort(port)
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {}
            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) {}
            override fun onServiceUnregistered(info: NsdServiceInfo) {}
            override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) {}
        }
        registrationListener = listener
        try {
            manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (_: Exception) {
            registrationListener = null
        }
    }

    private fun stopAdvertise() {
        val manager = nsd ?: return
        registrationListener?.let {
            try { manager.unregisterService(it) } catch (_: Exception) {}
        }
        registrationListener = null
    }

    // --- joiner: discover -----------------------------------------------------

    private fun startDiscovery() {
        val manager = nsd ?: return
        stopDiscovery()
        acquireMulticastLock()
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {}
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                try { manager.stopServiceDiscovery(this) } catch (_: Exception) {}
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) {
                if (info.serviceType.trimEnd('.') == SERVICE_TYPE.trimEnd('.')) {
                    enqueueResolve(info)
                }
            }
            override fun onServiceLost(info: NsdServiceInfo) {
                emit(mapOf("event" to "lost", "name" to info.serviceName))
            }
        }
        discoveryListener = listener
        try {
            manager.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (_: Exception) {
            discoveryListener = null
            releaseMulticastLock()
        }
    }

    private fun stopDiscovery() {
        val manager = nsd ?: return
        discoveryListener?.let {
            try { manager.stopServiceDiscovery(it) } catch (_: Exception) {}
        }
        discoveryListener = null
        synchronized(resolveQueue) { resolveQueue.clear(); resolving = false }
        releaseMulticastLock()
    }

    private fun enqueueResolve(info: NsdServiceInfo) {
        synchronized(resolveQueue) {
            resolveQueue.addLast(info)
            if (!resolving) resolveNext()
        }
    }

    private fun resolveNext() {
        val manager = nsd ?: return
        val info: NsdServiceInfo
        synchronized(resolveQueue) {
            val next = resolveQueue.removeFirstOrNull()
            if (next == null) { resolving = false; return }
            resolving = true
            info = next
        }
        val listener = object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                synchronized(resolveQueue) { resolveNext() }
            }
            override fun onServiceResolved(resolved: NsdServiceInfo) {
                val host = hostAddress(resolved)
                if (host != null) {
                    emit(mapOf(
                        "event" to "resolved",
                        "name" to resolved.serviceName,
                        "host" to host,
                        "port" to resolved.port))
                }
                synchronized(resolveQueue) { resolveNext() }
            }
        }
        try {
            manager.resolveService(info, listener)
        } catch (_: Exception) {
            synchronized(resolveQueue) { resolveNext() }
        }
    }

    @Suppress("DEPRECATION")
    private fun hostAddress(info: NsdServiceInfo): String? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            // host is deprecated on API 34+ in favour of hostAddresses; prefer IPv4.
            val v4 = info.hostAddresses.firstOrNull { it.address.size == 4 }
            return (v4 ?: info.hostAddresses.firstOrNull())?.hostAddress
        }
        return info.host?.hostAddress
    }

    private fun acquireMulticastLock() {
        if (multicastLock?.isHeld == true) return
        val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return
        multicastLock = wm.createMulticastLock("gba:nsd").apply {
            setReferenceCounted(false)
            try { acquire() } catch (_: Exception) {}
        }
    }

    private fun releaseMulticastLock() {
        multicastLock?.let { if (it.isHeld) try { it.release() } catch (_: Exception) {} }
        multicastLock = null
    }

    // Tear everything down (called from Activity onDestroy).
    fun dispose() {
        stopAdvertise()
        stopDiscovery()
        events = null
    }
}
