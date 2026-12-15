package com.fiwichat.fiwichat

import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ComponentName
import android.content.Context
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.Intent
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.os.Handler
import java.net.Inet4Address
import android.os.Build
import android.provider.Settings
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSuggestion
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import java.io.File
import java.security.SecureRandom
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        // Android impose que le nom d'un réseau Wi-Fi Direct commence par "DIRECT-xy-".
        // Suivi de 4 caractères au hasard à chaque ouverture : plusieurs
        // téléphones peuvent accueillir des invités côte à côte (chacun son
        // réseau, environ 8 invités par téléphone) sans se mélanger.
        const val GUEST_SSID_PREFIX = "DIRECT-FC-FIWICHAT-"
        const val GROUP_OWNER_IP = "192.168.49.1"
    }

    private var multicastLock: WifiManager.MulticastLock? = null
    private var p2pManager: WifiP2pManager? = null
    private var p2pChannel: WifiP2pManager.Channel? = null

    // ---- Routeur Wi-Fi sans internet ----
    // Quand le Wi-Fi n'a pas internet et que les données mobiles sont allumées,
    // Android envoie tout par le réseau mobile : les téléphones du même routeur
    // ne se trouveraient plus. FIWICHAT reste alors accroché au Wi-Fi.
    private var wifiNetwork: Network? = null
    private var wifiCaps: NetworkCapabilities? = null
    private var boundToWifi = false
    private var guestOpen = false
    private var wifiCallback: ConnectivityManager.NetworkCallback? = null

    private fun connectivity(): ConnectivityManager? =
        getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager

    private fun watchWifi() {
        if (wifiCallback != null) return
        val cm = connectivity() ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                wifiNetwork = network
                updateBinding()
            }

            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                wifiNetwork = network
                wifiCaps = caps
                updateBinding()
            }

            override fun onLost(network: Network) {
                if (network == wifiNetwork) {
                    wifiNetwork = null
                    wifiCaps = null
                }
                updateBinding()
            }
        }
        try {
            val req = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build()
            cm.registerNetworkCallback(req, cb, Handler(mainLooper))
            wifiCallback = cb
        } catch (e: Exception) {
            // Pas grave : FIWICHAT marche quand même dans la plupart des cas.
        }
    }

    private fun wifiHasInternet(): Boolean =
        wifiCaps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true

    private fun updateBinding() {
        val cm = connectivity() ?: return
        val wifi = wifiNetwork
        val want = wifi != null && !wifiHasInternet() && cm.activeNetwork != wifi && !guestOpen
        try {
            if (want && cm.boundNetworkForProcess != wifi) {
                boundToWifi = cm.bindProcessToNetwork(wifi)
            } else if (!want && boundToWifi) {
                cm.bindProcessToNetwork(null)
                boundToWifi = false
            }
        } catch (e: Exception) {
            boundToWifi = false
        }
    }

    /**
     * Enregistre le Wi-Fi du routeur dans le téléphone : il s'y connectera tout
     * seul dès qu'il sera à portée. Android 11+ : une fenêtre demande « Enregistrer
     * ce réseau ? ». Android 10 : le téléphone propose une notification.
     * Réponses : "dialog", "suggested", "error".
     */
    private fun rememberWifi(ssid: String, password: String): String {
        if (ssid.isEmpty()) return "error"
        return try {
            val b = WifiNetworkSuggestion.Builder().setSsid(ssid)
            if (password.isNotEmpty()) b.setWpa2Passphrase(password)
            val suggestion = b.build()
            if (Build.VERSION.SDK_INT >= 30) {
                val i = Intent(Settings.ACTION_WIFI_ADD_NETWORKS).apply {
                    putParcelableArrayListExtra(Settings.EXTRA_WIFI_NETWORK_LIST, arrayListOf(suggestion))
                }
                startActivity(i)
                "dialog"
            } else {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                val code = wm.addNetworkSuggestions(listOf(suggestion))
                if (code == WifiManager.STATUS_NETWORK_SUGGESTIONS_SUCCESS ||
                    code == WifiManager.STATUS_NETWORK_SUGGESTIONS_ERROR_ADD_DUPLICATE
                ) "suggested" else "error"
            }
        } catch (e: Exception) {
            "error"
        }
    }

    /** Le Wi-Fi auquel ce téléphone est connecté (nom, internet ou pas, adresse du routeur). */
    @Suppress("DEPRECATION")
    private fun wifiInfo(): Map<String, Any?> {
        val wifi = wifiNetwork
        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        var ssid: String? = null
        try {
            val raw = wm?.connectionInfo?.ssid
            if (raw != null && raw != "<unknown ssid>" && raw != WifiManager.UNKNOWN_SSID) {
                ssid = raw.removeSurrounding("\"")
            }
        } catch (e: Exception) {
        }
        var rssi: Int? = null
        try {
            val r = wm?.connectionInfo?.rssi
            if (r != null && r > -127 && r < 0) rssi = r
        } catch (e: Exception) {
        }
        var gateway: String? = null
        var ip: String? = null
        var prefix: Int? = null
        try {
            val lp = if (wifi != null) connectivity()?.getLinkProperties(wifi) else null
            // Mon adresse sur ce Wi-Fi et la taille du réseau (ex. 24 = 254 adresses).
            val la = lp?.linkAddresses?.firstOrNull { it.address is Inet4Address }
            if (la != null) {
                ip = la.address.hostAddress
                prefix = la.prefixLength
            }
            gateway = lp?.routes
                ?.firstOrNull { it.isDefaultRoute && it.gateway is Inet4Address }
                ?.gateway?.hostAddress
            if (gateway == null) {
                val g = wm?.dhcpInfo?.gateway ?: 0
                if (g != 0) {
                    gateway = "${g and 0xff}.${(g shr 8) and 0xff}.${(g shr 16) and 0xff}.${(g shr 24) and 0xff}"
                }
            }
        } catch (e: Exception) {
        }
        return mapOf(
            "connected" to (wifi != null),
            "ssid" to ssid,
            "internet" to wifiHasInternet(),
            "stayOnWifi" to boundToWifi,
            "gateway" to gateway,
            "rssi" to rssi,
            "ip" to ip,
            "prefix" to prefix,
        )
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        watchWifi()
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "fiwichat/wifi")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "acquireMulticastLock" -> {
                        acquireMulticastLock()
                        result.success(true)
                    }
                    "startGuestHotspot" -> startGuestHotspot(result)
                    "getApkPath" -> result.success(applicationInfo.sourceDir)
                    "radioStatus" -> result.success(radioStatus())
                    "lastLocation" -> result.success(lastLocation())
                    // Boîtier LoRa (Meshtastic) en Bluetooth : voir LoraBle.kt.
                    "loraStartScan" -> result.success(LoraBle.startScan(applicationContext))
                    "loraScanResults" -> result.success(LoraBle.scanResults())
                    "loraStopScan" -> { LoraBle.stopScan(applicationContext); result.success(true) }
                    "loraConnect" -> result.success(
                        LoraBle.connect(applicationContext, call.argument<String>("address") ?: "")
                    )
                    "loraDisconnect" -> { LoraBle.disconnect(); result.success(true) }
                    "loraState" -> result.success(LoraBle.state())
                    "loraWrite" -> result.success(LoraBle.write(call.argument<ByteArray>("data") ?: ByteArray(0)))
                    "loraRead" -> result.success(LoraBle.read())
                    "startLocating" -> result.success(locator.start())
                    "locating" -> result.success(locator.current())
                    "stopLocating" -> { locator.stop(); result.success(true) }
                    "startHeading" -> result.success(locator.startHeading())
                    "heading" -> result.success(locator.heading())
                    "stopHeading" -> { locator.stopHeading(); result.success(true) }
                    "wifiInfo" -> result.success(wifiInfo())
                    "rememberWifi" -> result.success(
                        rememberWifi(call.argument<String>("ssid") ?: "", call.argument<String>("password") ?: "")
                    )
                    "appVersion" -> result.success(appVersion())
                    "shareDir" -> result.success(File(cacheDir, "share").apply { mkdirs() }.absolutePath)
                    "mediaDir" -> result.success(File(filesDir, "media").apply { mkdirs() }.absolutePath)
                    "openFile" -> result.success(
                        openFile(call.argument<String>("path") ?: "", call.argument<String>("mime") ?: "*/*", share = false)
                    )
                    "shareFile" -> result.success(
                        openFile(call.argument<String>("path") ?: "", call.argument<String>("mime") ?: "*/*", share = true)
                    )
                    "installApk" -> result.success(installApk(call.argument<String>("path") ?: ""))
                    "secureScreen" -> {
                        // Code PIN choisi : ni capture d'écran, ni aperçu dans les applis récentes.
                        if (call.argument<Boolean>("on") == true) {
                            window.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                        } else {
                            window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                        }
                        result.success(true)
                    }
                    "openUrl" -> result.success(openUrl(call.argument<String>("url") ?: ""))
                    "openRadioSettings" -> result.success(openRadioSettings(call.argument<String>("which")))
                    "shareApk" -> shareApk(
                        call.argument<String>("via"),
                        call.argument<String>("guide"),
                        call.argument<String>("guideName"),
                        result,
                    )
                    "startKeepAlive" -> {
                        try {
                            startForegroundService(Intent(this, KeepAliveService::class.java))
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "wifiPowerSave" -> {
                        wantPowerSave = call.argument<Boolean>("on") == true
                        applyPowerSave()
                        result.success(true)
                    }
                    "torStart" -> result.success(
                        TorBridge.start(
                            applicationContext,
                            call.argument<Int>("localPort") ?: 45461,
                            call.argument<Int>("onionPort") ?: 45460,
                        )
                    )
                    "torStop" -> { TorBridge.stop(); result.success(true) }
                    "torWipe" -> { TorBridge.wipe(applicationContext); result.success(true) }
                    "torStatus" -> Thread {
                        val st = try { TorBridge.status() } catch (e: Exception) { mapOf("error" to "$e") }
                        runOnUiThread { result.success(st) }
                    }.start()
                    "shareText" -> result.success(shareText(call.argument<String>("text") ?: ""))
                    "stopGuestHotspot" -> {
                        stopGuestHotspot()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** Partage un petit texte (code de pont…) par SMS, messagerie, e-mail. */
    private fun shareText(text: String): Boolean = try {
        val send = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, text)
        }
        startActivity(Intent.createChooser(send, "Envoyer le code de pont"))
        true
    } catch (e: Exception) {
        false
    }

    /** Numéro de cette version de FIWICHAT (augmente à chaque nouvelle version). */
    private fun appVersion(): Long =
        packageManager.getPackageInfo(packageName, 0).longVersionCode

    @Suppress("DEPRECATION")
    private fun signatures(info: android.content.pm.PackageInfo?): Set<String> {
        val si = info?.signingInfo ?: return emptySet()
        val sigs = if (si.hasMultipleSigners()) si.apkContentsSigners else si.signingCertificateHistory
        return sigs?.map { it.toCharsString() }?.toSet() ?: emptySet()
    }

    /**
     * Installe une nouvelle version téléchargée. Avant, on vérifie qu'elle est bien
     * signée avec la même clé que FIWICHAT et qu'elle est plus récente : un faux
     * fichier envoyé par un inconnu est refusé.
     * Réponses : "ok", "invalid", "bad-signature", "not-newer", "error".
     */
    private fun installApk(path: String): String {
        return try {
            val f = File(path)
            val flags = PackageManager.GET_SIGNING_CERTIFICATES
            val theirs = packageManager.getPackageArchiveInfo(f.absolutePath, flags) ?: return "invalid"
            if (theirs.packageName != packageName) return "invalid"
            val mine = packageManager.getPackageInfo(packageName, flags)
            val mySigs = signatures(mine)
            val theirSigs = signatures(theirs)
            // Si Android ne sait pas lire la signature ici, son installateur la vérifiera de toute façon.
            if (mySigs.isNotEmpty() && theirSigs.isNotEmpty() && mySigs.intersect(theirSigs).isEmpty()) return "bad-signature"
            if (theirs.longVersionCode <= mine.longVersionCode) return "not-newer"
            val uri = FileProvider.getUriForFile(this, "$packageName.files", f)
            val i = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(i)
            "ok"
        } catch (e: Exception) {
            "error"
        }
    }

    /** Ouvre une photo/vidéo reçue avec le lecteur du téléphone, ou la partage. */
    private fun openFile(path: String, mime: String, share: Boolean): Boolean = try {
        val uri = FileProvider.getUriForFile(this, "$packageName.files", File(path))
        val i = if (share) {
            Intent.createChooser(
                Intent(Intent.ACTION_SEND).apply {
                    type = mime
                    putExtra(Intent.EXTRA_STREAM, uri)
                    clipData = ClipData.newRawUri("", uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                },
                "Partager",
            )
        } else {
            Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
        }
        startActivity(i)
        true
    } catch (e: Exception) {
        false
    }

    private fun openUrl(url: String): Boolean = try {
        startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (e: Exception) {
        false
    }

    /**
     * Dernière position connue (GPS, sans internet), pour la boussole des
     * quartiers : [latitude, longitude], ou null. Demande aussi une position
     * fraîche (Android 11+) qui servira au prochain appel.
     */
    @SuppressLint("MissingPermission")
    private fun lastLocation(): List<Double>? {
        val loc = getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return null
        var best: android.location.Location? = null
        for (p in listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER, LocationManager.PASSIVE_PROVIDER)) {
            try {
                val l = loc.getLastKnownLocation(p)
                if (l != null && (best == null || l.time > best.time)) best = l
            } catch (e: Exception) {
            }
        }
        if (Build.VERSION.SDK_INT >= 30) {
            try {
                loc.getCurrentLocation(LocationManager.GPS_PROVIDER, null, mainExecutor) { }
            } catch (e: Exception) {
            }
        }
        val b = best ?: return null
        return listOf(b.latitude, b.longitude)
    }

    /** Quelles radios ce téléphone possède, et lesquelles sont allumées. */
    private fun radioStatus(): Map<String, Boolean> {
        val pm = packageManager
        val bt = (getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        val loc = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        fun safe(f: () -> Boolean): Boolean = try { f() } catch (e: Exception) { false }
        return mapOf(
            "hasBluetooth" to pm.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH),
            "hasBle" to pm.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE),
            "hasWifiDirect" to pm.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT),
            "hasWifiAware" to pm.hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE),
            "hasNfc" to pm.hasSystemFeature(PackageManager.FEATURE_NFC),
            "bluetoothOn" to safe { bt?.isEnabled == true },
            "wifiOn" to safe { wifi?.isWifiEnabled == true },
            "locationOn" to safe { loc?.isLocationEnabled == true },
        )
    }

    /** Ouvre l'écran Android qui permet d'allumer une radio. */
    private fun openRadioSettings(which: String?): Boolean {
        val intents = when (which) {
            "bluetooth" -> listOf(
                Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE),
                Intent(Settings.ACTION_BLUETOOTH_SETTINGS),
            )
            "wifi" -> listOf(
                if (Build.VERSION.SDK_INT >= 29) Intent(Settings.Panel.ACTION_WIFI) else Intent(Settings.ACTION_WIFI_SETTINGS),
                Intent(Settings.ACTION_WIFI_SETTINGS),
            )
            "location" -> listOf(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
            else -> listOf(Intent(Settings.ACTION_WIRELESS_SETTINGS))
        }
        for (i in intents) {
            try {
                startActivity(i)
                return true
            } catch (e: Exception) {
                // Pas autorisé ou pas disponible : on essaie l'écran suivant.
            }
        }
        return false
    }

    private fun acquireMulticastLock() {
        // Sans ce verrou, certains Android ignorent les signaux des autres téléphones.
        if (multicastLock != null) return
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        multicastLock = wifi.createMulticastLock("fiwichat").apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    private fun ensureP2p(): Pair<WifiP2pManager, WifiP2pManager.Channel>? {
        val manager = p2pManager
            ?: (applicationContext.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager)
            ?: return null
        p2pManager = manager
        val channel = p2pChannel ?: manager.initialize(this, mainLooper, null)
        p2pChannel = channel
        return Pair(manager, channel)
    }

    /** Ouvre le réseau Wi-Fi invité (un groupe Wi-Fi Direct visible comme un Wi-Fi normal). */
    @SuppressLint("MissingPermission")
    private fun startGuestHotspot(result: MethodChannel.Result) {
        val p2p = ensureP2p()
        if (p2p == null) {
            result.error("NO_P2P", "Ce téléphone ne permet pas de créer le réseau invité.", null)
            return
        }
        val (manager, channel) = p2p
        // Nouveau mot de passe à chaque ouverture : seuls ceux qui le voient (ou scannent
        // le QR code) peuvent entrer, et un ancien invité ne peut pas revenir plus tard.
        val alphabet = "abcdefghjkmnpqrstuvwxyz23456789"
        val rng = SecureRandom()
        val password = (1..10).map { alphabet[rng.nextInt(alphabet.length)] }.joinToString("")
        val ssid = GUEST_SSID_PREFIX + (1..4).map { alphabet[rng.nextInt(alphabet.length)] }.joinToString("").uppercase()
        val config = WifiP2pConfig.Builder()
            .setNetworkName(ssid)
            .setPassphrase(password)
            .setGroupOperatingBand(WifiP2pConfig.GROUP_OWNER_BAND_2GHZ)
            .enablePersistentMode(false)
            .build()
        var answered = false
        val create = {
            manager.createGroup(channel, config, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    if (answered) return
                    answered = true
                    // Le Wi-Fi FIWICHAT invité passe par une autre carte : on ne force plus le routeur.
                    guestOpen = true
                    updateBinding()
                    applyPowerSave()
                    result.success(
                        mapOf("ssid" to ssid, "password" to password, "ip" to GROUP_OWNER_IP)
                    )
                }

                override fun onFailure(reason: Int) {
                    if (answered) return
                    answered = true
                    val msg = when (reason) {
                        WifiP2pManager.P2P_UNSUPPORTED -> "Wi-Fi Direct n'est pas pris en charge."
                        WifiP2pManager.BUSY -> "Le Wi-Fi est occupé. Réessaie dans quelques secondes."
                        else -> "Impossible d'ouvrir le réseau (code $reason). Vérifie que le Wi-Fi et la localisation sont activés."
                    }
                    result.error("P2P_FAILED", msg, null)
                }
            })
        }
        // On ferme un éventuel ancien groupe avant d'en créer un nouveau.
        manager.removeGroup(channel, object : WifiP2pManager.ActionListener {
            override fun onSuccess() { create() }
            override fun onFailure(reason: Int) { create() }
        })
    }

    /** Envoie l'appli elle-même (son APK) via Quick Share, Bluetooth, etc. */
    // Applis de partage connues : on les ouvre directement, sans passer par la liste.
    private val quickSharePackages = listOf(
        "com.google.android.gms",            // Quick Share (Google)
        "com.samsung.android.app.sharelive", // Quick Share (Samsung)
    )
    private val bluetoothPackages = listOf("com.android.bluetooth", "com.google.android.bluetooth")

    /** Envoie l'APK ET le mode d'emploi d'installation (2 fichiers d'un coup) :
     *  si l'installation bloque, la personne qui reçoit a de quoi s'en sortir. */
    private fun shareApk(via: String?, guide: String?, guideName: String?, result: MethodChannel.Result) {
        Thread {
            try {
                val dir = File(cacheDir, "share").apply { mkdirs() }
                val apk = File(dir, "fiwichat.apk")
                File(applicationInfo.sourceDir).copyTo(apk, overwrite = true)
                val apkUri = FileProvider.getUriForFile(this, "$packageName.files", apk)
                // Nom du guide : seulement des lettres, chiffres, - et _, en .html.
                val safeName = guideName?.takeIf { Regex("^[A-Za-z0-9_-]{1,80}\\.html$").matches(it) }
                val guideUri = if (guide != null && safeName != null) {
                    val f = File(dir, safeName)
                    f.writeText(guide, Charsets.UTF_8)
                    FileProvider.getUriForFile(this, "$packageName.files", f)
                } else null

                val single = Intent(Intent.ACTION_SEND).apply {
                    type = "application/vnd.android.package-archive"
                    putExtra(Intent.EXTRA_STREAM, apkUri)
                    clipData = ClipData.newRawUri("fiwichat.apk", apkUri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                val both = guideUri?.let { g ->
                    Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                        // Deux sortes de fichiers : on annonce « n'importe quel fichier ».
                        type = "*/*"
                        putParcelableArrayListExtra(Intent.EXTRA_STREAM, arrayListOf(apkUri, g))
                        clipData = ClipData.newRawUri("fiwichat.apk", apkUri).apply {
                            addItem(ClipData.Item(g))
                        }
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                }
                val wanted = when (via) {
                    "quickshare" -> quickSharePackages
                    "bluetooth" -> bluetoothPackages
                    else -> emptyList()
                }
                // D'abord les 2 fichiers ; si l'appli visée ne prend qu'un fichier, l'APK seul.
                var send = both ?: single
                var target = findTarget(send, wanted)
                if (target == null && both != null && wanted.isNotEmpty()) {
                    findTarget(single, wanted)?.let { send = single; target = it }
                }
                runOnUiThread {
                    try {
                        val t = target
                        if (t != null) {
                            startActivity(Intent(send).setComponent(t))
                            result.success(if (send === both) "direct+guide" else "direct")
                        } else {
                            startActivity(Intent.createChooser(send, "Envoyer FIWICHAT avec…"))
                            result.success(if (send === both) "liste+guide" else "liste")
                        }
                    } catch (e: Exception) {
                        // L'appli visée a refusé : on montre la liste complète.
                        try {
                            startActivity(Intent.createChooser(send, "Envoyer FIWICHAT avec…"))
                        } catch (e2: Exception) {
                            startActivity(Intent.createChooser(single, "Envoyer FIWICHAT avec…"))
                        }
                        result.success("liste")
                    }
                }
            } catch (e: Exception) {
                runOnUiThread { result.error("SHARE", e.message, null) }
            }
        }.start()
    }

    private fun findTarget(send: Intent, packages: List<String>): ComponentName? {
        if (packages.isEmpty()) return null
        @Suppress("DEPRECATION")
        val all = packageManager.queryIntentActivities(send, 0)
        for (pkg in packages) {
            val matches = all.filter { it.activityInfo.packageName == pkg && it.activityInfo.exported }
            if (matches.isEmpty()) continue
            // Dans Google Play Services, plusieurs écrans reçoivent les fichiers : on prend celui de Quick Share.
            val best = matches.firstOrNull {
                val n = it.activityInfo.name.lowercase()
                n.contains("nearby") || n.contains("sharing") || n.contains("share")
            } ?: if (pkg == "com.google.android.gms") null else matches.first()
            if (best != null) return ComponentName(best.activityInfo.packageName, best.activityInfo.name)
        }
        return null
    }

    private var wantPowerSave = false

    /** Wi-Fi en veille entre deux paquets : seulement en arrière-plan, et jamais
     *  quand des invités sont reliés au réseau FIWICHAT de ce téléphone. */
    private fun applyPowerSave() {
        val save = wantPowerSave && !guestOpen
        if (save == KeepAliveService.powerSave) return
        try {
            startService(
                Intent(this, KeepAliveService::class.java)
                    .putExtra(KeepAliveService.EXTRA_POWER_SAVE, save)
            )
        } catch (e: Exception) {
            // Service pas lancé (autorisations) : rien à régler.
        }
    }

    private fun stopGuestHotspot() {
        guestOpen = false
        updateBinding()
        applyPowerSave()
        val p2p = ensureP2p() ?: return
        p2p.first.removeGroup(p2p.second, null)
    }

    private val locator by lazy { Locator(applicationContext) }

    override fun onDestroy() {
        locator.release()
        // L'appli est fermée : on arrête tout (réseau invité, service d'arrière-plan).
        stopService(Intent(this, KeepAliveService::class.java))
        stopGuestHotspot()
        multicastLock?.release()
        try {
            wifiCallback?.let { connectivity()?.unregisterNetworkCallback(it) }
            if (boundToWifi) connectivity()?.bindProcessToNetwork(null)
        } catch (e: Exception) {
        }
        super.onDestroy()
    }
}
