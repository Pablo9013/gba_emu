package com.whitebullstudio.gbabullemulator

import android.app.ActivityManager
import android.os.Bundle
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel

// Forwards physical controller + keyboard input to Dart over an EventChannel.
// Flutter's own key handling can't tell devices apart and never delivers analog
// sticks or hat D-pads, both of which we need, so we intercept at the Activity.
// The Dart side (lib/input/) maps raw key codes / axes to GBA actions.
class MainActivity : FlutterActivity() {
    private val channelName = "gba_emu/input"
    private var sink: EventChannel.EventSink? = null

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
