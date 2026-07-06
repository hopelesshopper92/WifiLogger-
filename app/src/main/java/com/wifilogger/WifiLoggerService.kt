package com.wifilogger

import android.app.*
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.*
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.*
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.localbroadcastmanager.content.LocalBroadcastManager
import java.io.File
import java.io.FileWriter
import java.text.SimpleDateFormat
import java.util.*

class WifiLoggerService : Service() {

    companion object {
        const val TAG = "WifiLoggerService"
        const val CHANNEL_ID = "wifi_logger_channel"
        const val NOTIF_ID = 1
        const val ACTION_START = "com.wifilogger.START"
        const val ACTION_STOP = "com.wifilogger.STOP"
        const val ACTION_MARK = "com.wifilogger.MARK"
        const val ACTION_LOG_LINE = "com.wifilogger.LOG_LINE"
        const val EXTRA_LOG_LINE = "log_line"

        // UI state broadcasts — MainActivity listens for these to stay in sync
        // regardless of whether actions came from buttons or ADB.
        const val ACTION_STATE_STARTED = "com.wifilogger.STATE_STARTED"
        const val ACTION_STATE_STOPPED = "com.wifilogger.STATE_STOPPED"
        const val ACTION_STATE_MARKED  = "com.wifilogger.STATE_MARKED"
        const val EXTRA_MARK_LABEL     = "mark_label"   // carries the label string to the UI

        // Checked by MainActivity on resume to initialise button state
        // when the service was started via ADB before the app was opened.
        @Volatile var isRunning = false

        // One CSV file = one run. There is no counter within a run — marks are
        // distinguished by event type (RUN_START / RUN_END) and their label string.

        // Android's placeholder values when SSID/BSSID are redacted due to
        // missing permission (ACCESS_FINE_LOCATION or NEARBY_WIFI_DEVICES on API 33+)
        private const val REDACTED_SSID  = "<unknown ssid>"
        private const val REDACTED_BSSID = "02:00:00:00:00:00"
    }

    private lateinit var connectivityManager: ConnectivityManager
    private lateinit var wifiManager: WifiManager
    private var logFile: File? = null
    private val dateFormat = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS", Locale.US)

    private lateinit var ioThread: HandlerThread
    private lateinit var ioHandler: Handler

    private var callbackRegistered = false
    private var receiverRegistered = false

    // ── NetworkCallback ───────────────────────────────────────────────────────
    //
    // Callbacks are dispatched on ioHandler (passed to registerNetworkCallback),
    // so all work here runs on the WifiLoggerIO background thread — not the
    // main thread.
    //
    // SSID/BSSID source: caps.transportInfo as? WifiInfo
    //   Requires ACCESS_FINE_LOCATION (all API levels) OR
    //            NEARBY_WIFI_DEVICES  (API 33+, preferred — no location needed).
    //   Without either: SSID = "<unknown ssid>", BSSID = "02:00:00:00:00:00".
    //   RSSI and link speed are NOT gated by permission and always come through.
    //
    // Fallback: if SSID is still redacted after transportInfo, attempt
    //   wifiManager.connectionInfo() with location permission check. This issues
    //   a second Binder call but is better than logging nothing.

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {

        override fun onAvailable(network: Network) {
            val caps = connectivityManager.getNetworkCapabilities(network)
            if (caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true) {
                val wifiInfo = caps.transportInfo as? WifiInfo
                var ssid      = wifiInfo?.ssid
                var bssid     = wifiInfo?.bssid
                val rssi      = wifiInfo?.rssi
                val linkSpeed = wifiInfo?.txLinkSpeedMbps
                if (ssid == null || ssid == REDACTED_SSID) {
                    val fallback = getFallbackWifiInfo()
                    if (fallback != null) { ssid = fallback.ssid; bssid = fallback.bssid }
                }
                writeEvent("CB_WIFI_AVAILABLE", network, ssid, bssid, rssi, linkSpeed, null)
            }
        }

        override fun onLost(network: Network) {
            writeEvent("CB_WIFI_LOST", network, ssid = null, bssid = null,
                rssi = null, linkSpeed = null, extras = null)
        }

        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
            if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) return

