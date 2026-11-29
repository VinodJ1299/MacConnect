package com.macconnect.companion.networking

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel

data class DiscoveredMacEndpoint(
    val serviceName: String,
    val serviceType: String,
    val hostAddress: String? = null,
    val port: Int? = null,
    val resolved: Boolean = false,
)

sealed class DiscoveryState {
    data object Idle : DiscoveryState()
    data object Browsing : DiscoveryState()
    data class WifiUnavailable(val reason: String) : DiscoveryState()
    data class Failed(val reason: String) : DiscoveryState()
}

interface NsdDiscoveryProtocol {
    fun startDiscovery(
        onStateChanged: (DiscoveryState) -> Unit,
        onEndpointsChanged: (List<DiscoveredMacEndpoint>) -> Unit,
    )

    fun stopDiscovery()
}

/**
 * Bonjour / mDNS service discovery using `android.net.nsd.NsdManager` and Wi-Fi `NetworkCallback`.
 * Never fabricates Mac endpoints when none are advertising on the local Wi-Fi subnet.
 */
class NsdDiscoveryManager(
    context: Context,
) : NsdDiscoveryProtocol {

    private val appContext = context.applicationContext
    private val nsdManager = appContext.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val connectivityManager =
        appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val discovered = linkedMapOf<String, DiscoveredMacEndpoint>()

    @Synchronized
    override fun startDiscovery(
        onStateChanged: (DiscoveryState) -> Unit,
        onEndpointsChanged: (List<DiscoveredMacEndpoint>) -> Unit,
    ) {
        stopDiscovery()

        if (!isWifiConnected()) {
            AppLogger.log(LogLevel.WARN, "Discovery", "Wi-Fi transport not active; skipping NSD browse")
            onStateChanged(DiscoveryState.WifiUnavailable("Connect to local Wi-Fi to discover your Mac."))
            return
        }

        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onLost(network: Network) {
                if (!isWifiConnected()) {
                    AppLogger.log(LogLevel.WARN, "Discovery", "Wi-Fi connection lost during discovery")
                    onStateChanged(DiscoveryState.WifiUnavailable("Wi-Fi disconnected."))
                }
            }
        }
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .build()
        connectivityManager.registerNetworkCallback(request, callback)
        networkCallback = callback

        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(regType: String) {
                AppLogger.log(LogLevel.INFO, "Discovery", "NsdManager started browsing $regType")
                onStateChanged(DiscoveryState.Browsing)
            }

            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                val key = "${serviceInfo.serviceName}|${serviceInfo.serviceType}"
                synchronized(discovered) {
                    discovered[key] = DiscoveredMacEndpoint(
                        serviceName = serviceInfo.serviceName,
                        serviceType = serviceInfo.serviceType,
                    )
                    onEndpointsChanged(discovered.values.toList())
                }
                resolveEndpoint(serviceInfo, key, onEndpointsChanged)
            }

            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                val key = "${serviceInfo.serviceName}|${serviceInfo.serviceType}"
                synchronized(discovered) {
                    discovered.remove(key)
                    onEndpointsChanged(discovered.values.toList())
                }
            }

            override fun onDiscoveryStopped(serviceType: String) {
                AppLogger.log(LogLevel.INFO, "Discovery", "NsdManager stopped browsing $serviceType")
                onStateChanged(DiscoveryState.Idle)
            }

            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                AppLogger.log(LogLevel.ERROR, "Discovery", "Start discovery failed code=$errorCode")
                onStateChanged(DiscoveryState.Failed("NSD error code $errorCode"))
            }

            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                AppLogger.log(LogLevel.WARN, "Discovery", "Stop discovery failed code=$errorCode")
            }
        }

        discoveryListener = listener
        nsdManager.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
    }

    @Suppress("DEPRECATION")
    private fun resolveEndpoint(
        serviceInfo: NsdServiceInfo,
        key: String,
        onEndpointsChanged: (List<DiscoveredMacEndpoint>) -> Unit,
    ) {
        nsdManager.resolveService(
            serviceInfo,
            object : NsdManager.ResolveListener {
                override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                    AppLogger.log(LogLevel.WARN, "Discovery", "Resolve failed code=$errorCode")
                }

                override fun onServiceResolved(info: NsdServiceInfo) {
                    val host = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                        info.hostAddresses.firstOrNull()?.hostAddress
                    } else {
                        info.host?.hostAddress
                    }
                    synchronized(discovered) {
                        discovered[key] = DiscoveredMacEndpoint(
                            serviceName = info.serviceName,
                            serviceType = info.serviceType,
                            hostAddress = host,
                            port = info.port,
                            resolved = host != null,
                        )
                        onEndpointsChanged(discovered.values.toList())
                    }
                }
            },
        )
    }

    @Synchronized
    override fun stopDiscovery() {
        discoveryListener?.let { listener ->
            runCatching { nsdManager.stopServiceDiscovery(listener) }
        }
        discoveryListener = null

        networkCallback?.let { cb ->
            runCatching { connectivityManager.unregisterNetworkCallback(cb) }
        }
        networkCallback = null

        synchronized(discovered) {
            discovered.clear()
        }
    }

    private fun isWifiConnected(): Boolean {
        val active = connectivityManager.activeNetwork ?: return false
        val caps = connectivityManager.getNetworkCapabilities(active) ?: return false
        return caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
    }

    companion object {
        const val SERVICE_TYPE = "_macconnect._tcp."
    }
}
