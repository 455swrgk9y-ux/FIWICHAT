package com.fiwichat.fiwichat

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.IBinder
import java.io.File
import java.net.InetSocketAddress
import java.net.Socket
import org.torproject.jni.TorService

/**
 * Tor dans FIWICHAT, pour le « pont internet » (en option, éteint au départ).
 *
 * Tor tourne dans l'appli (bibliothèque tor-android du Guardian Project) et
 * ouvre un service caché .onion : les autres ponts appellent cette adresse,
 * et Tor amène leurs connexions sur 127.0.0.1:localPort, où FIWICHAT (Dart,
 * lib/tor_bridge.dart) les attend. Pour appeler les autres ponts, FIWICHAT
 * passe par le port SOCKS de Tor.
 *
 * Personne ne voit l'adresse IP de l'autre : ni les ponts entre eux, ni
 * l'opérateur (qui voit seulement que le téléphone utilise Tor).
 */
object TorBridge {
    private var appContext: Context? = null
    private var service: TorService? = null
    private var connection: ServiceConnection? = null
    private var relay: SocksRelay? = null
    @Volatile private var error = ""

    private fun onionDir(ctx: Context) = File(ctx.filesDir, "pont_tor")

    /** Le réseau qui a vraiment internet (données mobiles, Wi-Fi avec internet…). */
    private fun internetNetwork(ctx: Context): Network? {
        val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return null
        fun ok(n: Network?): Boolean {
            val c = n?.let { cm.getNetworkCapabilities(it) } ?: return false
            return c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                c.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        }
        val active = cm.activeNetwork
        if (ok(active)) return active
        @Suppress("DEPRECATION")
        return cm.allNetworks.firstOrNull { ok(it) }
    }

    private fun openOnInternet(ctx: Context, host: String, port: Int): Socket {
        val net = internetNetwork(ctx)
        val s = Socket()
        val addr = if (net != null) {
            net.bindSocket(s)
            InetSocketAddress(net.getByName(host), port)
        } else {
            InetSocketAddress(host, port)
        }
        try {
            s.connect(addr, 20_000)
        } catch (e: Exception) {
            s.close()
            throw e
        }
        return s
    }

    @Synchronized
    fun start(ctx: Context, localPort: Int, onionPort: Int): Boolean {
        if (connection != null) return true
        val app = ctx.applicationContext
        appContext = app
        error = ""
        return try {
            val r = SocksRelay { host, port -> openOnInternet(app, host, port) }
            relay = r
            val conf = buildString {
                append("Socks5Proxy 127.0.0.1:${r.port}\n")
                append("HiddenServiceDir ${onionDir(app).absolutePath}\n")
                append("HiddenServicePort $onionPort 127.0.0.1:$localPort\n")
                append("AvoidDiskWrites 1\n")
            }
            TorService.getTorrc(app).writeText(conf)
            val conn = object : ServiceConnection {
                override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                    service = (binder as? TorService.LocalBinder)?.service
                }

                override fun onServiceDisconnected(name: ComponentName?) {
                    service = null
                }
            }
            connection = conn
            val ok = app.bindService(Intent(app, TorService::class.java), conn, Context.BIND_AUTO_CREATE)
            if (!ok) {
                error = "Tor n'a pas pu démarrer"
                stop()
            }
            ok
        } catch (e: Exception) {
            error = e.message ?: "$e"
            stop()
            false
        }
    }

    @Synchronized
    fun stop() {
        val app = appContext
        val c = connection
        connection = null
        service = null
        if (app != null && c != null) {
            try { app.unbindService(c) } catch (e: Exception) {}
        }
        relay?.close()
        relay = null
    }

    /** Effacement d'urgence : Tor arrêté, clé de l'adresse .onion effacée. */
    fun wipe(ctx: Context) {
        stop()
        try { onionDir(ctx.applicationContext).deleteRecursively() } catch (e: Exception) {}
    }

    /** État pour l'écran (lu toutes les 2 s, hors du fil principal). */
    fun status(): Map<String, Any?> {
        val app = appContext
        val s = service
        var progress = 0
        var socks: Int? = null
        if (s != null) {
            try {
                val phase = s.getInfo("status/bootstrap-phase") ?: ""
                progress = Regex("PROGRESS=(\\d+)").find(phase)?.groupValues?.get(1)?.toInt() ?: 0
                socks = s.socksPort.takeIf { it > 0 }
            } catch (e: Exception) {
                // Tor démarre encore.
            }
        }
        val onion = try {
            app?.let { File(onionDir(it), "hostname").takeIf { f -> f.exists() }?.readText()?.trim() }
        } catch (e: Exception) {
            null
        }
        return mapOf(
            "running" to (connection != null),
            "progress" to progress,
            "socksPort" to socks,
            "onion" to onion,
            "error" to error.ifEmpty { null },
        )
    }
}
