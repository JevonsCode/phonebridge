package dev.phonebridge.phonebridge

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.SweepGradient
import android.os.SystemClock
import android.view.Choreographer
import android.view.MotionEvent
import android.view.Gravity
import android.view.RoundedCorner
import android.view.View
import android.view.WindowManager

/** Owner-chosen look of the "AI is controlling" screen edge. */
internal object ControlIndicatorPolicy {
    const val CYBER = "cyber"
    const val BLUE = "blue"
    const val OFF = "off"
    val styles = setOf(CYBER, BLUE, OFF)
    const val DEFAULT = CYBER
    fun normalize(value: String?): String = value?.takeIf { it in styles } ?: DEFAULT
    /** A full sweep every 4 s; the edge redraws at most 30 times a second. */
    const val SWEEP_MS = 4000L
    const val FRAME_MS = 33L
    fun sweepDegrees(elapsedMs: Long): Float = (elapsedMs % SWEEP_MS) * 360f / SWEEP_MS
}

/**
 * A non-touchable edge around the whole screen while an AI task holds control, so the owner
 * sees the phone is being operated. Injected gestures pass through it; windowScope ignores its
 * window; it is hidden for the frames of every screenshot, so AI images never contain it.
 */
internal class ControlIndicator(private val service: PhoneAccessibilityService) {
    private val manager = service.getSystemService(WindowManager::class.java)
    private var view: EdgeView? = null
    private val windowIds = mutableSetOf<Int>()
    private var captures = 0

    fun owns(windowId: Int) = windowId >= 0 && windowId in windowIds

    fun update(visible: Boolean, waiting: Boolean) {
        if (!visible && !waiting) { hide(); return }
        val style = if (visible) AutomationPreferences.controlIndicatorStyle(service) else ControlIndicatorPolicy.OFF
        val current = view
        if (current != null && current.style == style) return
        hide()
        show(style)
    }

    private fun show(style: String) {
        try {
            val target = EdgeView(service, style, cornerRadius())
            val params = WindowManager.LayoutParams(WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT,
                WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                PixelFormat.TRANSLUCENT).apply {
                gravity = Gravity.TOP or Gravity.LEFT
                setFitInsetsTypes(0)
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                title = "PhoneBridge control indicator"
            }
            target.capturing = captures > 0
            view = target
            manager.addView(target, params)
            remember(target)
            target.post { if (view === target) remember(target) }
        } catch (_: Exception) { hide() }
    }

    private fun cornerRadius(): Float = try {
        val insets = manager.maximumWindowMetrics.windowInsets
        (insets.getRoundedCorner(RoundedCorner.POSITION_TOP_LEFT)?.radius ?: 0).toFloat()
    } catch (_: Exception) { 0f }

    private fun remember(target: View) {
        val node = target.createAccessibilityNodeInfo() ?: return
        try { if (node.windowId >= 0) windowIds.add(node.windowId) } finally { node.recycle() }
    }

    fun hide() {
        val target = view ?: return
        view = null
        target.stop()
        try { manager.removeViewImmediate(target) } catch (_: Exception) { }
        // Keep the ids briefly: Android may still list the closing window in the next scan.
        BridgeSession.main.postDelayed({ if (view == null) windowIds.clear() }, 2000)
    }

    /** Hide the edge, let two frames reach the compositor, then capture. Always pair with [endCapture]. */
    fun beginCapture(ready: () -> Unit) {
        captures++
        val target = view
        if (target == null || target.style == ControlIndicatorPolicy.OFF) { ready(); return }
        target.capturing = true
        val choreographer = Choreographer.getInstance()
        choreographer.postFrameCallback { choreographer.postFrameCallback { ready() } }
    }

    fun endCapture() {
        if (captures > 0) captures--
        if (captures == 0) view?.capturing = false
    }

    internal class EdgeView(context: Context, val style: String, private val radius: Float) : View(context) {
        // Keep the non-touchable window during a capture, but never draw its edge in the image.
        var capturing = false
            set(value) { field = value; invalidate() }

        override fun dispatchTouchEvent(event: MotionEvent): Boolean {
            // Some devices do not emit accessibility touch boundaries without touch exploration.
            // Use only a physical screen-down notification while a task is active or waiting.
            if (event.actionMasked == MotionEvent.ACTION_OUTSIDE && LocalPhoneUse.hardwareTouch(event)) {
                BridgeSession.localUse.touchDown()
                BridgeSession.localInputDetected()
            }
            return false
        }

        private val density = resources.displayMetrics.density
        private val glow = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.style = Paint.Style.STROKE }
        private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.style = Paint.Style.STROKE }
        private val rect = RectF()
        private val rotation = Matrix()
        private val started = SystemClock.uptimeMillis()
        private var running = true
        private val tick = object : Runnable {
            override fun run() { if (running) { invalidate(); postDelayed(this, ControlIndicatorPolicy.FRAME_MS) } }
        }
        init {
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            isFocusable = false
            isClickable = false
            if (style == ControlIndicatorPolicy.CYBER) post(tick)
        }
        fun stop() { running = false; removeCallbacks(tick) }
        private var sweep: SweepGradient? = null
        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            sweep = SweepGradient(w / 2f, h / 2f,
                intArrayOf(Color.rgb(255, 43, 214), Color.rgb(0, 240, 255), Color.rgb(123, 92, 255),
                    Color.rgb(255, 214, 0), Color.rgb(255, 43, 214)), null)
        }

        override fun onDraw(canvas: Canvas) {
            if (capturing || style == ControlIndicatorPolicy.OFF) return
            val w = width.toFloat(); val h = height.toFloat()
            val shader = sweep
            if (style == ControlIndicatorPolicy.CYBER && shader != null) {
                rotation.setRotate(ControlIndicatorPolicy.sweepDegrees(SystemClock.uptimeMillis() - started), w / 2, h / 2)
                shader.setLocalMatrix(rotation)
                glow.shader = shader; line.shader = shader
                drawEdge(canvas, w, h, 14f * density, 70)
                drawEdge(canvas, w, h, 7f * density, 130)
                drawEdge(canvas, w, h, 3f * density, 255)
            } else {
                glow.shader = null; line.shader = null
                glow.color = Color.rgb(63, 131, 248); line.color = Color.rgb(63, 131, 248)
                drawEdge(canvas, w, h, 8f * density, 60)
                drawEdge(canvas, w, h, 3f * density, 255)
            }
        }

        private fun drawEdge(canvas: Canvas, w: Float, h: Float, stroke: Float, alpha: Int) {
            val paint = if (alpha == 255) line else glow
            paint.strokeWidth = stroke
            paint.alpha = alpha
            val inset = stroke / 2
            rect.set(inset, inset, w - inset, h - inset)
            val r = (radius - inset).coerceAtLeast(0f)
            canvas.drawRoundRect(rect, r, r, paint)
        }
    }
}
