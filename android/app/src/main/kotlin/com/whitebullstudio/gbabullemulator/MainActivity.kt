package com.whitebullstudio.gbabullemulator

import android.app.ActivityManager
import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

// Forwards physical controller + keyboard input to Dart over an EventChannel.
// Flutter's own key handling can't tell devices apart and never delivers analog
// sticks or hat D-pads, both of which we need, so we intercept at the Activity.
// The Dart side (lib/input/) maps raw key codes / axes to GBA actions.
class MainActivity : FlutterActivity(), SensorEventListener {
    private val channelName = "gba_emu/input"
    private var sink: EventChannel.EventSink? = null

    // Cartridge-hardware sensors (M3): accelerometer (tilt), gyroscope (gyro)
    // and ambient light (solar) streamed to Dart; the vibrator drives rumble.
    private var sensorManager: SensorManager? = null
    private var sensorSink: EventChannel.EventSink? = null
    private var vibrator: Vibrator? = null

    // Wi-Fi low-latency lock held for the duration of a network link session
    // (v2.0 M2): keeps the radio out of power-save so Wi-Fi RTT stays low.
    private var wifiLock: WifiManager.WifiLock? = null

    // LAN discovery (mDNS/NSD) so a joiner can find a host without typing an IP
    // (v2.0 M3). Owns its own method + event channels; see NsdHelper.
    private var nsd: NsdHelper? = null

    // Bluetooth RFCOMM RTT measurement for the Link-test screen (v2.0 BT0). Owns its
    // own method channel; see BluetoothLinkTest. Measurement only — no native/link ties.
    private var btLinkTest: BluetoothLinkTest? = null

    // Bluetooth link connect flow (v2.0 BT2): host/join + discovery + the 4-digit code,
    // bridging a connected RFCOMM socket to the native link via BluetoothLinkPump.
    private var btLink: BluetoothLink? = null

    // Axes we care about: left stick, right stick (Z/RZ), the hat D-pad, and the
    // L2/R2 triggers (controllers vary: LTRIGGER/RTRIGGER on some, GAS/BRAKE on
    // others — forward all; each rests at 0 and is captured as a normal press).
    private val axes = intArrayOf(
        MotionEvent.AXIS_X, MotionEvent.AXIS_Y,
        MotionEvent.AXIS_Z, MotionEvent.AXIS_RZ,
        MotionEvent.AXIS_HAT_X, MotionEvent.AXIS_HAT_Y,
        MotionEvent.AXIS_LTRIGGER, MotionEvent.AXIS_RTRIGGER,
        MotionEvent.AXIS_GAS, MotionEvent.AXIS_BRAKE,
    )

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Launcher label is the short "Pocket"; use the full name in recents.
        @Suppress("DEPRECATION")
        setTaskDescription(ActivityManager.TaskDescription("Pocket — GBA Emulator"))

