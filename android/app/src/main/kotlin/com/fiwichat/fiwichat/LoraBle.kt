package com.fiwichat.fiwichat

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import java.util.UUID
import java.util.concurrent.ConcurrentLinkedQueue

/**
 * Boîtier LoRa « Meshtastic » relié en Bluetooth basse consommation.
 *
 * Le boîtier expose trois « cases » Bluetooth : ToRadio (on y écrit un
 * paquet à émettre), FromRadio (on y lit les paquets reçus, un par un,
 * jusqu'à une lecture vide) et FromNum (le boîtier nous prévient qu'il y a
 * du nouveau). Tout le reste (comprendre les paquets, découper, chiffrer)
 * est fait en Dart (lib/lora.dart).
 *
 * Android n'accepte qu'une opération Bluetooth à la fois : elles passent
 * donc par une petite file. La connexion est en « autoConnect » : quand le
 * boîtier revient à portée, Android s'y reconnecte tout seul.
 */
@SuppressLint("MissingPermission")
object LoraBle {
    private val SERVICE = UUID.fromString("6ba1b218-15a8-461f-9fa8-5dcae273eafd")
    private val TO_RADIO = UUID.fromString("f75c76d2-129e-4dad-a1dd-7866124401e7")
    private val FROM_RADIO = UUID.fromString("2c55e69e-4993-11ed-b878-0242ac120002")
    private val FROM_NUM = UUID.fromString("ed9da18c-a800-4f66-a670-aa7547e34453")
    private val CCCD = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

    private val main = Handler(Looper.getMainLooper())
    private var appContext: Context? = null
    private var gatt: BluetoothGatt? = null
    private var wanted: String? = null

    @Volatile private var state = "off"
    @Volatile private var error = ""
    private val inbox = ConcurrentLinkedQueue<ByteArray>()

    // File des opérations Bluetooth (une à la fois).
    private val ops = ArrayDeque<() -> Boolean>()
    private var busy = false
    private var opToken = 0
    private var reading = false

    // ---------- Recherche ----------
    private val found = LinkedHashMap<String, Map<String, Any>>()
    private var scanCb: ScanCallback? = null

