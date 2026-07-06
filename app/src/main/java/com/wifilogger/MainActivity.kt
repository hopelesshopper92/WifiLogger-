package com.wifilogger

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.widget.*
import androidx.appcompat.app.AppCompatActivity
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.localbroadcastmanager.content.LocalBroadcastManager

class MainActivity : AppCompatActivity() {

    private val PERM_REQUEST = 100
    private val PERM_REQUEST_BG = 101
    private lateinit var statusText: TextView
    private lateinit var startButton: Button
    private lateinit var markButton: Button
    private lateinit var logTextView: TextView
    private lateinit var logScrollView: ScrollView

    private val logReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val line = intent.getStringExtra(WifiLoggerService.EXTRA_LOG_LINE) ?: return
            logTextView.append(line + "\n")
            logScrollView.post { logScrollView.fullScroll(ScrollView.FOCUS_DOWN) }
        }
    }

    private val stateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                WifiLoggerService.ACTION_STATE_STARTED -> {
                    markButton.isEnabled = true
                    statusText.text = "Logging active."
                }
                WifiLoggerService.ACTION_STATE_STOPPED -> {
                    markButton.isEnabled = false
                    statusText.text = "Logging stopped."
                }
                WifiLoggerService.ACTION_STATE_MARKED -> {
                    val label = intent.getStringExtra(WifiLoggerService.EXTRA_MARK_LABEL)
                        ?: "mark"
                    val tag = when {
                        label.endsWith("_END",   ignoreCase = true) -> "RUN_END"
                        label.endsWith("_START", ignoreCase = true) -> "RUN_START"
                        else                                         -> label
                    }
                    statusText.text = "Logging active — $tag marked."
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48, 48, 48, 48)
        }

        val titleText = TextView(this).apply {
            text = "WiFi Logger"
            textSize = 24f
            setPadding(0, 0, 0, 32)
        }

        statusText = TextView(this).apply {
            text = "Press Start to begin logging Wi-Fi events."
            textSize = 14f
            setPadding(0, 0, 0, 24)
        }

        startButton = Button(this).apply {
            text = "Start Logging"
            setOnClickListener { onStartPressed() }
        }

        val stopButton = Button(this).apply {
            text = "Stop Logging"
            setOnClickListener {
                stopService(Intent(this@MainActivity, WifiLoggerService::class.java))
                statusText.text = "Logging stopped."
                markButton.isEnabled = false
            }
        }

        markButton = Button(this).apply {
            text = "Mark: RUN_START"
            isEnabled = false
            setBackgroundColor(Color.parseColor("#CC6600"))
            setOnClickListener {
                // Toggle between RUN_START and RUN_END on successive presses so manual
                // use from the UI produces the same labelling as the control script.
                val currentLabel = tag as? String ?: "RUN_START"
                val nextLabel    = if (currentLabel == "RUN_START") "RUN_END" else "RUN_START"
                tag = nextLabel   // update for the next press
                text = "Mark: $nextLabel"

                val svcIntent = Intent(this@MainActivity, WifiLoggerService::class.java).apply {
                    action = WifiLoggerService.ACTION_MARK
                    putExtra("label", currentLabel)   // send the label we're stamping now
                }
                startService(svcIntent)
            }
        }

        val dir = getExternalFilesDir(null) ?: filesDir
        val logPathText = TextView(this).apply {
            text = "Log files saved to:\n${dir.absolutePath}"
            textSize = 11f
            setPadding(0, 32, 0, 0)
        }

        val liveLogLabel = TextView(this).apply {
            text = "Live log:"
            textSize = 12f
            setPadding(0, 24, 0, 4)
        }

        logTextView = TextView(this).apply {
            textSize = 10f
            typeface = Typeface.MONOSPACE
            setTextColor(Color.parseColor("#00CC44"))
            setBackgroundColor(Color.parseColor("#111111"))
            setPadding(12, 12, 12, 12)
        }

        logScrollView = ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 600
            )
            addView(logTextView)
        }

        layout.addView(titleText)
        layout.addView(statusText)
        layout.addView(startButton)
        layout.addView(stopButton)
        layout.addView(markButton)
        layout.addView(logPathText)
        layout.addView(liveLogLabel)
        layout.addView(logScrollView)
        setContentView(layout)

        requestRequiredPermissions()
    }

    override fun onResume() {
        super.onResume()
        val lbm = LocalBroadcastManager.getInstance(this)
        lbm.registerReceiver(logReceiver, IntentFilter(WifiLoggerService.ACTION_LOG_LINE))
        lbm.registerReceiver(stateReceiver, IntentFilter().apply {
            addAction(WifiLoggerService.ACTION_STATE_STARTED)
            addAction(WifiLoggerService.ACTION_STATE_STOPPED)
            addAction(WifiLoggerService.ACTION_STATE_MARKED)
        })
        // Sync button state in case the service was started or stopped via ADB
        // while the app was in the background or not yet open.
        if (WifiLoggerService.isRunning) {
            markButton.isEnabled = true
            if (statusText.text == "Press Start to begin logging Wi-Fi events.") {
                statusText.text = "Logging active."
            }
        } else {
            markButton.isEnabled = false
        }
    }

    override fun onPause() {
        super.onPause()
        val lbm = LocalBroadcastManager.getInstance(this)
        lbm.unregisterReceiver(logReceiver)
        lbm.unregisterReceiver(stateReceiver)
    }

    private fun onStartPressed() {
        if (!hasMandatoryPermissions()) {
            statusText.text = "Location permission required. Please grant it and try again."
            requestRequiredPermissions()
            return
        }
        startLogging()
        markButton.isEnabled = true
        val hasNearby = hasNearbyWifiPermission()
        statusText.text = if (hasNearby)
            "Logging active — SSID/BSSID will be captured."
        else
            "Logging active — SSID may show <unknown ssid> without NEARBY_WIFI_DEVICES permission."
    }

    private fun startLogging() {
        val intent = Intent(this, WifiLoggerService::class.java).apply {
            action = WifiLoggerService.ACTION_START
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }

    // Location is mandatory — without it getConnectionInfo() fallback won't work either
    private fun hasMandatoryPermissions(): Boolean =
        ContextCompat.checkSelfPermission(
            this, Manifest.permission.ACCESS_FINE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED

    // NEARBY_WIFI_DEVICES is the correct gate for SSID from transportInfo on API 33+
    private fun hasNearbyWifiPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return false
        return ContextCompat.checkSelfPermission(
            this, Manifest.permission.NEARBY_WIFI_DEVICES
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun requestRequiredPermissions() {
        val perms = mutableListOf(
            Manifest.permission.ACCESS_FINE_LOCATION,
            Manifest.permission.ACCESS_NETWORK_STATE,
            Manifest.permission.ACCESS_WIFI_STATE
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            perms.add(Manifest.permission.POST_NOTIFICATIONS)
            perms.add(Manifest.permission.NEARBY_WIFI_DEVICES)
        }
        val missing = perms.filter {
            ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isNotEmpty()) {
            ActivityCompat.requestPermissions(this, missing.toTypedArray(), PERM_REQUEST)
        } else {
            // Foreground location already granted — now ask for background separately.
            // Android 11+ forbids bundling ACCESS_BACKGROUND_LOCATION with other permissions.
            requestBackgroundLocationIfNeeded()
        }
    }

    // Must be called only after ACCESS_FINE_LOCATION is already granted.
    private fun requestBackgroundLocationIfNeeded() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        if (ContextCompat.checkSelfPermission(
                this, Manifest.permission.ACCESS_BACKGROUND_LOCATION
            ) == PackageManager.PERMISSION_GRANTED) return
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.ACCESS_BACKGROUND_LOCATION),
            PERM_REQUEST_BG
        )
    }

    private fun hasBackgroundLocation(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return true
        return ContextCompat.checkSelfPermission(
            this, Manifest.permission.ACCESS_BACKGROUND_LOCATION
        ) == PackageManager.PERMISSION_GRANTED
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)

        val granted = permissions.zip(grantResults.toTypedArray())
            .filter { it.second == PackageManager.PERMISSION_GRANTED }
            .map { it.first }

        when (requestCode) {
            PERM_REQUEST -> {
                val hasLocation = Manifest.permission.ACCESS_FINE_LOCATION in granted ||
                    ContextCompat.checkSelfPermission(
                        this, Manifest.permission.ACCESS_FINE_LOCATION
                    ) == PackageManager.PERMISSION_GRANTED

                val hasNearby = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
                    Manifest.permission.NEARBY_WIFI_DEVICES in granted || hasNearbyWifiPermission()
                else true

                when {
                    !hasLocation -> statusText.text =
                        "Location permission denied — SSID capture will fail."
                    !hasNearby  -> statusText.text =
                        "NEARBY_WIFI_DEVICES denied — SSID may be redacted on Android 13+."
                    else -> {
                        // Foreground permissions granted — request background location next
                        requestBackgroundLocationIfNeeded()
                        if (hasBackgroundLocation()) {
                            statusText.text = "All permissions granted. Press Start."
                        } else {
                            statusText.text =
                                "Grant 'Allow all the time' for location so SSID is captured when screen is locked."
                        }
                    }
                }
            }

            PERM_REQUEST_BG -> {
                val hasBg = Manifest.permission.ACCESS_BACKGROUND_LOCATION in granted ||
                    hasBackgroundLocation()
                statusText.text = if (hasBg)
                    "All permissions granted. Press Start."
                else
                    "Background location denied — SSID/BSSID will be redacted when screen is locked. " +
                    "Grant 'Allow all the time' in Settings > Apps > WiFi Logger > Permissions > Location."
            }
        }
    }
}
