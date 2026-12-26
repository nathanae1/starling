package org.starlingsocial.starling

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.aware.AttachCallback
import android.net.wifi.aware.DiscoverySessionCallback
import android.net.wifi.aware.PeerHandle
import android.net.wifi.aware.PublishConfig
import android.net.wifi.aware.PublishDiscoverySession
import android.net.wifi.aware.SubscribeConfig
import android.net.wifi.aware.SubscribeDiscoverySession
import android.net.wifi.aware.WifiAwareManager
import android.net.wifi.aware.WifiAwareNetworkInfo
import android.net.wifi.aware.WifiAwareNetworkSpecifier
import android.net.wifi.aware.WifiAwareSession
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.system.OsConstants
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Wave 2 (#9) — Wi-Fi Aware (NAN, Android API 26+) proximity discovery &
 * local loopback TCP proxy plugin.
 *
 * Parallel to [MdnsPlugin]:
 * - Publishes & subscribes to `"starling_aware"` over Wi-Fi Aware without
 *   needing a shared router or disrupting existing Wi-Fi / cellular routes.
 * - Requests a secondary `TRANSPORT_WIFI_AWARE` data-path per discovered peer
 *   and bridges a local loopback `ServerSocket` (`127.0.0.1:<proxyPort>`) to
 *   the peer's `shelf` HTTP server over `network.socketFactory`, emitting
 *   `peer-found` / `peer-lost` events on `org.starlingsocial.wifi_aware/peers`.
 * - Falls back gracefully (no-op, `isSupported == false`) when hardware, OS,
 *   or runtime permissions do not support Wi-Fi Aware.
 */
class WifiAwarePlugin : FlutterPlugin, MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    companion object {
        private const val METHOD_CHANNEL = "org.starlingsocial.wifi_aware"
        private const val EVENT_CHANNEL = "org.starlingsocial.wifi_aware/peers"
        private const val SERVICE_NAME = "starling_aware"
        private const val OPEN_DATAPATH_MSG = "OPEN"
        private const val TAG = "WifiAwarePlugin"
    }

    private data class PeerLink(
        val pubkey: String,
        val peerHandle: PeerHandle,
        val remotePort: Int,
        val networkCallback: ConnectivityManager.NetworkCallback,
        @Volatile var proxyServer: ServerSocket? = null,
        val active: AtomicBoolean = AtomicBoolean(true),
    )

    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val proxyExecutor = Executors.newCachedThreadPool()

    private var appContext: Context? = null
    private var awareManager: WifiAwareManager? = null
    private var connectivityManager: ConnectivityManager? = null

    private var stateReceiver: BroadcastReceiver? = null
    private var session: WifiAwareSession? = null
    private var publishSession: PublishDiscoverySession? = null
    private var subscribeSession: SubscribeDiscoverySession? = null

    private var advertisedPubkey: String? = null
    private var advertisedPort: Int = 0

    private val subscriberLinks = ConcurrentHashMap<String, PeerLink>()
    private val publisherCallbacks = ConcurrentHashMap<PeerHandle, ConnectivityManager.NetworkCallback>()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val ctx = binding.applicationContext
        appContext = ctx
        methodChannel = MethodChannel(binding.binaryMessenger, METHOD_CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        eventChannel = EventChannel(binding.binaryMessenger, EVENT_CHANNEL).also {
            it.setStreamHandler(this)
        }
        connectivityManager =
            ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            ctx.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE)
        ) {
            awareManager = ctx.getSystemService(Context.WIFI_AWARE_SERVICE) as? WifiAwareManager
            registerStateReceiver(ctx)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        tearDownInternal(emitCleared = false)
        unregisterStateReceiver()
        methodChannel?.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        methodChannel = null
        eventChannel = null
        awareManager = null
        connectivityManager = null
        appContext = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isSupported" -> {
                result.success(isAwareSupported())
            }
            "start" -> {
                val pubkey = call.argument<String>("pubkey")
                val port = call.argument<Int>("port")
                if (pubkey == null || port == null) {
                    result.error("invalid-args", "start requires pubkey + port", null)
                    return
                }
                startAware(pubkey, port, result)
            }
            "stop" -> {
                tearDownInternal(emitCleared = true)
                result.success(null)
            }
            "rescan" -> {
                rescanAware(result)
            }
            else -> result.notImplemented()
        }
    }

    private fun isAwareSupported(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        val ctx = appContext ?: return false
        if (!ctx.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE)) return false
        return awareManager?.isAvailable == true
    }

    private fun registerStateReceiver(ctx: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val filter = IntentFilter(WifiAwareManager.ACTION_WIFI_AWARE_STATE_CHANGED)
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                val mgr = awareManager ?: return
                if (!mgr.isAvailable) {
                    tearDownSessionsOnly(emitCleared = true)
                } else {
                    val pk = advertisedPubkey
                    val pt = advertisedPort
                    if (pk != null && pt > 0 && session == null) {
                        attachAndStart(pk, pt)
                    }
                }
            }
        }
        stateReceiver = receiver
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ctx.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            ctx.registerReceiver(receiver, filter)
        }
    }

    private fun unregisterStateReceiver() {
        val ctx = appContext
        val receiver = stateReceiver
        stateReceiver = null
        if (ctx != null && receiver != null) {
            try {
                ctx.unregisterReceiver(receiver)
            } catch (_: Throwable) {
            }
        }
    }

    private fun startAware(pubkey: String, port: Int, result: MethodChannel.Result) {
        if (!isAwareSupported()) {
            // Graceful fallback to mDNS-only when hardware/OS unsupported.
            result.success(null)
            return
        }
        tearDownInternal(emitCleared = false)
        advertisedPubkey = pubkey
        advertisedPort = port
        attachAndStart(pubkey, port)
        result.success(null)
    }

    private fun rescanAware(result: MethodChannel.Result) {
        val pk = advertisedPubkey
        val pt = advertisedPort
        if (pk == null || pt <= 0 || !isAwareSupported()) {
            result.success(null)
            return
        }
        tearDownInternal(emitCleared = true)
        advertisedPubkey = pk
        advertisedPort = pt
        attachAndStart(pk, pt)
        result.success(null)
    }

    @SuppressLint("MissingPermission")
    private fun attachAndStart(pubkey: String, port: Int) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val mgr = awareManager ?: return
        try {
            mgr.attach(
                object : AttachCallback() {
                    override fun onAttached(wifiAwareSession: WifiAwareSession) {
                        if (advertisedPubkey != pubkey) {
                            wifiAwareSession.close()
                            return
                        }
                        session = wifiAwareSession
                        startPublish(wifiAwareSession, pubkey, port)
                        startSubscribe(wifiAwareSession, pubkey)
                    }

                    override fun onAttachFailed() {
                        Log.w(TAG, "Wi-Fi Aware attach failed; falling back to mDNS")
                    }
                },
                mainHandler,
            )
        } catch (se: SecurityException) {
            // Missing NEARBY_WIFI_DEVICES / ACCESS_FINE_LOCATION — degrade cleanly.
            Log.w(TAG, "Wi-Fi Aware permission not granted; falling back to mDNS: ${se.message}")
        } catch (t: Throwable) {
            Log.w(TAG, "Wi-Fi Aware attach threw: ${t.message}")
        }
    }

    @SuppressLint("MissingPermission")
    private fun startPublish(
        wifiAwareSession: WifiAwareSession,
        pubkey: String,
        port: Int,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val ssi = "$pubkey:$port".toByteArray(Charsets.UTF_8)
        val config = PublishConfig.Builder()
            .setServiceName(SERVICE_NAME)
            .setServiceSpecificInfo(ssi)
            .build()
        try {
            wifiAwareSession.publish(
                config,
                object : DiscoverySessionCallback() {
                    override fun onPublishStarted(session: PublishDiscoverySession) {
                        publishSession = session
                    }

                    override fun onMessageReceived(peerHandle: PeerHandle, message: ByteArray) {
                        val text = String(message, Charsets.UTF_8)
                        if (text == OPEN_DATAPATH_MSG) {
                            val pub = publishSession ?: return
                            acceptPublisherDataPath(pub, peerHandle, port)
                        }
                    }

                    override fun onSessionTerminated() {
                        publishSession = null
                    }
                },
                mainHandler,
            )
        } catch (t: Throwable) {
            Log.w(TAG, "Wi-Fi Aware publish failed: ${t.message}")
        }
    }

    @SuppressLint("MissingPermission")
    private fun startSubscribe(
        wifiAwareSession: WifiAwareSession,
        localPubkey: String,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val config = SubscribeConfig.Builder()
            .setServiceName(SERVICE_NAME)
            .build()
        try {
            wifiAwareSession.subscribe(
                config,
                object : DiscoverySessionCallback() {
                    override fun onSubscribeStarted(session: SubscribeDiscoverySession) {
                        subscribeSession = session
                    }

                    override fun onServiceDiscovered(
                        peerHandle: PeerHandle,
                        serviceSpecificInfo: ByteArray?,
                        matchFilter: MutableList<ByteArray>?,
                    ) {
                        val ssi = serviceSpecificInfo?.let { String(it, Charsets.UTF_8) } ?: return
                        val sep = ssi.lastIndexOf(':')
                        if (sep <= 0 || sep >= ssi.length - 1) return
                        val remotePubkey = ssi.substring(0, sep)
                        val remotePort = ssi.substring(sep + 1).toIntOrNull() ?: return
                        if (remotePubkey.isEmpty() || remotePubkey == localPubkey) return
                        val sub = subscribeSession ?: return
                        openSubscriberDataPath(sub, peerHandle, remotePubkey, remotePort)
                    }

                    override fun onServiceLost(peerHandle: PeerHandle, reason: Int) {
                        val entry = subscriberLinks.entries.firstOrNull {
                            it.value.peerHandle == peerHandle
                        } ?: return
                        removePeerLink(entry.key, emitLost = true)
                    }

                    override fun onSessionTerminated() {
                        subscribeSession = null
                    }
                },
                mainHandler,
            )
        } catch (t: Throwable) {
            Log.w(TAG, "Wi-Fi Aware subscribe failed: ${t.message}")
        }
    }

    private fun acceptPublisherDataPath(
        pubSession: PublishDiscoverySession,
        peerHandle: PeerHandle,
        shelfPort: Int,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        val cm = connectivityManager ?: return
        if (publisherCallbacks.containsKey(peerHandle)) return

        val specifier = WifiAwareNetworkSpecifier.Builder(pubSession, peerHandle)
            .setPort(shelfPort)
            .setTransportProtocol(OsConstants.IPPROTO_TCP)
            .build()
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI_AWARE)
            .setNetworkSpecifier(specifier)
            .build()

        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onLost(network: Network) {
                publisherCallbacks.remove(peerHandle)?.let {
                    try {
                        cm.unregisterNetworkCallback(it)
                    } catch (_: Throwable) {
                    }
                }
            }
        }
        publisherCallbacks[peerHandle] = cb
        try {
            cm.requestNetwork(request, cb)
        } catch (t: Throwable) {
            publisherCallbacks.remove(peerHandle)
            Log.w(TAG, "publisher requestNetwork failed: ${t.message}")
        }
    }

    private fun openSubscriberDataPath(
        subSession: SubscribeDiscoverySession,
        peerHandle: PeerHandle,
        remotePubkey: String,
        remotePort: Int,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        if (subscriberLinks.containsKey(remotePubkey)) return
        val cm = connectivityManager ?: return

        // Notify publisher to bind its side of the Wi-Fi Aware data path.
        try {
            subSession.sendMessage(peerHandle, 1, OPEN_DATAPATH_MSG.toByteArray(Charsets.UTF_8))
        } catch (t: Throwable) {
            Log.w(TAG, "sendMessage OPEN failed: ${t.message}")
            return
        }

        val specifier = WifiAwareNetworkSpecifier.Builder(subSession, peerHandle).build()
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI_AWARE)
            .setNetworkSpecifier(specifier)
            .build()

        lateinit var link: PeerLink
        val callback = object : ConnectivityManager.NetworkCallback() {
            @Volatile
            private var resolvedNetwork: Network? = null

            override fun onAvailable(network: Network) {
                resolvedNetwork = network
            }

            override fun onCapabilitiesChanged(
                network: Network,
                networkCapabilities: NetworkCapabilities,
            ) {
                val info = networkCapabilities.transportInfo as? WifiAwareNetworkInfo ?: return
                val peerIp = info.peerIpv6Addr ?: return
                val targetPort = if (info.port > 0) info.port else remotePort
                val net = resolvedNetwork ?: network
                if (link.proxyServer == null && link.active.get()) {
                    startLoopbackProxy(link, net, peerIp, targetPort)
                }
            }

            override fun onLost(network: Network) {
                removePeerLink(remotePubkey, emitLost = true)
            }

            override fun onUnavailable() {
                removePeerLink(remotePubkey, emitLost = false)
            }
        }

        link = PeerLink(
            pubkey = remotePubkey,
            peerHandle = peerHandle,
            remotePort = remotePort,
            networkCallback = callback,
        )
        if (subscriberLinks.putIfAbsent(remotePubkey, link) != null) return

        try {
            cm.requestNetwork(request, callback, 15_000)
        } catch (t: Throwable) {
            subscriberLinks.remove(remotePubkey)
            Log.w(TAG, "subscriber requestNetwork failed: ${t.message}")
        }
    }

    private fun startLoopbackProxy(
        link: PeerLink,
        network: Network,
        peerAddr: InetAddress,
        targetPort: Int,
    ) {
        val server = try {
            ServerSocket(0, 16, InetAddress.getLoopbackAddress())
        } catch (e: IOException) {
            Log.w(TAG, "loopback proxy bind failed: ${e.message}")
            return
        }
        link.proxyServer = server
        val proxyPort = server.localPort

        proxyExecutor.execute {
            while (link.active.get() && !server.isClosed) {
                val localClient = try {
                    server.accept()
                } catch (_: IOException) {
                    break
                }
                proxyExecutor.execute {
                    bridgeSocket(localClient, network, peerAddr, targetPort)
                }
            }
        }

        emit(
            mapOf(
                "event" to "peer-found",
                "pubkey" to link.pubkey,
                "host" to "127.0.0.1",
                "port" to proxyPort,
            ),
        )
    }

    private fun bridgeSocket(
        localClient: Socket,
        network: Network,
        peerAddr: InetAddress,
        targetPort: Int,
    ) {
        var remote: Socket? = null
        try {
            remote = network.socketFactory.createSocket(peerAddr, targetPort)
            val remoteSocket = remote
            val pumpDown = proxyExecutor.submit {
                try {
                    remoteSocket.getInputStream().copyTo(localClient.getOutputStream())
                } catch (_: IOException) {
                } finally {
                    try {
                        localClient.shutdownOutput()
                    } catch (_: Throwable) {
                    }
                }
            }
            try {
                localClient.getInputStream().copyTo(remoteSocket.getOutputStream())
            } catch (_: IOException) {
            } finally {
                try {
                    remoteSocket.shutdownOutput()
                } catch (_: Throwable) {
                }
            }
            try {
                pumpDown.get()
            } catch (_: Throwable) {
            }
        } catch (_: Throwable) {
        } finally {
            try {
                localClient.close()
            } catch (_: Throwable) {
            }
            try {
                remote?.close()
            } catch (_: Throwable) {
            }
        }
    }

    private fun removePeerLink(pubkey: String, emitLost: Boolean) {
        val link = subscriberLinks.remove(pubkey) ?: return
        link.active.set(false)
        try {
            link.proxyServer?.close()
        } catch (_: Throwable) {
        }
        try {
            connectivityManager?.unregisterNetworkCallback(link.networkCallback)
        } catch (_: Throwable) {
        }
        if (emitLost) {
            emit(mapOf("event" to "peer-lost", "pubkey" to pubkey))
        }
    }

    private fun tearDownSessionsOnly(emitCleared: Boolean) {
        val cm = connectivityManager
        for (key in subscriberLinks.keys.toList()) {
            removePeerLink(key, emitLost = false)
        }
        for ((_, cb) in publisherCallbacks.entries.toList()) {
            try {
                cm?.unregisterNetworkCallback(cb)
            } catch (_: Throwable) {
            }
        }
        publisherCallbacks.clear()

        try {
            publishSession?.close()
        } catch (_: Throwable) {
        }
        publishSession = null

        try {
            subscribeSession?.close()
        } catch (_: Throwable) {
        }
        subscribeSession = null

        try {
            session?.close()
        } catch (_: Throwable) {
        }
        session = null

        if (emitCleared) {
            emit(mapOf("event" to "cleared"))
        }
    }

    private fun tearDownInternal(emitCleared: Boolean) {
        advertisedPubkey = null
        advertisedPort = 0
        tearDownSessionsOnly(emitCleared = emitCleared)
    }

    private fun emit(payload: Map<String, Any>) {
        mainHandler.post { eventSink?.success(payload) }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }
}