            // Primary source: WifiInfo embedded in NetworkCapabilities by WifiNetworkAgent.
            // RSSI and link speed are always present. SSID/BSSID require permission.
            val wifiInfo = caps.transportInfo as? WifiInfo
            var ssid      = wifiInfo?.ssid
            var bssid     = wifiInfo?.bssid
            val rssi      = wifiInfo?.rssi
            val linkSpeed = wifiInfo?.txLinkSpeedMbps

            // If Android redacted SSID/BSSID (missing NEARBY_WIFI_DEVICES / location
            // permission), fall back to wifiManager.connectionInfo — this is a second
            // Binder call but only fires when the primary result is redacted.
            if (ssid == null || ssid == REDACTED_SSID) {
                val fallback = getFallbackWifiInfo()
                if (fallback != null) {
                    ssid  = fallback.ssid
                    bssid = fallback.bssid
                }
            }

            writeEvent("CB_CAPS_CHANGED", network, ssid, bssid, rssi, linkSpeed, null)
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            val caps = connectivityManager.getNetworkCapabilities(network)
            if (caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) != true) return
            val wifiInfo  = caps.transportInfo as? WifiInfo
            var ssid      = wifiInfo?.ssid
            var bssid     = wifiInfo?.bssid
            val rssi      = wifiInfo?.rssi
            val linkSpeed = wifiInfo?.txLinkSpeedMbps
            if (ssid == null || ssid == REDACTED_SSID) {
                val fallback = getFallbackWifiInfo()
                if (fallback != null) { ssid = fallback.ssid; bssid = fallback.bssid }
            }
            writeEvent("CB_LINK_CHANGED", network, ssid, bssid, rssi, linkSpeed, null)
        }

        override fun onUnavailable() {
            writeEvent("CB_WIFI_UNAVAILABLE", null, null, null, null, null, null)
        }
    }

    // ── BroadcastReceiver ─────────────────────────────────────────────────────
    //
    // Registered dynamically — implicit Wi-Fi broadcasts cannot be declared in
    // the manifest on API 26+ (background execution limits).
    //
    // These fire on the main thread. For BR_ events that have no WifiInfo in
    // their extras, we call getFallbackWifiInfo() — a single Binder call to
    // WifiServiceImpl — guarded by permission check. The result is posted to
    // ioHandler for the file write.

    private val wifiBroadcastReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            // Snapshot timing immediately on the calling thread
            val wallTime = dateFormat.format(Date())
            val uptimeMs = SystemClock.elapsedRealtime()

            when (intent.action) {

                WifiManager.WIFI_STATE_CHANGED_ACTION -> {
                    val state = intent.getIntExtra(
                        WifiManager.EXTRA_WIFI_STATE, WifiManager.WIFI_STATE_UNKNOWN)
                    val label = when (state) {
                        WifiManager.WIFI_STATE_ENABLING  -> "ENABLING"
                        WifiManager.WIFI_STATE_ENABLED   -> "ENABLED"
                        WifiManager.WIFI_STATE_DISABLING -> "DISABLING"
                        WifiManager.WIFI_STATE_DISABLED  -> "DISABLED"
                        else                             -> "UNKNOWN"
                    }
                    // Radio on/off — no connection info available
                    writeEventRaw(wallTime, uptimeMs, "BR_WIFI_RADIO_$label",
                        null, null, null, null, null, null)
                }

                WifiManager.NETWORK_STATE_CHANGED_ACTION -> {
                    @Suppress("DEPRECATION")
                    val networkInfo: android.net.NetworkInfo? =
                        intent.getParcelableExtra(WifiManager.EXTRA_NETWORK_INFO)
                    // EXTRA_BSSID is only present when state == CONNECTED
                    val bssidFromIntent = intent.getStringExtra(WifiManager.EXTRA_BSSID)
                    val detailedState   = networkInfo?.detailedState?.name ?: "UNKNOWN"

                    // Attempt to get SSID/BSSID/RSSI from connectionInfo for connected states
                    val fallback = getFallbackWifiInfo()
                    writeEventRaw(wallTime, uptimeMs,
                        "BR_NETWORK_STATE_$detailedState",
                        fallback?.ssid,
                        bssidFromIntent ?: fallback?.bssid,
                        fallback?.rssi,
                        fallback?.linkSpeed,
                        null, null)
                }

                WifiManager.SUPPLICANT_STATE_CHANGED_ACTION -> {
                    @Suppress("DEPRECATION")
                    val supState: android.net.wifi.SupplicantState? =
                        intent.getParcelableExtra(WifiManager.EXTRA_NEW_STATE)
                    val authError = intent.getIntExtra(
                        WifiManager.EXTRA_SUPPLICANT_ERROR, -1) ==
                        WifiManager.ERROR_AUTHENTICATING
                    // During WPA handshake stages, connectionInfo SSID may not yet be
                    // set — try anyway; result may be null during early stages
                    val fallback = getFallbackWifiInfo()
                    writeEventRaw(wallTime, uptimeMs,
                        "BR_SUPPLICANT_${supState?.name ?: "UNKNOWN"}",
                        fallback?.ssid, fallback?.bssid, fallback?.rssi, fallback?.linkSpeed,
                        null, if (authError) "auth_error=true" else null)
                }

                WifiManager.RSSI_CHANGED_ACTION -> {
                    // RSSI comes directly from the intent extra — no fallback needed
                    val rssi = intent.getIntExtra(WifiManager.EXTRA_NEW_RSSI, -999)
                    val fallback = getFallbackWifiInfo()
                    writeEventRaw(wallTime, uptimeMs, "BR_RSSI_CHANGED",
                        fallback?.ssid, fallback?.bssid, rssi, fallback?.linkSpeed,
                        null, "new_rssi=$rssi")
                }

                WifiManager.SCAN_RESULTS_AVAILABLE_ACTION -> {
                    val success = intent.getBooleanExtra(
                        WifiManager.EXTRA_RESULTS_UPDATED, false)
                    writeEventRaw(wallTime, uptimeMs, "BR_SCAN_RESULTS",
                        null, null, null, null, null, "success=$success")
                }

                @Suppress("DEPRECATION")
                ConnectivityManager.CONNECTIVITY_ACTION -> {
                    @Suppress("DEPRECATION")
                    val info = intent.getParcelableExtra<android.net.NetworkInfo>(
                        ConnectivityManager.EXTRA_NETWORK_INFO)
                    if (info?.type == ConnectivityManager.TYPE_WIFI) {
                        writeEventRaw(wallTime, uptimeMs,
                            "BR_CONNECTIVITY_${info.detailedState?.name ?: "UNKNOWN"}",
                            null, null, null, null, null, null)
                    }
                }
            }
        }
    }

    // ── Lifecycle ─────────────────────────────────────────────────────────────

    override fun onCreate() {
        super.onCreate()
        connectivityManager =
            getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        wifiManager =
            applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager

        ioThread = HandlerThread("WifiLoggerIO").also { it.start() }
        ioHandler = Handler(ioThread.looper)

        createNotificationChannel()

        try {
            val dir = getExternalFilesDir(null) ?: filesDir
            val ts  = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
            logFile = File(dir, "wifi_log_$ts.csv")
            writeHeader()
        } catch (e: Exception) {
            Log.e(TAG, "Failed to create log file: ${e.message}")
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            writeEventRaw(dateFormat.format(Date()), SystemClock.elapsedRealtime(),
                "LOGGER_STOPPED", null, null, null, null, null, null)
            isRunning = false
            LocalBroadcastManager.getInstance(this)
                .sendBroadcast(Intent(ACTION_STATE_STOPPED))
            stopForegroundCompat()
            stopSelf()
            return START_NOT_STICKY
        }

        if (intent?.action == ACTION_MARK) {
            val wallTime = dateFormat.format(Date())
            val uptimeMs = SystemClock.elapsedRealtime()

            // The control script always passes --es label <RUN_ID>_START or <RUN_ID>_END.
            // Fall back to generic labels for manual / ad-hoc invocations only.
            // One CSV file = one run; there is no run counter within a single session.
            val label     = intent.getStringExtra("label") ?: "RUN_START"
            val isEnd     = label.endsWith("_END", ignoreCase = true)
            val eventType = if (isEnd) "RUN_END" else "RUN_START"

            // Optional distance_m extra — supplied by the control script at run-end
            // e.g. --es distance_m 14.5 ; absent on the run-start mark.
            val distanceM = intent.getStringExtra("distance_m")
            val extras = buildString {
                append("label=$label")
                if (!distanceM.isNullOrBlank()) append(",distance_m=$distanceM")
            }
            Log.i(TAG, "MARK | label=$label | t=${System.currentTimeMillis()}")
            writeEventRaw(wallTime, uptimeMs, eventType,
                null, null, null, null, null, extras)
            LocalBroadcastManager.getInstance(this)
                .sendBroadcast(Intent(ACTION_STATE_MARKED)
                    .putExtra(EXTRA_MARK_LABEL, label))
            return START_STICKY
        }

        // A null intent means Android restarted a sticky service after killing it.
        // Do not silently re-enter logging — only an explicit ACTION_START should do that.
        if (intent == null || intent.action != ACTION_START) {
            Log.w(TAG, "onStartCommand: ignoring non-START intent (action=${intent?.action})")
            return START_NOT_STICKY
        }

        // Must be first on Android 14+ — startForeground before any other work
        startForegroundCompat()

        if (!callbackRegistered) {
            try {
                val request = NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .build()
                // Pass ioHandler: callbacks fire on WifiLoggerIO thread, not main thread
                connectivityManager.registerNetworkCallback(
                    request, networkCallback, ioHandler)
                callbackRegistered = true
            } catch (e: Exception) {
                Log.e(TAG, "Failed to register NetworkCallback: ${e.message}")
            }
        }

        if (!receiverRegistered) {
            val filter = IntentFilter().apply {
                addAction(WifiManager.WIFI_STATE_CHANGED_ACTION)
                addAction(WifiManager.NETWORK_STATE_CHANGED_ACTION)
                addAction(WifiManager.SUPPLICANT_STATE_CHANGED_ACTION)
                addAction(WifiManager.RSSI_CHANGED_ACTION)
                addAction(WifiManager.SCAN_RESULTS_AVAILABLE_ACTION)
                @Suppress("DEPRECATION")
                addAction(ConnectivityManager.CONNECTIVITY_ACTION)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    registerReceiver(wifiBroadcastReceiver, filter, RECEIVER_NOT_EXPORTED)
                } else {
                    registerReceiver(wifiBroadcastReceiver, filter)
                }
                receiverRegistered = true
            } catch (e: Exception) {
                Log.e(TAG, "Failed to register BroadcastReceiver: ${e.message}")
            }
        }

        writeEventRaw(dateFormat.format(Date()), SystemClock.elapsedRealtime(),
            "LOGGER_STARTED", null, null, null, null, null, null)
        Log.i(TAG, "Service started. Log: ${logFile?.absolutePath}")
        isRunning = true
        LocalBroadcastManager.getInstance(this)
            .sendBroadcast(Intent(ACTION_STATE_STARTED))
        return START_STICKY
    }

    override fun onDestroy() {
        if (callbackRegistered) {
            try {
                connectivityManager.unregisterNetworkCallback(networkCallback)
                callbackRegistered = false
            } catch (e: Exception) {
                Log.w(TAG, "Error unregistering NetworkCallback: ${e.message}")
            }
        }
        if (receiverRegistered) {
            try {
                unregisterReceiver(wifiBroadcastReceiver)
                receiverRegistered = false
            } catch (e: Exception) {
                Log.w(TAG, "Error unregistering BroadcastReceiver: ${e.message}")
            }
        }
        isRunning = false
        ioHandler.post { ioThread.quitSafely() }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // ── Wi-Fi info fallback ───────────────────────────────────────────────────
    //
    // Returns a WifiInfo from wifiManager.connectionInfo (deprecated API 31) as
    // a fallback when:
    //   (a) transportInfo returned a redacted result, or
    //   (b) the event source (BroadcastReceiver) has no WifiInfo in its extras.
    //
    // This is a Binder call into WifiServiceImpl — only call when necessary.
    // Requires ACCESS_FINE_LOCATION or NEARBY_WIFI_DEVICES (API 33+).
    // Returns null if permission is absent or call fails.

    data class FallbackWifiInfo(val ssid: String?, val bssid: String?,
                                val rssi: Int?, val linkSpeed: Int?)

    private fun getFallbackWifiInfo(): FallbackWifiInfo? {
        val hasLocation = ContextCompat.checkSelfPermission(
            this, android.Manifest.permission.ACCESS_FINE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED

        val hasNearby = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(
                this, android.Manifest.permission.NEARBY_WIFI_DEVICES
            ) == PackageManager.PERMISSION_GRANTED
        } else false

        if (!hasLocation && !hasNearby) return null

        return try {
            @Suppress("DEPRECATION")
            val info = wifiManager.connectionInfo ?: return null
            // Check if this result is also redacted — if so, don't use it
            if (info.ssid == null || info.ssid == REDACTED_SSID) return null
            FallbackWifiInfo(
                ssid      = info.ssid,
                bssid     = info.bssid,
                rssi      = info.rssi.takeIf { it != 0 },
                linkSpeed = info.linkSpeed.takeIf { it > 0 }
            )
        } catch (e: Exception) {
            Log.w(TAG, "getFallbackWifiInfo failed: ${e.message}")
            null
        }
    }

    // ── Logging ───────────────────────────────────────────────────────────────

    // Called from NetworkCallback (already on ioHandler thread)
    private fun writeEvent(
        event: String, network: Network?,
        ssid: String?, bssid: String?, rssi: Int?, linkSpeed: Int?, extras: String?
    ) {
        val wallTime  = dateFormat.format(Date())
        val uptimeMs  = SystemClock.elapsedRealtime()
        writeEventRaw(wallTime, uptimeMs, event,
            ssid, bssid, rssi, linkSpeed, network?.toString(), extras)
    }

    // Called from BroadcastReceiver (main thread) with pre-captured timestamps.
    // Posts to ioHandler for the actual file write.
    private fun writeEventRaw(
        wallTime: String, uptimeMs: Long,
        event: String,
        ssid: String?, bssid: String?,
        rssi: Int?, linkSpeed: Int?,
        networkId: String?, extras: String?
    ) {
        val line = buildString {
            append(wallTime);             append(',')
            append(uptimeMs);             append(',')
            append(event);                append(',')
            append(networkId ?: "null");  append(',')
            append(ssid      ?: "unknown"); append(',')
            append(bssid     ?: "unknown"); append(',')
            append(rssi      ?: -999);    append(',')
            append(linkSpeed ?: -1);      append(',')
            val extrasVal = extras ?: ""
            if (extrasVal.contains(',') || extrasVal.contains('"')) {
                append('"')
                append(extrasVal.replace("\"", "\"\""))
                append('"')
            } else {
                append(extrasVal)
            }
            append('\n')
        }
        Log.i(TAG, line.trim())

        val writeRunnable = Runnable {
            try {
                logFile?.let { file ->
                    FileWriter(file, true).use { it.write(line) }
                }
            } catch (e: Exception) {
                Log.e(TAG, "Write failed: ${e.message}")
            }
            LocalBroadcastManager.getInstance(this)
                .sendBroadcast(Intent(ACTION_LOG_LINE).putExtra(EXTRA_LOG_LINE, line.trim()))
        }

        // If already on ioHandler (NetworkCallback path), run directly.
        // If on main thread (BroadcastReceiver path), post.
        if (Looper.myLooper() == ioHandler.looper) {
            writeRunnable.run()
        } else {
            ioHandler.post(writeRunnable)
        }
    }

    private fun writeHeader() {
        ioHandler.post {
            try {
                logFile?.let { file ->
                    if (file.length() == 0L) {
                        FileWriter(file, true).use {
                            it.write("wall_time,uptime_ms,event,network_id," +
                                "ssid,bssid,rssi_dbm,link_speed_mbps,extras\n")
                        }
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "Header write failed: ${e.message}")
            }
        }
    }

    // ── Foreground service ────────────────────────────────────────────────────

    private fun startForegroundCompat() {
        val n = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIF_ID, n,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC or
                ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION
            )
        } else {
            startForeground(NOTIF_ID, n)
        }
    }

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(CHANNEL_ID, "WiFi Logger",
                NotificationManager.IMPORTANCE_LOW).apply {
                description = "WiFi event logging active"
                setShowBadge(false)
            }
            getSystemService(NotificationManager::class.java).createNotificationChannel(ch)
        }
    }

    private fun buildNotification(): Notification {
        val stopIntent = PendingIntent.getService(
            this, 0,
            Intent(this, WifiLoggerService::class.java).apply { action = ACTION_STOP },
            PendingIntent.FLAG_IMMUTABLE
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("WiFi Logger Running")
            .setContentText(logFile?.name ?: "wifi_log.csv")
            .setSmallIcon(android.R.drawable.ic_menu_compass)
            .addAction(android.R.drawable.ic_delete, "Stop", stopIntent)
            .setOngoing(true)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .build()
    }
}
