// LAN discovery for live collaboration (lib/platform/nsd.dart) over "caw/nsd": NsdManager advertises this device's
// hosted session as _caw._tcp with the TXT record the Dart side built (non-secret facts only), and discovers and
// resolves others', one resolve at a time (the queue holds each name once, takes at most 8 new names per 10 s and
// drops extras), calling back "found" and "lost". A Wi-Fi multicast lock is held while
// discovering or advertising. The Dart side validates every record: they come from anyone on the network.
//
// developer.android.com, read 2026-12-04: NsdManager (registerService, discoverServices, resolveService: deprecated
// in API 34 in favour of registerServiceInfoCallback, which is API 34+ only, so the one-shot resolve serves every
// version this app supports; "Wi-Fi Multicast Lock": before T extensions 7, apps must hold a MulticastLock to
// receive mDNS packets, even in the foreground) and WifiManager.MulticastLock (needs CHANGE_WIFI_MULTICAST_STATE;
// released automatically if the app exits or crashes).
package com.kmandevr.caw

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.net.Inet4Address

class LanDiscovery(context: Context, private val channel: MethodChannel) : MethodChannel.MethodCallHandler {
    private val app = context.applicationContext
    private val nsd: NsdManager? = app.getSystemService(NsdManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private var registration: NsdManager.RegistrationListener? = null
    private var discovery: NsdManager.DiscoveryListener? = null
    private val pending = ArrayDeque<NsdServiceInfo>()
    private val newNames = ArrayDeque<Long>()
    private var resolving = false
    private var lock: WifiManager.MulticastLock? = null
    private var closed = false

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "register" -> register(call, result)
            "unregister" -> {
                unregister()
                result.success(null)
            }
            "startDiscovery" -> result.success(startDiscovery(call.argument<String>("type") ?: SERVICE_TYPE))
            "stopDiscovery" -> {
                stopDiscovery()
                result.success(null)
            }
            "lanAddress" -> result.success(lanAddress())
            else -> result.notImplemented()
        }
    }

    // The advertisement: answered once NsdManager registered it (true) or refused it (false).
    private fun register(call: MethodCall, result: MethodChannel.Result) {
        val manager = nsd ?: return result.success(false)
        val name = call.argument<String>("name")?.take(MAX_NAME) ?: return result.success(false)
        val port = call.argument<Int>("port") ?: return result.success(false)
        val txt = call.argument<Map<String, String>>("txt") ?: emptyMap()
        if (port !in 1..65535 || txt.size > MAX_TXT) return result.success(false)
        val type = call.argument<String>("type") ?: SERVICE_TYPE
        unregister()
        var answered = false
        fun answer(ok: Boolean) = main.post {
            if (!answered) {
                answered = true
                result.success(ok)
            }
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {
                answer(true)
            }
            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) {
                main.post { if (registration === this) registration = null; releaseLockIfIdle() }
                answer(false)
            }
            override fun onServiceUnregistered(info: NsdServiceInfo) {}
            override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) {}
        }
        try {
            val info = NsdServiceInfo()
            info.serviceName = name
            info.serviceType = type
            info.port = port
            for ((k, v) in txt) info.setAttribute(k, v)  // IllegalArgumentException for a key NSD refuses
            acquireLock()
            registration = listener
            manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (_: RuntimeException) {
            registration = null
            releaseLockIfIdle()
            answer(false)
        }
    }

    private fun unregister() {
        val listener = registration ?: return
        registration = null
        try {
            nsd?.unregisterService(listener)
        } catch (_: IllegalArgumentException) {
            // Never registered, or already gone.
        }
        releaseLockIfIdle()
    }

    private fun startDiscovery(type: String): Boolean {
        val manager = nsd ?: return false
        if (discovery != null) return true
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {}
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                main.post {
                    if (discovery === this) discovery = null
                    releaseLockIfIdle()
                }
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) {
                main.post {
                    if (discovery !== this) return@post
                    // One entry per name (the newest). Names not waiting already come at most NEW_PER_WINDOW per
                    // WINDOW_MS and only while the queue has room, extras dropped, so a flood of fake names can't
                    // push out what waits (the Dart side applies the same rate to the list).
                    val waiting = pending.removeAll { it.serviceName == info.serviceName }
                    if (!waiting) {
                        val now = SystemClock.elapsedRealtime()
                        while (newNames.isNotEmpty() && now - newNames.first() >= WINDOW_MS) newNames.removeFirst()
                        if (newNames.size >= NEW_PER_WINDOW || pending.size >= MAX_PENDING) return@post
                        newNames.addLast(now)
                    }
                    pending.addLast(info)
                    resolveNext()
                }
            }
            override fun onServiceLost(info: NsdServiceInfo) {
                val name = info.serviceName ?: return
                main.post { if (discovery === this) channel.invokeMethod("lost", mapOf("name" to name)) }
            }
        }
        return try {
            acquireLock()
            discovery = listener
            manager.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, listener)
            true
        } catch (_: RuntimeException) {
            discovery = null
            releaseLockIfIdle()
            false
        }
    }

    private fun stopDiscovery() {
        val listener = discovery ?: return
        discovery = null
        pending.clear()
        try {
            nsd?.stopServiceDiscovery(listener)
        } catch (_: IllegalArgumentException) {
            // Already stopped.
        }
        releaseLockIfIdle()
    }

    // One resolve at a time: the one-shot resolve fails with FAILURE_ALREADY_ACTIVE when another is running.
    @Suppress("DEPRECATION")
    private fun resolveNext() {
        val manager = nsd ?: return
        if (resolving || discovery == null) return
        val next = pending.removeFirstOrNull() ?: return
        resolving = true
        val listener = object : NsdManager.ResolveListener {
            override fun onServiceResolved(info: NsdServiceInfo) {
                val record = recordOf(info)
                main.post {
                    resolving = false
                    if (record != null && discovery != null && !closed) channel.invokeMethod("found", record)
                    resolveNext()
                }
            }
            override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                main.post {
                    resolving = false
                    resolveNext()
                }
            }
        }
        try {
            manager.resolveService(next, listener)
        } catch (_: RuntimeException) {
            resolving = false
            main.post { resolveNext() }
        }
    }

    // The record for the Dart side, roughly bounded here too; the Dart side checks every field.
    @Suppress("DEPRECATION")
    private fun recordOf(info: NsdServiceInfo): Map<String, Any>? {
        val name = info.serviceName ?: return null
        val host = info.host?.hostAddress ?: return null
        val attributes = info.attributes ?: emptyMap()
        if (name.length > MAX_NAME * 2 || attributes.size > MAX_TXT) return null
        val txt = HashMap<String, ByteArray>()
        for ((k, v) in attributes) txt[k] = v ?: ByteArray(0)
        return mapOf("name" to name, "host" to host.substringBefore('%'), "port" to info.port, "txt" to txt)
    }

    // This device's private IPv4 address on the active network when that is Wi-Fi or Ethernet and not a VPN, for the
    // host to bind to (developer.android.com ConnectivityManager getActiveNetwork, getNetworkCapabilities and
    // getLinkProperties, read 2026-12-04: each needs ACCESS_NETWORK_STATE).
    private fun lanAddress(): String? {
        return try {
            val cm = app.getSystemService(ConnectivityManager::class.java) ?: return null
            val network = cm.activeNetwork ?: return null
            val caps = cm.getNetworkCapabilities(network) ?: return null
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return null
            if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) return null
            val props = cm.getLinkProperties(network) ?: return null
            props.linkAddresses.map { it.address }.firstOrNull { it is Inet4Address && it.isSiteLocalAddress }?.hostAddress
        } catch (_: RuntimeException) {
            null
        }
    }

    private fun acquireLock() {
        if (lock?.isHeld == true) return
        val wifi = app.getSystemService(WifiManager::class.java) ?: return
        try {
            lock = wifi.createMulticastLock("caw:nsd").apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (_: RuntimeException) {
            lock = null
        }
    }

    private fun releaseLockIfIdle() {
        if (registration != null || discovery != null) return
        try {
            lock?.let { if (it.isHeld) it.release() }
        } catch (_: RuntimeException) {
        }
        lock = null
    }

    /** The activity is going away: the advertisement and the discovery go with its engine. */
    fun close() {
        closed = true
        stopDiscovery()
        unregister()
    }

    companion object {
        const val SERVICE_TYPE = "_caw._tcp"
        private const val MAX_NAME = 63
        private const val MAX_TXT = 16
        private const val MAX_PENDING = 32
        private const val NEW_PER_WINDOW = 8
        private const val WINDOW_MS = 10_000L
    }
}
