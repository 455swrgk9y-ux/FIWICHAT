package com.fiwichat.fiwichat

import android.annotation.SuppressLint
import android.content.Context
import android.hardware.GeomagneticField
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import android.os.Looper
import android.os.SystemClock

/**
 * Position GPS et boussole, sans internet.
 *
 * Le GPS du téléphone capte les satellites directement : il marche sans
 * internet et sans réseau mobile (juste plus lentement la première fois, et
 * mal à l'intérieur). Dart demande "start", lit la meilleure position trouvée
 * jusque-là toutes les demi-secondes, puis "stop" (le GPS consomme beaucoup).
 */
class Locator(private val context: Context) : LocationListener, SensorEventListener {
    private val lm = context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
    private val sm = context.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
    private var best: Location? = null
    private var running = false
    private var azimuth: Double? = null
    private var headingOn = false

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        val m = lm ?: return false
        if (!running) {
            best = null
            // Point de départ : la dernière position connue (souvent immédiate).
            for (p in listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER, LocationManager.PASSIVE_PROVIDER)) {
                try {
                    m.getLastKnownLocation(p)?.let { offer(it) }
                } catch (e: Exception) {
                }
            }
            var any = false
            for (p in listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER)) {
                try {
                    if (m.isProviderEnabled(p)) {
                        m.requestLocationUpdates(p, 500L, 0f, this, Looper.getMainLooper())
                        any = true
                    }
                } catch (e: Exception) {
                }
            }
            running = any
        }
        return running
    }

    fun stop() {
        if (running) {
            try {
                lm?.removeUpdates(this)
            } catch (e: Exception) {
            }
        }
        running = false
    }

    /** [latitude, longitude, précision en mètres, âge en ms] ou null. */
    fun current(): List<Double>? {
        val b = best ?: return null
        val age = (SystemClock.elapsedRealtimeNanos() - b.elapsedRealtimeNanos) / 1_000_000.0
        val acc = if (b.hasAccuracy()) b.accuracy.toDouble() else 9999.0
        return listOf(b.latitude, b.longitude, acc, maxOf(0.0, age))
    }

    private fun offer(l: Location) {
        val b = best
        if (b == null) {
            best = l
            return
        }
        val newer = l.elapsedRealtimeNanos > b.elapsedRealtimeNanos + 60_000_000_000L
        val acc = if (l.hasAccuracy()) l.accuracy else Float.MAX_VALUE
        val bAcc = if (b.hasAccuracy()) b.accuracy else Float.MAX_VALUE
        // Plus récente d'au moins une minute, ou plus précise (ou aussi précise et plus récente).
        if (newer || acc < bAcc || (acc <= bAcc * 1.5f && l.elapsedRealtimeNanos > b.elapsedRealtimeNanos)) best = l
    }

    override fun onLocationChanged(location: Location) = offer(location)

    @Deprecated("Ancien Android")
    override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {
    }

    override fun onProviderEnabled(provider: String) {}
    override fun onProviderDisabled(provider: String) {}

    // ---- Boussole (capteur d'orientation du téléphone) ----

    fun startHeading(): Boolean {
        val s = sm ?: return false
        val sensor = s.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR) ?: return false
        if (!headingOn) headingOn = s.registerListener(this, sensor, SensorManager.SENSOR_DELAY_UI)
        return headingOn
    }

    fun stopHeading() {
        if (headingOn) sm?.unregisterListener(this)
        headingOn = false
        azimuth = null
    }

    /** Direction du haut du téléphone, en degrés depuis le nord (0 à 360), ou null. */
    fun heading(): Double? = azimuth

    private val rot = FloatArray(9)
    private val ori = FloatArray(3)

    override fun onSensorChanged(event: SensorEvent) {
        if (event.sensor.type != Sensor.TYPE_ROTATION_VECTOR) return
        SensorManager.getRotationMatrixFromVector(rot, event.values)
        SensorManager.getOrientation(rot, ori)
        var deg = Math.toDegrees(ori[0].toDouble())
        // Nord magnétique -> vrai nord (calcul local, sans internet).
        best?.let {
            deg += GeomagneticField(it.latitude.toFloat(), it.longitude.toFloat(), it.altitude.toFloat(), System.currentTimeMillis()).declination
        }
        azimuth = (deg + 360.0) % 360.0
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}

    fun release() {
        stop()
        stopHeading()
    }
}
