package com.sidewire.receiver

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.VelocityTracker
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.TextView
import com.sidewire.receiver.network.USBStreamServer
import com.sidewire.receiver.video.HardwareDecoder
import kotlin.math.abs
import kotlin.math.hypot

class MainActivity : Activity(), SurfaceHolder.Callback, USBStreamServer.StreamListener {

    private enum class OrientationMode(val prefValue: Int, val activityInfo: Int, val label: String) {
        SENSOR_LANDSCAPE(0, ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE, "Auto Landscape"),
        LANDSCAPE(1, ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE, "Landscape 0°"),
        REVERSE_LANDSCAPE(2, ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE, "Landscape 180°"),
        PORTRAIT(3, ActivityInfo.SCREEN_ORIENTATION_PORTRAIT, "Portrait"),
        FULL_SENSOR(4, ActivityInfo.SCREEN_ORIENTATION_FULL_SENSOR, "Auto (Semua)");

        fun next(): OrientationMode {
            val all = entries
            return all[(ordinal + 1) % all.size]
        }

        companion object {
            fun fromPref(value: Int): OrientationMode =
                entries.firstOrNull { it.prefValue == value } ?: SENSOR_LANDSCAPE
        }
    }

    private enum class TouchMode(val prefValue: Int, val label: String) {
        TOUCH_SCROLL(0, "Touch Scroll"),
        MOUSE_DRAG(1, "Mouse Drag");

        fun toggle(): TouchMode = if (this == TOUCH_SCROLL) MOUSE_DRAG else TOUCH_SCROLL

        companion object {
            fun fromPref(value: Int): TouchMode =
                entries.firstOrNull { it.prefValue == value } ?: TOUCH_SCROLL
        }
    }

    private enum class TouchGestureState {
        IDLE,
        PENDING_SINGLE,
        ONE_FINGER_SCROLL,
        DRAGGING,
        RIGHT_CLICKED,
        TWO_FINGER_GESTURE,
        MULTI_IGNORE
    }

    /**
     * Hidden 1x1 editor view that captures direct keystrokes from Android's soft keyboard
     * without composing-text lag or fullscreen extract UI in landscape.
     */
    private inner class KeyboardBridgeView(context: Context) : View(context) {
        init {
            isFocusable = true
            isFocusableInTouchMode = true
        }

        override fun onCheckIsTextEditor(): Boolean = true

        override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
            outAttrs.inputType = InputType.TYPE_CLASS_TEXT or
                InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or
                InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_ACTION_NONE

            return object : BaseInputConnection(this, false) {
                override fun commitText(text: CharSequence?, newCursorPosition: Int): Boolean {
                    if (!text.isNullOrEmpty()) {
                        sendTextToMac(text)
                    }
                    return true
                }

                override fun setComposingText(text: CharSequence?, newCursorPosition: Int): Boolean {
                    if (!text.isNullOrEmpty()) {
                        sendTextToMac(text)
                    }
                    return true
                }

                override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
                    val count = beforeLength.coerceAtLeast(1)
                    repeat(count) {
                        streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_BACKSPACE)
                    }
                    return true
                }

