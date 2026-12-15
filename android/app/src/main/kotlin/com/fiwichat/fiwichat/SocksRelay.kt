package com.fiwichat.fiwichat

import java.io.Closeable
import java.io.DataInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket

/**
 * Tout petit proxy SOCKS5 local (127.0.0.1 seulement) pour Tor.
 *
 * Pourquoi : quand le téléphone est sur un routeur Wi-Fi SANS internet et que
 * les données mobiles sont allumées, FIWICHAT s'accroche au Wi-Fi (pour
 * trouver les téléphones du routeur). Tor, qui tourne dans l'appli, n'aurait
 * alors plus internet. Tor passe donc par ce relais, qui ouvre ses connexions
 * sur le réseau qui a internet (données mobiles ou autre Wi-Fi), via [open].
 *
 * Ne dépend pas d'Android : testé sur un ordinateur.
 */
class SocksRelay(
    /** Ouvre une connexion vers (adresse, port) sur le bon réseau. */
    private val open: (host: String, port: Int) -> Socket,
) : Closeable {
    private val server = ServerSocket(0, 32, InetAddress.getByName("127.0.0.1"))
    @Volatile private var closed = false

    val port: Int get() = server.localPort

    init {
        Thread({
            while (!closed) {
                val c = try {
                    server.accept()
                } catch (e: IOException) {
                    break
                }
                Thread({ handle(c) }, "fiwi-socks").apply { isDaemon = true }.start()
            }
        }, "fiwi-socks-accept").apply { isDaemon = true }.start()
    }

    private fun reply(o: OutputStream, code: Int) {
        o.write(byteArrayOf(5, code.toByte(), 0, 1, 0, 0, 0, 0, 0, 0))
        o.flush()
    }

    private fun handle(c: Socket) {
        var out: Socket? = null
        try {
            c.soTimeout = 30_000
            val i = DataInputStream(c.getInputStream())
            val o = c.getOutputStream()
            if (i.readUnsignedByte() != 5) throw IOException("pas SOCKS5")
            i.readFully(ByteArray(i.readUnsignedByte())) // méthodes proposées
            o.write(byteArrayOf(5, 0)) // sans mot de passe
            o.flush()
            val ver = i.readUnsignedByte()
            val cmd = i.readUnsignedByte()
            i.readUnsignedByte()
            val host = when (i.readUnsignedByte()) {
                1 -> InetAddress.getByAddress(ByteArray(4).also { i.readFully(it) }).hostAddress
                4 -> InetAddress.getByAddress(ByteArray(16).also { i.readFully(it) }).hostAddress
                3 -> String(ByteArray(i.readUnsignedByte()).also { i.readFully(it) }, Charsets.US_ASCII)
                else -> { reply(o, 8); return }
            }
            val port = i.readUnsignedShort()
            if (ver != 5 || cmd != 1 || host == null) { reply(o, 7); return }
            val s = try {
                open(host, port)
            } catch (e: Exception) {
                reply(o, 5) // connexion refusée
                return
            }
            out = s
            reply(o, 0)
            c.soTimeout = 0
            val t = Thread({ pipe(s.getInputStream(), o, c, s) }, "fiwi-socks-in")
            t.isDaemon = true
            t.start()
            pipe(i, s.getOutputStream(), c, s)
        } catch (e: Exception) {
            // Connexion perdue : Tor en ouvrira une autre.
        } finally {
            if (out == null) closeQuietly(c)
        }
    }

    private fun pipe(from: InputStream, to: OutputStream, a: Socket, b: Socket) {
        val buf = ByteArray(16 * 1024)
        try {
            while (true) {
                val n = from.read(buf)
                if (n < 0) break
                to.write(buf, 0, n)
                to.flush()
            }
        } catch (e: IOException) {
        } finally {
            closeQuietly(a)
            closeQuietly(b)
        }
    }

    private fun closeQuietly(s: Socket) {
        try { s.close() } catch (e: IOException) {}
    }

    override fun close() {
        closed = true
        try { server.close() } catch (e: IOException) {}
    }
}
