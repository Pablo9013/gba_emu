package com.whitebullstudio.gbabullemulator

import android.app.ActivityManager
import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.os.Bundle
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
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
        // The launcher icon is labelled "GBA Bull" (short, so Android doesn't
        // truncate it); use the full name in the recents / task switcher.
        @Suppress("DEPRECATION")
        setTaskDescription(ActivityManager.TaskDescription("GBA Bull Emulator"))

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