    private fun adapter(c: Context) =
        (c.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    fun startScan(c: Context): Boolean {
        val scanner = adapter(c)?.bluetoothLeScanner ?: return false
        stopScan(c)
        synchronized(found) { found.clear() }
        val cb = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) {
                val rec = result.scanRecord
                val name = rec?.deviceName ?: result.device.name ?: ""
                val hasService = rec?.serviceUuids?.contains(ParcelUuid(SERVICE)) == true
                if (!hasService && !name.contains("meshtastic", ignoreCase = true)) return
                synchronized(found) {
                    found[result.device.address] = mapOf(
                        "address" to result.device.address,
                        "name" to name.ifEmpty { "Boîtier LoRa" },
                        "rssi" to result.rssi,
                    )
                }
            }
        }
        return try {
            val settings = ScanSettings.Builder()
                .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
                .build()
            scanner.startScan(null, settings, cb)
            scanCb = cb
            true
        } catch (e: Exception) {
            false
        }
    }

    fun scanResults(): List<Map<String, Any>> = synchronized(found) { found.values.toList() }

    fun stopScan(c: Context) {
        val cb = scanCb ?: return
        scanCb = null
        try {
            adapter(c)?.bluetoothLeScanner?.stopScan(cb)
        } catch (e: Exception) {
        }
    }

    // ---------- Connexion ----------
    fun connect(c: Context, address: String): Boolean {
        appContext = c.applicationContext
        val a = adapter(c) ?: return false
        if (wanted == address && gatt != null) return true
        disconnect()
        wanted = address
        return try {
            val dev = a.getRemoteDevice(address)
            state = "connecting"
            error = ""
            gatt = dev.connectGatt(appContext, true, callback, BluetoothDevice.TRANSPORT_LE)
            true
        } catch (e: Exception) {
            state = "error"
            error = e.message ?: "connexion impossible"
            false
        }
    }

    fun disconnect() {
        wanted = null
        resetOps()
        try {
            gatt?.disconnect()
            gatt?.close()
        } catch (e: Exception) {
        }
        gatt = null
        state = "off"
        inbox.clear()
    }

    fun state(): Map<String, Any> = mapOf("state" to state, "error" to error)

    fun read(): List<ByteArray> {
        val out = ArrayList<ByteArray>()
        while (true) {
            out.add(inbox.poll() ?: break)
            if (out.size >= 64) break
        }
        return out
    }

    fun write(data: ByteArray): Boolean {
        if (state != "connected") return false
        enqueue {
            val g = gatt ?: return@enqueue false
            val ch = g.getService(SERVICE)?.getCharacteristic(TO_RADIO) ?: return@enqueue false
            writeChar(g, ch, data)
        }
        // Après un envoi, le boîtier a souvent quelque chose à dire.
        readAll()
        return true
    }

    private fun writeChar(g: BluetoothGatt, ch: BluetoothGattCharacteristic, data: ByteArray): Boolean =
        if (Build.VERSION.SDK_INT >= 33) {
            g.writeCharacteristic(ch, data, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) ==
                BluetoothGatt.GATT_SUCCESS
        } else {
            @Suppress("DEPRECATION")
            run {
                ch.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                ch.value = data
                g.writeCharacteristic(ch)
            }
        }

    private fun readAll() {
        if (reading) return
        reading = true
        enqueue { readOnce() }
    }

    private fun readOnce(): Boolean {
        val g = gatt ?: return false.also { reading = false }
        val ch = g.getService(SERVICE)?.getCharacteristic(FROM_RADIO)
            ?: return false.also { reading = false }
        val ok = g.readCharacteristic(ch)
        if (!ok) reading = false
        return ok
    }

    // ---------- File d'opérations ----------
    private fun enqueue(op: () -> Boolean) {
        main.post {
            ops.addLast(op)
            next()
        }
    }

    private fun next() {
        if (busy) return
        while (ops.isNotEmpty()) {
            val op = ops.removeFirst()
            val started = try { op() } catch (e: Exception) { false }
            if (started) {
                busy = true
                val token = ++opToken
                // Pas de réponse au bout de 5 s : on passe à la suite.
                main.postDelayed({
                    if (busy && token == opToken) {
                        busy = false
                        reading = false
                        next()
                    }
                }, 5000)
                return
            }
        }
    }

    private fun opDone() {
        main.post {
            busy = false
            opToken++
            next()
        }
    }

    private fun resetOps() {
        main.post {
            ops.clear()
            busy = false
            reading = false
            opToken++
        }
    }

    // ---------- Réponses du Bluetooth ----------
    private val callback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                state = "connecting"
                resetOps()
                main.post { if (!g.requestMtu(512)) g.discoverServices() }
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                resetOps()
                if (wanted != null) {
                    state = "connecting"
                    // Erreur 133 et compagnie : on recommence proprement.
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        val addr = wanted
                        main.postDelayed({
                            val c = appContext
                            if (c != null && addr != null && wanted == addr) {
                                try { gatt?.close() } catch (e: Exception) {}
                                gatt = null
                                connect(c, addr)
                            }
                        }, 5000)
                    } else {
                        try { g.connect() } catch (e: Exception) {}
                    }
                } else {
                    state = "off"
                }
            }
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            main.post { g.discoverServices() }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            val svc = g.getService(SERVICE)
            if (svc == null) {
                state = "error"
                error = "Ce n'est pas un boîtier Meshtastic"
                return
            }
            val num = svc.getCharacteristic(FROM_NUM)
            if (num == null) {
                state = "connected"
                return
            }
            g.setCharacteristicNotification(num, true)
            val d = num.getDescriptor(CCCD)
            if (d == null) {
                state = "connected"
                return
            }
            enqueue {
                if (Build.VERSION.SDK_INT >= 33) {
                    g.writeDescriptor(d, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) ==
                        BluetoothGatt.GATT_SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    run {
                        d.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                        g.writeDescriptor(d)
                    }
                }
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) {
            if (status == BluetoothGatt.GATT_SUCCESS) {
                state = "connected"
            } else {
                needPairing(g)
            }
            opDone()
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            if (status != BluetoothGatt.GATT_SUCCESS) needPairing(g)
            opDone()
        }

        // Android 13 et plus.
        override fun onCharacteristicRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray, status: Int) {
            onRead(g, value, status)
        }

        @Deprecated("Android 12 et moins")
        @Suppress("DEPRECATION")
        override fun onCharacteristicRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            onRead(g, ch.value ?: ByteArray(0), status)
        }

        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray) {
            readAll()
        }

        @Deprecated("Android 12 et moins")
        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic) {
            readAll()
        }
    }

    private fun onRead(g: BluetoothGatt, value: ByteArray, status: Int) {
        if (status != BluetoothGatt.GATT_SUCCESS) {
            reading = false
            needPairing(g)
            opDone()
            return
        }
        if (value.isEmpty()) {
            reading = false
            opDone()
            return
        }
        if (inbox.size < 2000) inbox.add(value)
        // Encore un : on relit jusqu'à une lecture vide (devant la file).
        main.post {
            busy = false
            opToken++
            ops.addFirst { readOnce() }
            next()
        }
    }

    /** Le boîtier demande un code d'appairage : Android affiche la fenêtre. */
    private fun needPairing(g: BluetoothGatt) {
        val dev = g.device
        if (dev.bondState == BluetoothDevice.BOND_NONE) {
            state = "pairing"
            try { dev.createBond() } catch (e: Exception) {}
            // Une fois appairé, on reprend depuis le début.
            main.postDelayed({
                if (wanted != null && dev.bondState == BluetoothDevice.BOND_BONDED) {
                    state = "connecting"
                    try { g.discoverServices() } catch (e: Exception) {}
                }
            }, 15000)
        }
    }
}