        sensorManager = getSystemService(Context.SENSOR_SERVICE) as? SensorManager
        vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            (getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(args: Any?, events: EventChannel.EventSink?) {
                    sink = events
                }

                override fun onCancel(args: Any?) {
                    sink = null
                }
            })

        // Motion / light sensors: registered only while Dart is listening (a
        // game with the relevant cartridge hardware is open), to save battery.
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "gba_emu/sensors")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(args: Any?, events: EventChannel.EventSink?) {
                    sensorSink = events
                    val sm = sensorManager ?: return
                    sm.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)?.let {
                        sm.registerListener(this@MainActivity, it, SensorManager.SENSOR_DELAY_GAME)
                    }
                    sm.getDefaultSensor(Sensor.TYPE_GYROSCOPE)?.let {
                        sm.registerListener(this@MainActivity, it, SensorManager.SENSOR_DELAY_GAME)
                    }
                    sm.getDefaultSensor(Sensor.TYPE_LIGHT)?.let {
                        sm.registerListener(this@MainActivity, it, SensorManager.SENSOR_DELAY_NORMAL)
                    }
                }

                override fun onCancel(args: Any?) {
                    sensorManager?.unregisterListener(this@MainActivity)
                    sensorSink = null
                }
            })

        // Rumble: Dart sends an amplitude 0..255 (0 cancels).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "gba_emu/rumble")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "set" -> {
                        setRumble((call.arguments as? Int) ?: 0)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        // Keep the screen on during a link session (either transport), so a slow
        // Bluetooth/Wi-Fi trade isn't interrupted by the display sleeping. Toggled by
        // the link UI; applied to the Activity window on the main thread.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "gba/keep_awake")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "set" -> {
                        val on = (call.arguments as? Boolean) ?: false
                        runOnUiThread {
                            if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        // Wi-Fi low-latency lock, held while a network link session is active.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "gba/wifi_lock")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "acquire" -> { acquireWifiLock(); result.success(null) }
                    "release" -> { releaseWifiLock(); result.success(null) }
                    else -> result.notImplemented()
                }
            }

        // LAN discovery (mDNS/NSD) for Wi-Fi link play: host advertises, joiner browses.
        nsd = NsdHelper(applicationContext, flutterEngine.dartExecutor.binaryMessenger)

        // Bluetooth RFCOMM RTT measurement (BT0 gate): needs the Activity for the
        // runtime BLUETOOTH_CONNECT permission request.
        btLinkTest = BluetoothLinkTest(this, flutterEngine.dartExecutor.binaryMessenger)

        // Bluetooth link connect flow (BT2): host/join + discovery + code.
        btLink = BluetoothLink(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    private fun acquireWifiLock() {
        if (wifiLock?.isHeld == true) return
        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        } else {
            @Suppress("DEPRECATION")
            WifiManager.WIFI_MODE_FULL_HIGH_PERF
        }
        val lock = wm.createWifiLock(mode, "gba:link").apply {
            setReferenceCounted(false)
            acquire()
        }
        wifiLock = lock
    }

    private fun releaseWifiLock() {
        wifiLock?.let { if (it.isHeld) it.release() }
        wifiLock = null
    }

    override fun onSensorChanged(event: SensorEvent) {
        val s = sensorSink ?: return
        when (event.sensor.type) {
            Sensor.TYPE_ACCELEROMETER -> s.success(hashMapOf(
                "type" to "accel",
                "x" to event.values[0].toDouble(),
                "y" to event.values[1].toDouble(),
                "z" to event.values[2].toDouble()))
            Sensor.TYPE_GYROSCOPE -> s.success(hashMapOf(
                "type" to "gyro",
                "x" to event.values[0].toDouble(),
                "y" to event.values[1].toDouble(),
                "z" to event.values[2].toDouble()))
            Sensor.TYPE_LIGHT -> s.success(hashMapOf(
                "type" to "light",
                "lux" to event.values[0].toDouble()))
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}

    // Amplitude-controlled vibration where supported. The OS honours the
    // system vibration setting; the Dart-side rumble toggle gates calls here.
    private fun setRumble(amplitude: Int) {
        val v = vibrator ?: return
        if (!v.hasVibrator()) return
        if (amplitude <= 0) {
            v.cancel()
            return
        }
        val amp = amplitude.coerceIn(1, 255)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            // Re-sent by Dart (~every 120 ms) while active, so a 220 ms one-shot
            // sustains without a gap and stops shortly after the game lets go.
            v.vibrate(VibrationEffect.createOneShot(220L, amp))
        } else {
            @Suppress("DEPRECATION")
            v.vibrate(220L)
        }
    }

    override fun onDestroy() {
        sensorManager?.unregisterListener(this)
        vibrator?.cancel()
        releaseWifiLock()
        nsd?.dispose()
        nsd = null
        btLinkTest?.dispose()
        btLinkTest = null
        btLink?.dispose()
        btLink = null
        super.onDestroy()
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        return handleKey(event) || super.dispatchKeyEvent(event)
    }

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        return handleMotion(event) || super.dispatchGenericMotionEvent(event)
    }

    private fun handleKey(event: KeyEvent): Boolean {
        val s = sink ?: return false
        if (isSystemKey(event.keyCode)) return false
        val src = event.source
        val gamepad = hasSource(src, InputDevice.SOURCE_GAMEPAD) ||
            hasSource(src, InputDevice.SOURCE_JOYSTICK)
        val keyboard = hasSource(src, InputDevice.SOURCE_KEYBOARD)
        if (!gamepad && !keyboard) return false

        when (event.action) {
            KeyEvent.ACTION_DOWN -> if (event.repeatCount == 0) {
                send(s, deviceName(event.deviceId), "key", event.keyCode, 1.0)
            }
            KeyEvent.ACTION_UP -> send(s, deviceName(event.deviceId), "key", event.keyCode, 0.0)
            else -> return false
        }
        // Consume gamepad keys; let keyboard keys also reach Flutter (text fields).
        return gamepad
    }

    private fun handleMotion(event: MotionEvent): Boolean {
        val s = sink ?: return false
        if (!hasSource(event.source, InputDevice.SOURCE_JOYSTICK)) return false
        if (event.action != MotionEvent.ACTION_MOVE) return false
        val name = deviceName(event.deviceId)
        for (axis in axes) {
            send(s, name, "axis", axis, event.getAxisValue(axis).toDouble())
        }
        return true
    }

    private fun send(s: EventChannel.EventSink, device: String, kind: String, code: Int, value: Double) {
        s.success(hashMapOf("device" to device, "kind" to kind, "code" to code, "value" to value))
    }

    private fun deviceName(deviceId: Int): String =
        InputDevice.getDevice(deviceId)?.name ?: "unknown"

    private fun hasSource(source: Int, flag: Int): Boolean = (source and flag) == flag

    // Never swallow system keys — the OS needs them.
    private fun isSystemKey(keyCode: Int): Boolean = when (keyCode) {
        KeyEvent.KEYCODE_BACK,
        KeyEvent.KEYCODE_HOME,
        KeyEvent.KEYCODE_APP_SWITCH,
        KeyEvent.KEYCODE_POWER,
        KeyEvent.KEYCODE_VOLUME_UP,
        KeyEvent.KEYCODE_VOLUME_DOWN,
        KeyEvent.KEYCODE_VOLUME_MUTE -> true
        else -> false
    }
}
