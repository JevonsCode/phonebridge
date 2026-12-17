package dev.phonebridge.phonebridge

import android.view.InputDevice
import android.view.MotionEvent
import android.view.accessibility.AccessibilityEvent

/** Main-thread arbitration. Layout, click, text and scroll events do not prove physical input. */
class LocalPhoneUse(private val uptime: () -> Long, private val quietMillis: Long = 10_000) {
    companion object {
        fun requireFreshTarget(method: String) {
            if (method in setOf("tap", "long_press", "swipe", "node_action", "commit_text", "set_text", "global_action"))
                throw BridgeFailure("OBSERVATION_REQUIRED", "Local input changed the screen. Request fresh state or a screenshot before acting.")
        }

        // The accessibility injector and shell input use virtual devices. Never inspect coordinates.
        internal fun hardwareTouch(source: Int, deviceId: Int, virtual: Boolean?) =
            source and InputDevice.SOURCE_TOUCHSCREEN == InputDevice.SOURCE_TOUCHSCREEN &&
                deviceId > 0 && virtual == false

        internal fun hardwareTouch(event: MotionEvent) =
            hardwareTouch(event.source, event.deviceId, event.device?.isVirtual)
    }

    enum class Touch { ACTIVITY, ACCESSIBILITY }
    private val held = mutableSetOf<Touch>()
    private var quietUntil = 0L
    val active: Boolean get() = held.isNotEmpty() || uptime() < quietUntil

    // ACTION_OUTSIDE reports only the down edge. Do not latch it waiting for a nonexistent UP.
    fun touchDown() { quietUntil = uptime() + quietMillis }
    fun begin(source: Touch) { held.add(source); touchDown() }
    fun end(source: Touch) { if (held.remove(source)) touchDown() }

    private class Injection(val start: Long, var end: Long = Long.MAX_VALUE,
        var startSeen: Boolean = false, var endSeen: Boolean = false)
    private val injections = ArrayDeque<Injection>()

    fun beginRemoteGesture(start: Long) {
        endRemoteGesture()
        if (injections.size == 32) injections.removeFirst()
        injections.addLast(Injection(start))
    }

    fun endRemoteGesture() {
        injections.lastOrNull()?.takeIf { it.end == Long.MAX_VALUE }?.end = uptime()
    }

    fun accessibilityEvent(type: Int, eventTime: Long): Boolean {
        val down = type == AccessibilityEvent.TYPE_TOUCH_INTERACTION_START
        if (!down && type != AccessibilityEvent.TYPE_TOUCH_INTERACTION_END) return false
        val source = Touch.ACCESSIBILITY
        if (!down && source in held) {
            end(source)
            return true
        }
        // Match by original event time, not delivery time. Each injection has at most one
        // start/end pair. A second touch must still interrupt the automation.
        val own = injections.firstOrNull {
            eventTime in it.start..it.end && (if (down) !it.startSeen else !it.endSeen)
        }
        if (own != null) {
            if (down) own.startSeen = true else own.endSeen = true
            return false
        }
        if (down) begin(source) else touchDown() // Service may have attached mid-touch.
        return true
    }
}