                override fun sendKeyEvent(event: KeyEvent): Boolean {
                    if (event.action == KeyEvent.ACTION_DOWN) {
                        handleHardwareOrSoftKey(event)
                    }
                    return true
                }
            }
        }

        override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
            if (handleHardwareOrSoftKey(event)) return true
            return super.onKeyDown(keyCode, event)
        }
    }

    companion object {
        private const val PREFS_NAME = "sidewire_prefs"
        private const val KEY_ORIENTATION = "orientation_mode"
        private const val KEY_TOUCH_MODE = "touch_mode"
        private const val CONTROLS_AUTO_HIDE_MS = 4000L
        private const val LONG_PRESS_MS = 450L
        private const val DOUBLE_TAP_WINDOW_MS = 300L
        private const val PINCH_STEP_PX = 55f
        private const val FLING_INTERVAL_MS = 16L
        private const val FLING_FRICTION = 0.89f
    }

    private lateinit var rootLayout: FrameLayout
    private lateinit var surfaceView: SurfaceView
    private lateinit var keyboardBridgeView: KeyboardBridgeView
    private lateinit var overlayContainer: LinearLayout
    private lateinit var statusTitle: TextView
    private lateinit var statusSubtitle: TextView
    private lateinit var controlsBar: LinearLayout
    private lateinit var rotateButton: TextView
    private lateinit var touchModeButton: TextView
    private lateinit var keyboardButton: TextView
    private lateinit var shortcutBarScroll: HorizontalScrollView

    private val mainHandler = Handler(Looper.getMainLooper())
    private val hideControlsRunnable = Runnable {
        if (isStreamingActive) {
            controlsBar.visibility = View.GONE
        }
    }

    // Touch gesture tracking
    private var touchSlopPx = 12f
    private var gestureState = TouchGestureState.IDLE
    private var downX = 0f
    private var downY = 0f
    private var lastSingleX = 0f
    private var lastSingleY = 0f
    private var lastTapUpTimeMs = 0L
    private var lastTapUpX = 0f
    private var lastTapUpY = 0f
    private var isDoubleTapDragArmed = false

    // 2-finger scroll & pinch tracking
    private var lastScrollMidX = 0f
    private var lastScrollMidY = 0f
    private var lastPinchSpan = 0f
    private var accumulatedPinchDelta = 0f

    // Scroll inertia / momentum
    private var velocityTracker: VelocityTracker? = null
    private var flingVxPerFrame = 0f
    private var flingVyPerFrame = 0f
    private val flingRunnable = object : Runnable {
        override fun run() {
            if (!isStreamingActive) return
            if (abs(flingVxPerFrame) < 0.8f && abs(flingVyPerFrame) < 0.8f) {
                flingVxPerFrame = 0f
                flingVyPerFrame = 0f
                return
            }
            streamServer?.sendTouchEvent(USBStreamServer.TOUCH_SCROLL, flingVxPerFrame, flingVyPerFrame)
            flingVxPerFrame *= FLING_FRICTION
            flingVyPerFrame *= FLING_FRICTION
            mainHandler.postDelayed(this, FLING_INTERVAL_MS)
        }
    }

    private val longPressRunnable = Runnable {
        if (gestureState == TouchGestureState.PENDING_SINGLE && isStreamingActive) {
            gestureState = TouchGestureState.RIGHT_CLICKED
            surfaceView.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            val (nx, ny) = normalizeToSurface(downX, downY)
            streamServer?.sendTouchEvent(USBStreamServer.TOUCH_RIGHT_CLICK, nx, ny)
        }
    }

    @Volatile
    private var activeSurface: Surface? = null
    private var streamServer: USBStreamServer? = null

    private var streamWidth = 0
    private var streamHeight = 0
    private var isStreamingActive = false
    private var isKeyboardVisible = false
    private var orientationMode = OrientationMode.SENSOR_LANDSCAPE
    private var touchMode = TouchMode.TOUCH_SCROLL

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        touchSlopPx = ViewConfiguration.get(this).scaledTouchSlop.toFloat().coerceAtLeast(10f)

        val prefs = getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        orientationMode = OrientationMode.fromPref(prefs.getInt(KEY_ORIENTATION, 0))
        touchMode = TouchMode.fromPref(prefs.getInt(KEY_TOUCH_MODE, 0))
        requestedOrientation = orientationMode.activityInfo

        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }

        buildContentView()
        enterImmersiveMode()

        streamServer = USBStreamServer(
            surfaceProvider = { activeSurface },
            displaySizeProvider = {
                val dm = resources.displayMetrics
                val realW = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    windowManager.currentWindowMetrics.bounds.width()
                } else {
                    @Suppress("DEPRECATION")
                    val realDm = android.util.DisplayMetrics()
                    @Suppress("DEPRECATION")
                    windowManager.defaultDisplay.getRealMetrics(realDm)
                    realDm.widthPixels
                }
                val realH = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    windowManager.currentWindowMetrics.bounds.height()
                } else {
                    @Suppress("DEPRECATION")
                    val realDm = android.util.DisplayMetrics()
                    @Suppress("DEPRECATION")
                    windowManager.defaultDisplay.getRealMetrics(realDm)
                    realDm.heightPixels
                }
                val w = if (realW > 0) realW else dm.widthPixels
                val h = if (realH > 0) realH else dm.heightPixels
                Pair(maxOf(w, h), minOf(w, h))
            },
            listener = this
        ).also { it.start() }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun buildContentView() {
        rootLayout = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
            addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
                if (streamWidth > 0 && streamHeight > 0) {
                    updateSurfaceAspectRatio(streamWidth, streamHeight)
                }
            }
        }

        surfaceView = SurfaceView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
                Gravity.CENTER
            )
            holder.addCallback(this@MainActivity)
            setOnTouchListener { _, event -> handleSurfaceTouch(event) }
        }
        rootLayout.addView(surfaceView)

        keyboardBridgeView = KeyboardBridgeView(this).apply {
            layoutParams = FrameLayout.LayoutParams(1, 1)
            alpha = 0f
        }
        rootLayout.addView(keyboardBridgeView)

        overlayContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.BLACK)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }

        statusTitle = TextView(this).apply {
            text = "SideWire Ready"
            setTextColor(Color.WHITE)
            textSize = 24f
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            gravity = Gravity.CENTER
        }

        statusSubtitle = TextView(this).apply {
            text = "Hubungkan kabel USB ke Mac"
            setTextColor(Color.argb(180, 255, 255, 255))
            textSize = 15f
            gravity = Gravity.CENTER
            setPadding(0, 16, 0, 0)
        }

        overlayContainer.addView(statusTitle)
        overlayContainer.addView(statusSubtitle)
        rootLayout.addView(overlayContainer)

        val density = resources.displayMetrics.density
        val marginBottom = (28 * density).toInt()
        val gap = (10 * density).toInt()

        // Floating macOS shortcut strip shown at the top while tablet keyboard is open
        shortcutBarScroll = buildMacShortcutBar(density)
        rootLayout.addView(shortcutBarScroll)

        controlsBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            ).apply {
                bottomMargin = marginBottom
            }
        }

        rotateButton = makePillButton("Rotasi: ${orientationMode.label}", density) {
            cycleOrientationMode()
        }
        touchModeButton = makePillButton("Sentuh: ${touchMode.label}", density) {
            toggleTouchMode()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                marginStart = gap
            }
        }
        keyboardButton = makePillButton("⌨ Keyboard", density) {
            toggleSoftKeyboard()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                marginStart = gap
            }
        }

        controlsBar.addView(rotateButton)
        controlsBar.addView(touchModeButton)
        controlsBar.addView(keyboardButton)
        rootLayout.addView(controlsBar)

        setContentView(rootLayout)
    }

    private fun buildMacShortcutBar(density: Float): HorizontalScrollView {
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            val padH = (10 * density).toInt()
            val padV = (6 * density).toInt()
            setPadding(padH, padV, padH, padV)
        }

        val items = listOf(
            "Esc" to USBStreamServer.SPECIAL_ESCAPE,
            "Tab" to USBStreamServer.SPECIAL_TAB,
            "⌘A" to USBStreamServer.SPECIAL_SELECT_ALL,
            "⌘C" to USBStreamServer.SPECIAL_COPY,
            "⌘V" to USBStreamServer.SPECIAL_PASTE,
            "⌘Z" to USBStreamServer.SPECIAL_UNDO,
            "←" to USBStreamServer.SPECIAL_LEFT,
            "→" to USBStreamServer.SPECIAL_RIGHT,
            "↑" to USBStreamServer.SPECIAL_UP,
            "↓" to USBStreamServer.SPECIAL_DOWN
        )

        val gap = (6 * density).toInt()
        for ((label, code) in items) {
            val btn = makeCompactKeyButton(label, density) {
                streamServer?.sendSpecialKey(code)
            }
            btn.layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { marginEnd = gap }
            bar.addView(btn)
        }

        val closeBtn = makeCompactKeyButton("Tutup ✕", density, accent = true) {
            hideSoftKeyboard()
        }
        bar.addView(closeBtn)

        return HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            setBackgroundColor(Color.argb(200, 22, 22, 24))
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP
            )
            addView(bar)
        }
    }

    private fun makeCompactKeyButton(
        label: String,
        density: Float,
        accent: Boolean = false,
        onClick: () -> Unit
    ): TextView {
        val padH = (12 * density).toInt()
        val padV = (7 * density).toInt()
        return TextView(this).apply {
            text = label
            setTextColor(Color.WHITE)
            textSize = 13f
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setPadding(padH, padV, padH, padV)
            background = GradientDrawable().apply {
                setColor(if (accent) Color.argb(220, 180, 50, 50) else Color.argb(210, 58, 58, 62))
                cornerRadius = 8f * density
            }
            setOnClickListener { onClick() }
        }
    }

    private fun makePillButton(label: String, density: Float, onClick: () -> Unit): TextView {
        val padH = (16 * density).toInt()
        val padV = (10 * density).toInt()
        return TextView(this).apply {
            text = label
            setTextColor(Color.WHITE)
            textSize = 14f
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setPadding(padH, padV, padH, padV)
            background = GradientDrawable().apply {
                setColor(Color.argb(185, 36, 36, 38))
                cornerRadius = 24f * density
                setStroke((1 * density).toInt(), Color.argb(95, 255, 255, 255))
            }
            setOnClickListener { onClick() }
        }
    }

    private fun sendTextToMac(text: CharSequence) {
        var i = 0
        while (i < text.length) {
            val cp = Character.codePointAt(text, i)
            if (cp == '\n'.code || cp == '\r'.code) {
                streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_ENTER)
            } else {
                streamServer?.sendUnicodeChar(cp)
            }
            i += Character.charCount(cp)
        }
    }

    private fun handleHardwareOrSoftKey(event: KeyEvent): Boolean {
        return when (event.keyCode) {
            KeyEvent.KEYCODE_DEL -> {
                streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_BACKSPACE)
                true
            }
            KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> {
                streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_ENTER)
                true
            }
            KeyEvent.KEYCODE_TAB -> {
                streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_TAB)
                true
            }
            KeyEvent.KEYCODE_ESCAPE -> {
                streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_ESCAPE)
                true
            }
            KeyEvent.KEYCODE_DPAD_LEFT -> {
                streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_LEFT)
                true
            }
            KeyEvent.KEYCODE_DPAD_RIGHT -> {
                streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_RIGHT)
                true
            }
            KeyEvent.KEYCODE_DPAD_UP -> {
                streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_UP)
                true
            }
            KeyEvent.KEYCODE_DPAD_DOWN -> {
                streamServer?.sendSpecialKey(USBStreamServer.SPECIAL_DOWN)
                true
            }
            else -> {
                val unicode = event.unicodeChar
                if (unicode != 0 && !event.isSystem) {
                    streamServer?.sendUnicodeChar(unicode)
                    true
                } else {
                    false
                }
            }
        }
    }

    private fun toggleSoftKeyboard() {
        if (isKeyboardVisible) {
            hideSoftKeyboard()
        } else {
            showSoftKeyboard()
        }
    }

    private fun showSoftKeyboard() {
        isKeyboardVisible = true
        controlsBar.visibility = View.GONE
        shortcutBarScroll.visibility = View.VISIBLE
        keyboardBridgeView.requestFocus()
        val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
        imm?.showSoftInput(keyboardBridgeView, InputMethodManager.SHOW_FORCED)
    }

    private fun hideSoftKeyboard() {
        isKeyboardVisible = false
        shortcutBarScroll.visibility = View.GONE
        val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
        imm?.hideSoftInputFromWindow(keyboardBridgeView.windowToken, 0)
        keyboardBridgeView.clearFocus()
        enterImmersiveMode()
    }

    private fun normalizeToSurface(x: Float, y: Float): Pair<Float, Float> {
        val w = surfaceView.width.coerceAtLeast(1).toFloat()
        val h = surfaceView.height.coerceAtLeast(1).toFloat()
        return Pair((x / w).coerceIn(0f, 1f), (y / h).coerceIn(0f, 1f))
    }

    private fun stopFling() {
        mainHandler.removeCallbacks(flingRunnable)
        flingVxPerFrame = 0f
        flingVyPerFrame = 0f
    }

    private fun startFlingFromVelocityTracker() {
        val vt = velocityTracker ?: return
        vt.computeCurrentVelocity(1000, 6000f)
        val vxPerFrame = vt.xVelocity * (FLING_INTERVAL_MS / 1000f)
        val vyPerFrame = vt.yVelocity * (FLING_INTERVAL_MS / 1000f)
        if (hypot(vxPerFrame.toDouble(), vyPerFrame.toDouble()) > 3.5) {
            flingVxPerFrame = vxPerFrame
            flingVyPerFrame = vyPerFrame
            mainHandler.removeCallbacks(flingRunnable)
            mainHandler.postDelayed(flingRunnable, FLING_INTERVAL_MS)
        }
    }

    private fun handleSurfaceTouch(event: MotionEvent): Boolean {
        if (!isStreamingActive) return false

        if (velocityTracker == null) {
            velocityTracker = VelocityTracker.obtain()
        }
        velocityTracker?.addMovement(event)

        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                stopFling()
                mainHandler.removeCallbacks(longPressRunnable)
                gestureState = TouchGestureState.PENDING_SINGLE
                downX = event.x
                downY = event.y
                lastSingleX = event.x
                lastSingleY = event.y

                val now = System.currentTimeMillis()
                val distFromLastTap = hypot((event.x - lastTapUpX).toDouble(), (event.y - lastTapUpY).toDouble())
                isDoubleTapDragArmed = (now - lastTapUpTimeMs) < DOUBLE_TAP_WINDOW_MS && distFromLastTap < (touchSlopPx * 4f)

                mainHandler.postDelayed(longPressRunnable, LONG_PRESS_MS)
            }

            MotionEvent.ACTION_POINTER_DOWN -> {
                stopFling()
                mainHandler.removeCallbacks(longPressRunnable)
                if (event.pointerCount == 2) {
                    if (gestureState == TouchGestureState.DRAGGING) {
                        val (nx, ny) = normalizeToSurface(event.getX(0), event.getY(0))
                        streamServer?.sendTouchEvent(USBStreamServer.TOUCH_UP, nx, ny)
                    }
                    gestureState = TouchGestureState.TWO_FINGER_GESTURE
                    lastScrollMidX = (event.getX(0) + event.getX(1)) * 0.5f
                    lastScrollMidY = (event.getY(0) + event.getY(1)) * 0.5f
                    lastPinchSpan = hypot(
                        (event.getX(1) - event.getX(0)).toDouble(),
                        (event.getY(1) - event.getY(0)).toDouble()
                    ).toFloat()
                    accumulatedPinchDelta = 0f

                    val (mnx, mny) = normalizeToSurface(lastScrollMidX, lastScrollMidY)
                    streamServer?.sendTouchEvent(USBStreamServer.TOUCH_MOVE, mnx, mny)
                } else if (event.pointerCount >= 3) {
                    gestureState = TouchGestureState.MULTI_IGNORE
                    showControlsTemporarily()
                }
            }

            MotionEvent.ACTION_MOVE -> {
                when (gestureState) {
                    TouchGestureState.PENDING_SINGLE -> {
                        val dist = hypot((event.x - downX).toDouble(), (event.y - downY).toDouble())
                        if (dist > touchSlopPx) {
                            mainHandler.removeCallbacks(longPressRunnable)
                            val shouldDrag = (touchMode == TouchMode.MOUSE_DRAG) || isDoubleTapDragArmed
                            if (shouldDrag) {
                                gestureState = TouchGestureState.DRAGGING
                                val (dnx, dny) = normalizeToSurface(downX, downY)
                                streamServer?.sendTouchEvent(USBStreamServer.TOUCH_DOWN, dnx, dny)
                                val (nx, ny) = normalizeToSurface(event.x, event.y)
                                streamServer?.sendTouchEvent(USBStreamServer.TOUCH_DRAG, nx, ny)
                            } else {
                                gestureState = TouchGestureState.ONE_FINGER_SCROLL
                                val (dnx, dny) = normalizeToSurface(downX, downY)
                                streamServer?.sendTouchEvent(USBStreamServer.TOUCH_MOVE, dnx, dny)
                                val dx = event.x - lastSingleX
                                val dy = event.y - lastSingleY
                                streamServer?.sendTouchEvent(USBStreamServer.TOUCH_SCROLL, dx, dy)
                            }
                            lastSingleX = event.x
                            lastSingleY = event.y
                        }
                    }

                    TouchGestureState.ONE_FINGER_SCROLL -> {
                        val dx = event.x - lastSingleX
                        val dy = event.y - lastSingleY
                        lastSingleX = event.x
                        lastSingleY = event.y
                        if (dx != 0f || dy != 0f) {
                            streamServer?.sendTouchEvent(USBStreamServer.TOUCH_SCROLL, dx, dy)
                        }
                    }

                    TouchGestureState.DRAGGING -> {
                        val (nx, ny) = normalizeToSurface(event.x, event.y)
                        streamServer?.sendTouchEvent(USBStreamServer.TOUCH_DRAG, nx, ny)
                    }

                    TouchGestureState.TWO_FINGER_GESTURE -> {
                        if (event.pointerCount >= 2) {
                            val midX = (event.getX(0) + event.getX(1)) * 0.5f
                            val midY = (event.getY(0) + event.getY(1)) * 0.5f
                            val span = hypot(
                                (event.getX(1) - event.getX(0)).toDouble(),
                                (event.getY(1) - event.getY(0)).toDouble()
                            ).toFloat()

                            val spanDelta = span - lastPinchSpan
                            val dx = midX - lastScrollMidX
                            val dy = midY - lastScrollMidY

                            lastPinchSpan = span
                            lastScrollMidX = midX
                            lastScrollMidY = midY

                            accumulatedPinchDelta += spanDelta
                            if (abs(accumulatedPinchDelta) >= PINCH_STEP_PX) {
                                val zoomDir = if (accumulatedPinchDelta > 0f) 1f else -1f
                                accumulatedPinchDelta = 0f
                                streamServer?.sendTouchEvent(USBStreamServer.TOUCH_ZOOM, zoomDir, 0f)
                            } else if (dx != 0f || dy != 0f) {
                                streamServer?.sendTouchEvent(USBStreamServer.TOUCH_SCROLL, dx, dy)
                            }
                        }
                    }

                    else -> {}
                }
            }

            MotionEvent.ACTION_POINTER_UP -> {
                if (gestureState == TouchGestureState.TWO_FINGER_GESTURE && event.pointerCount <= 2) {
                    startFlingFromVelocityTracker()
                    gestureState = TouchGestureState.MULTI_IGNORE
                }
            }

            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                mainHandler.removeCallbacks(longPressRunnable)
                when (gestureState) {
                    TouchGestureState.PENDING_SINGLE -> {
                        val (nx, ny) = normalizeToSurface(event.x, event.y)
                        streamServer?.sendTouchEvent(USBStreamServer.TOUCH_DOWN, nx, ny)
                        streamServer?.sendTouchEvent(USBStreamServer.TOUCH_UP, nx, ny)
                        lastTapUpTimeMs = System.currentTimeMillis()
                        lastTapUpX = event.x
                        lastTapUpY = event.y
                    }

                    TouchGestureState.ONE_FINGER_SCROLL -> {
                        startFlingFromVelocityTracker()
                    }

                    TouchGestureState.DRAGGING -> {
                        val (nx, ny) = normalizeToSurface(event.x, event.y)
                        streamServer?.sendTouchEvent(USBStreamServer.TOUCH_UP, nx, ny)
                    }

                    else -> {}
                }
                velocityTracker?.recycle()
                velocityTracker = null
                gestureState = TouchGestureState.IDLE
            }
        }
        return true
    }

    private fun cycleOrientationMode() {
        orientationMode = orientationMode.next()
        requestedOrientation = orientationMode.activityInfo
        rotateButton.text = "Rotasi: ${orientationMode.label}"

        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putInt(KEY_ORIENTATION, orientationMode.prefValue)
            .apply()

        if (isStreamingActive) {
            showControlsTemporarily()
        }
        enterImmersiveMode()
    }

    private fun toggleTouchMode() {
        touchMode = touchMode.toggle()
        touchModeButton.text = "Sentuh: ${touchMode.label}"

        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putInt(KEY_TOUCH_MODE, touchMode.prefValue)
            .apply()

        if (isStreamingActive) {
            showControlsTemporarily()
        }
    }

    private fun showControlsTemporarily() {
        mainHandler.removeCallbacks(hideControlsRunnable)
        controlsBar.visibility = View.VISIBLE
        mainHandler.postDelayed(hideControlsRunnable, CONTROLS_AUTO_HIDE_MS)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        enterImmersiveMode()
        rootLayout.post {
            if (streamWidth > 0 && streamHeight > 0) {
                updateSurfaceAspectRatio(streamWidth, streamHeight)
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && !isKeyboardVisible) {
            enterImmersiveMode()
        }
    }

    override fun onResume() {
        super.onResume()
        if (!isKeyboardVisible) {
            enterImmersiveMode()
        }
    }

    override fun onDestroy() {
        stopFling()
        mainHandler.removeCallbacks(hideControlsRunnable)
        mainHandler.removeCallbacks(longPressRunnable)
        velocityTracker?.recycle()
        velocityTracker = null
        streamServer?.stop()
        streamServer = null
        super.onDestroy()
    }

    private fun enterImmersiveMode() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let { controller ->
                controller.hide(WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars())
                controller.systemBarsBehavior =
                    WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                    or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                    or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_FULLSCREEN
                )
        }
    }

    private fun updateSurfaceAspectRatio(videoWidth: Int, videoHeight: Int) {
        if (videoWidth <= 0 || videoHeight <= 0) return
        val parentW = rootLayout.width
        val parentH = rootLayout.height
        if (parentW <= 0 || parentH <= 0) return

        val videoAspect = videoWidth.toFloat() / videoHeight.toFloat()
        val parentAspect = parentW.toFloat() / parentH.toFloat()

        val targetW: Int
        val targetH: Int
        if (videoAspect > parentAspect) {
            targetW = parentW
            targetH = (parentW / videoAspect).toInt()
        } else {
            targetH = parentH
            targetW = (parentH * videoAspect).toInt()
        }

        val lp = surfaceView.layoutParams as FrameLayout.LayoutParams
        if (lp.width != targetW || lp.height != targetH) {
            surfaceView.layoutParams = FrameLayout.LayoutParams(targetW, targetH, Gravity.CENTER)
        }
    }

    // --- SurfaceHolder.Callback ---

    override fun surfaceCreated(holder: SurfaceHolder) {
        activeSurface = holder.surface
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        activeSurface = holder.surface
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        activeSurface = null
        streamServer?.onSurfaceDestroyed()
    }

    private fun readySubtitleText(): String {
        val ip = USBStreamServer.getLocalWiFiIPv4()
        return if (ip != null) {
            "Hubungkan USB ke Mac • Wi-Fi: $ip"
        } else {
            "Hubungkan kabel USB ke Mac"
        }
    }

    // --- USBStreamServer.StreamListener ---

    override fun onWaitingForConnection() {
        runOnUiThread {
            isStreamingActive = false
            stopFling()
            hideSoftKeyboard()
            mainHandler.removeCallbacks(hideControlsRunnable)
            mainHandler.removeCallbacks(longPressRunnable)
            statusTitle.text = "SideWire Ready"
            statusSubtitle.text = readySubtitleText()
            overlayContainer.visibility = View.VISIBLE
            controlsBar.visibility = View.VISIBLE
        }
    }

    override fun onStreamConnected(width: Int, height: Int, codecType: Int) {
        streamWidth = width
        streamHeight = height
        val codecLabel = if (codecType == HardwareDecoder.CODEC_HEVC) "HEVC" else "H.264"
        runOnUiThread {
            updateSurfaceAspectRatio(width, height)
            statusTitle.text = "Menghubungkan…"
            statusSubtitle.text = "${width}×${height} • $codecLabel"
            overlayContainer.visibility = View.VISIBLE
        }
    }

    override fun onFirstFrameRendered() {
        runOnUiThread {
            isStreamingActive = true
            overlayContainer.visibility = View.GONE
            controlsBar.visibility = View.GONE
        }
    }

    override fun onBrightnessChanged(brightnessPercent: Int) {
        runOnUiThread {
            val lp = window.attributes
            lp.screenBrightness = if (brightnessPercent < 0) {
                WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
            } else {
                (brightnessPercent.coerceIn(1, 100) / 100f)
            }
            window.attributes = lp
            android.util.Log.i("SideWireServer", "Applied window LCD brightness: $brightnessPercent%")
        }
    }

    override fun onStreamDisconnected(reason: String?) {
        runOnUiThread {
            // Restore system brightness when Mac disconnects
            val lp = window.attributes
            lp.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
            window.attributes = lp

            isStreamingActive = false
            stopFling()
            hideSoftKeyboard()
            mainHandler.removeCallbacks(hideControlsRunnable)
            mainHandler.removeCallbacks(longPressRunnable)
            statusTitle.text = "SideWire Ready"
            statusSubtitle.text = readySubtitleText()
            overlayContainer.visibility = View.VISIBLE
            controlsBar.visibility = View.VISIBLE
        }
    }
}
