package cl.villagranquiroz.mgliff

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.graphics.RectF
import android.os.SystemClock
import android.text.InputType
import android.view.HapticFeedbackConstants
import android.view.InputDevice
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.PointerIcon
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.graphics.createBitmap
import java.nio.ByteBuffer
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import uniffi.mgliff_core.CursorImage
import uniffi.mgliff_core.StreamInfo
import uniffi.mgliff_core.usKey

/** Linux's codes for the buttons of a mouse. */
private const val LEFT = 272u
private const val RIGHT = 273u
private const val MIDDLE = 274u

/** The computer's screen, with every way this device has to drive it. */
@SuppressLint("ViewConstructor")
class ScreenView(context: Context, private val session: Session) : ViewGroup(context), ScreenListener {
    private val video = SurfaceView(context)
    private val pointer = PointerView(context)
    private var geometry = Geometry()
    private var position = Point(0.0, 0.0)
    private var movedHere = 0L
    private val density = resources.displayMetrics.density
    private val slop = ViewConfiguration.get(context).scaledTouchSlop

    /** The on-screen keyboard is wanted. */
    var keyboardShown by mutableStateOf(false)
        private set

    /** Keys of the row over the keyboard that are held for the next one. */
    var held by mutableStateOf(emptySet<UInt>())

    init {
        setBackgroundColor(Color.BLACK)
        contentDescription = context.getString(R.string.screen)
        isFocusable = true
        isFocusableInTouchMode = true
        defaultFocusHighlightEnabled = false
        addView(video)
        addView(pointer)
        pointerIcon = PointerIcon.getSystemIcon(context, PointerIcon.TYPE_NULL)
        video.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) = session.attach(holder.surface)
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
            override fun surfaceDestroyed(holder: SurfaceHolder) = session.attach(null)
        })
        session.screen = this
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        requestFocus()
    }

    override fun onDetachedFromWindow() {
        releaseEverything()
        if (session.screen === this) session.screen = null
        super.onDetachedFromWindow()
    }

    override fun onWindowFocusChanged(focused: Boolean) {
        super.onWindowFocusChanged(focused)
        if (!focused) releaseEverything()
    }

    // Placing the picture

    override fun onSizeChanged(width: Int, height: Int, oldWidth: Int, oldHeight: Int) {
        geometry = geometry.copy(view = Size(width.toDouble(), height.toDouble()))
        sendSize()
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        val p = geometry.placement
        // The surface has to exist before there is a picture to give it a shape.
        if (p.width < 1 || p.height < 1) video.layout(0, 0, width, height)
        else video.layout(p.x.toInt(), p.y.toInt(), (p.x + p.width).toInt(), (p.y + p.height).toInt())
        pointer.layout(0, 0, width, height)
        placePointer()
    }

    override fun onMeasure(widthSpec: Int, heightSpec: Int) {
        super.onMeasure(widthSpec, heightSpec)
        val p = geometry.placement
        val exactly = { size: Double -> MeasureSpec.makeMeasureSpec(max(1, size.toInt()), MeasureSpec.EXACTLY) }
        video.measure(exactly(p.width), exactly(p.height))
        pointer.measure(widthSpec, heightSpec)
    }

    private fun place(new: Geometry) {
        if (new == geometry) return
        geometry = new
        requestLayout()
    }

    /**
     * Ask for the size the picture is drawn at. Zoomed in, that is a larger
     * picture, as far as the computer's screen has the detail.
     */
    private fun sendSize() {
        val zoom = if (session.use == Use.CONTROL) geometry.zoom else 1.0
        val factor = min(zoom, 4096.0 / max(geometry.view.width, geometry.view.height))
        session.resize((geometry.view.width * factor).toInt(), (geometry.view.height * factor).toInt(), density)
    }

    override fun onApplyWindowInsets(insets: WindowInsets): WindowInsets {
        if (android.os.Build.VERSION.SDK_INT >= 30) {
            val keyboard = insets.getInsets(WindowInsets.Type.ime()).bottom
            // The system puts it away on its own, with the back gesture.
            if (keyboard == 0 && geometry.covered > 0) keyboardShown = false
            val row = if (keyboard > 0) KEY_ROW * density else 0f
            place(geometry.covered((keyboard + row).toDouble(), position))
        }
        return super.onApplyWindowInsets(insets)
    }

    // What the session tells

    override fun onStream(info: StreamInfo) {
        video.holder.setFixedSize(info.width.toInt(), info.height.toInt())
        place(
            geometry.copy(
                video = Size(info.width.toDouble(), info.height.toDouble()),
                picture = Size(info.viewWidth.toDouble(), info.viewHeight.toDouble()),
                scale = info.scale,
            ),
        )
    }

    override fun onCursor(image: CursorImage?) {
        pointer.set(image)
        placePointer()
    }

    /**
     * The pointer follows this device's own input at once. What the computer
     * says about it is a round trip old by then, so it waits its turn.
     */
    override fun onCursorMoved(position: Point, visible: Boolean) {
        pointer.shown = visible
        if (SystemClock.uptimeMillis() - movedHere > 250) this.position = position
        placePointer()
    }

    private fun placePointer() {
        val at = geometry.local(position)
        val pixel = geometry.placement.width / max(geometry.video.width, 1.0)
        pointer.place(at, pixel.toFloat(), (geometry.scale * pixel).toFloat())
    }

    // Pointer

    private val buttons = mutableSetOf<UInt>()
    private var scrolled = false

    private fun move(x: Float, y: Float) {
        val gliff = session.gliff ?: return
        val at = geometry.remote(x.toDouble(), y.toDouble()) ?: return
        gliff.pointerMoved(at.x, at.y)
        position = at
        movedHere = SystemClock.uptimeMillis()
        pointer.shown = true
        placePointer()
    }

    private fun press(button: UInt, down: Boolean) {
        if (if (down) buttons.add(button) else buttons.remove(button)) session.gliff?.pointerButton(button, down)
    }

    private fun click(button: UInt, x: Float, y: Float) {
        move(x, y)
        press(button, true)
        press(button, false)
    }

    /** Content follows the fingers, so the wheel turns the other way. */
    private fun scroll(dx: Float, dy: Float) {
        if (dx == 0f && dy == 0f) return
        scrolled = true
        val speed = SCROLL_SPEED / density
        session.gliff?.scroll(-dx * speed, -dy * speed)
    }

    private fun endScroll() {
        if (scrolled) session.gliff?.scrollEnded()
        scrolled = false
    }

    // Mouse, trackpad and stylus, which press where they are

    private fun isPointer(event: MotionEvent) =
        event.isFromSource(InputDevice.SOURCE_MOUSE) || event.isFromSource(InputDevice.SOURCE_STYLUS)

    private fun isStylus(event: MotionEvent) = event.getToolType(0) == MotionEvent.TOOL_TYPE_STYLUS

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_HOVER_ENTER, MotionEvent.ACTION_HOVER_MOVE -> move(event.x, event.y)
            MotionEvent.ACTION_SCROLL -> {
                val notch = WHEEL_NOTCH * density
                scroll(
                    -event.getAxisValue(MotionEvent.AXIS_HSCROLL) * notch,
                    event.getAxisValue(MotionEvent.AXIS_VSCROLL) * notch,
                )
                endScroll()
            }
            MotionEvent.ACTION_BUTTON_PRESS, MotionEvent.ACTION_BUTTON_RELEASE -> onButtons(event)
            else -> return super.onGenericMotionEvent(event)
        }
        return true
    }

    private fun onButtons(event: MotionEvent) {
        move(event.x, event.y)
        press(LEFT, event.isButtonPressed(MotionEvent.BUTTON_PRIMARY))
        press(RIGHT, event.isButtonPressed(MotionEvent.BUTTON_SECONDARY))
        press(MIDDLE, event.isButtonPressed(MotionEvent.BUTTON_TERTIARY))
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_DOWN) requestFocus()
        if (!isPointer(event)) {
            touches(event)
            return true
        }
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE -> {
                for (i in 0 until event.historySize) move(event.getHistoricalX(i), event.getHistoricalY(i))
                move(event.x, event.y)
                if (isStylus(event)) press(LEFT, true) else onButtons(event)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> releaseButtons()
        }
        return true
    }

    // Fingers

    /** What the fingers on the screen turned out to be doing. */
    private enum class Gesture { UNDECIDED, SCROLL, HOLD, TWO_FINGERS, ZOOM, OVER }

    private var gesture = Gesture.OVER
    private var fingers = 0
    private var startX = 0f
    private var startY = 0f
    private var lastX = 0f
    private var lastY = 0f
    private var spread = 0f
    private var lastTapTime = 0L
    private var lastTapX = 0f
    private var lastTapY = 0f

    private val hold = Runnable {
        gesture = Gesture.HOLD
        performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        move(startX, startY)
        press(LEFT, true)
    }

    private fun touches(event: MotionEvent) {
        // The middle of the fingers that stay down.
        val leaving = if (event.actionMasked == MotionEvent.ACTION_POINTER_UP) event.actionIndex else -1
        val down = (0 until event.pointerCount).filter { it != leaving }
        val x = down.map { event.getX(it) }.average().toFloat()
        val y = down.map { event.getY(it) }.average().toFloat()
        val apart = if (down.size < 2) 0f
        else hypot(event.getX(down[0]) - event.getX(down[1]), event.getY(down[0]) - event.getY(down[1]))
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                gesture = Gesture.UNDECIDED
                fingers = 1
                startX = x
                startY = y
                postDelayed(hold, HOLD_TIME)
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                removeCallbacks(hold)
                fingers = max(fingers, down.size)
                if (gesture == Gesture.UNDECIDED) {
                    startX = x
                    startY = y
                }
                spread = apart
            }
            MotionEvent.ACTION_MOVE -> onFingers(x, y, apart)
            MotionEvent.ACTION_POINTER_UP -> {
                endScroll()
                if (gesture == Gesture.TWO_FINGERS || gesture == Gesture.ZOOM) endZoom()
            }
            MotionEvent.ACTION_UP -> {
                removeCallbacks(hold)
                if (gesture == Gesture.UNDECIDED) tap()
                finish()
            }
            MotionEvent.ACTION_CANCEL -> {
                removeCallbacks(hold)
                finish()
            }
        }
        lastX = x
        lastY = y
    }

    private fun onFingers(x: Float, y: Float, apart: Float) {
        if (gesture == Gesture.UNDECIDED) {
            val parted = fingers == 2 && abs(apart - spread) > slop * 2
            if (hypot(x - startX, y - startY) <= slop && !parted) return
            removeCallbacks(hold)
            gesture = when {
                parted -> Gesture.ZOOM
                fingers == 2 -> Gesture.TWO_FINGERS
                fingers == 1 -> Gesture.SCROLL
                else -> Gesture.OVER
            }
            if (gesture == Gesture.SCROLL || (gesture == Gesture.TWO_FINGERS && !geometry.canMove)) {
                move(startX, startY)
            }
            spread = apart
            return
        }
        val dx = x - lastX
        val dy = y - lastY
        when (gesture) {
            Gesture.HOLD -> move(x, y)
            Gesture.SCROLL -> scroll(dx, dy)
            Gesture.TWO_FINGERS, Gesture.ZOOM -> {
                // Two fingers that scroll never keep quite the same distance.
                if (gesture == Gesture.TWO_FINGERS && abs(apart - spread) > slop * 3) {
                    endScroll()
                    gesture = Gesture.ZOOM
                    spread = apart
                }
                if (gesture == Gesture.ZOOM || geometry.canMove) {
                    val factor = if (gesture == Gesture.ZOOM && spread > 0) apart / spread else 1f
                    spread = apart
                    place(
                        geometry.zoomed(
                            factor.toDouble(), lastX.toDouble(), lastY.toDouble(), dx.toDouble(), dy.toDouble(),
                        ),
                    )
                } else {
                    scroll(dx, dy)
                }
            }
            Gesture.UNDECIDED, Gesture.OVER -> {}
        }
    }

    private fun tap() {
        when (fingers) {
            1 -> {
                val now = SystemClock.uptimeMillis()
                // The second tap of a double click counts where the first one was.
                val again = now - lastTapTime < DOUBLE_TAP &&
                    hypot(startX - lastTapX, startY - lastTapY) < 30 * density
                if (!again) {
                    lastTapX = startX
                    lastTapY = startY
                }
                lastTapTime = now
                click(LEFT, lastTapX, lastTapY)
            }
            2 -> click(RIGHT, startX, startY)
            3 -> click(MIDDLE, startX, startY)
        }
    }

    private fun finish() {
        press(LEFT, false)
        endScroll()
        if (gesture == Gesture.ZOOM) endZoom()
        gesture = Gesture.OVER
    }

    private fun endZoom() {
        gesture = Gesture.OVER
        if (geometry.zoom < 1.05) place(geometry.unzoomed())
        sendSize()
    }

    // Keyboard

    fun showKeyboard(show: Boolean) {
        keyboardShown = show
        requestFocus()
        val manager = context.getSystemService(InputMethodManager::class.java)
        manager.restartInput(this)
        if (show) manager.showSoftInput(this, 0) else manager.hideSoftInputFromWindow(windowToken, 0)
    }

    override fun onCheckIsTextEditor() = keyboardShown

    override fun onCreateInputConnection(info: EditorInfo): InputConnection? {
        if (!keyboardShown) return null
        // The way to ask every keyboard for plain letters, with no guesses.
        info.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or
            InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        info.imeOptions = EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_EXTRACT_UI or
            EditorInfo.IME_ACTION_NONE
        return object : BaseInputConnection(this, false) {
            /** What a keyboard that composes has put there so far. */
            private var composing = ""

            override fun setComposingText(text: CharSequence, position: Int): Boolean {
                replace(text.toString())
                return true
            }

            override fun commitText(text: CharSequence, position: Int): Boolean {
                replace(text.toString())
                composing = ""
                return true
            }

            override fun finishComposingText(): Boolean {
                composing = ""
                return true
            }

            private fun replace(text: String) {
                val same = composing.commonPrefixWith(text)
                repeat(composing.codePointCount(same.length, composing.length)) { press(BACKSPACE) }
                if (text.length > same.length) type(text.substring(same.length))
                composing = text
            }

            override fun deleteSurroundingText(before: Int, after: Int): Boolean {
                repeat(before) { press(BACKSPACE) }
                repeat(after) { press(DELETE) }
                return true
            }
        }
    }

    /** Press a key with the held ones, and let go of those. */
    fun press(code: UInt) {
        val gliff = session.gliff ?: return
        val with = held.sorted()
        held = emptySet()
        with.forEach { gliff.key(it, true) }
        gliff.key(code, true)
        gliff.key(code, false)
        with.reversed().forEach { gliff.key(it, false) }
    }

    private fun type(text: String) {
        val key = if (held.isEmpty()) null else usKey(text.lowercase())
        if (key != null) {
            press(key.keycode)
        } else {
            held = emptySet()
            session.gliff?.typeText(text)
        }
    }

    /** The hardware keys that are down, and the code each was sent as. */
    private val keys = mutableMapOf<Int, UInt>()
    private var accent = 0

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        val gliff = session.gliff
        if (gliff == null || event.isSystem || keyCode == KeyEvent.KEYCODE_BACK) return super.onKeyDown(keyCode, event)
        // The computer repeats a key by itself while it is held.
        if (event.repeatCount > 0 && keyCode in keys) return true
        val character = event.unicodeChar
        val shortcut = event.isCtrlPressed || event.isMetaPressed || event.hasModifiers(KeyEvent.META_ALT_LEFT_ON)
        when {
            keyCode == KeyEvent.KEYCODE_CAPS_LOCK || keyCode == KeyEvent.KEYCODE_ALT_RIGHT -> {}
            shortcut -> {
                // Named by the letter on the key, wherever the layout has it.
                val plain = event.getUnicodeChar(0)
                val code = if (plain > ' '.code) usKey(String(Character.toChars(plain)))?.keycode else null
                send(keyCode, code ?: event.linuxCode())
            }
            character and KeyCharacterMap.COMBINING_ACCENT != 0 ->
                accent = character and KeyCharacterMap.COMBINING_ACCENT_MASK
            character > ' '.code -> {
                val whole = if (accent == 0) character
                else KeyEvent.getDeadChar(accent, character).takeIf { it != 0 } ?: character
                accent = 0
                val text = String(Character.toChars(whole))
                val us = usKey(text)
                val code = event.linuxCode()
                if (us != null && us.keycode == code && us.shift == event.isShiftPressed) send(keyCode, code)
                else gliff.typeText(text)
            }
            else -> send(keyCode, event.linuxCode())
        }
        return true
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent): Boolean {
        val code = keys.remove(keyCode) ?: return super.onKeyUp(keyCode, event)
        session.gliff?.key(code, false)
        return true
    }

    private fun send(keyCode: Int, code: UInt?) {
        if (code == null) return
        keys[keyCode] = code
        session.gliff?.key(code, true)
    }

    /**
     * The kernel's code for the key, which is what gliff carries. The keys of
     * an on-screen keyboard have none.
     */
    private fun KeyEvent.linuxCode(): UInt? = when {
        scanCode in 1..255 -> scanCode.toUInt()
        keyCode == KeyEvent.KEYCODE_DEL -> BACKSPACE
        keyCode == KeyEvent.KEYCODE_FORWARD_DEL -> DELETE
        keyCode == KeyEvent.KEYCODE_ENTER -> 28u
        keyCode == KeyEvent.KEYCODE_TAB -> 15u
        keyCode == KeyEvent.KEYCODE_SPACE -> 57u
        keyCode == KeyEvent.KEYCODE_ESCAPE -> 1u
        keyCode == KeyEvent.KEYCODE_DPAD_UP -> 103u
        keyCode == KeyEvent.KEYCODE_DPAD_LEFT -> 105u
        keyCode == KeyEvent.KEYCODE_DPAD_RIGHT -> 106u
        keyCode == KeyEvent.KEYCODE_DPAD_DOWN -> 108u
        else -> null
    }

    // Letting go

    private fun releaseButtons() = listOf(LEFT, RIGHT, MIDDLE).forEach { press(it, false) }

    /** Nothing may stay pressed on the computer once this app stops hearing about it. */
    private fun releaseEverything() {
        removeCallbacks(hold)
        releaseButtons()
        keys.values.forEach { session.gliff?.key(it, false) }
        keys.clear()
    }

    companion object {
        /** The height of the row of keys over the keyboard, in dp. */
        const val KEY_ROW = 46

        /**
         * Omarchy slows its own trackpads down to less than half, because its
         * terminals speed scrolling up. That setting does not reach input
         * from another device.
         */
        private const val SCROLL_SPEED = 0.5
        private const val WHEEL_NOTCH = 30f
        private const val HOLD_TIME = 350L
        private const val DOUBLE_TAP = 400L
        private const val BACKSPACE = 14u
        private const val DELETE = 111u
    }
}

/** Draws the computer's pointer over the video. */
private class PointerView(context: Context) : View(context) {
    private var image: Bitmap? = null
    private var hotX = 0
    private var hotY = 0
    private var at = Point(0.0, 0.0)
    private var pixel = 1f
    private var unit = 1f
    private val smooth = Paint(Paint.FILTER_BITMAP_FLAG)
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.BLACK }
    private val edge = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        style = Paint.Style.STROKE
        strokeWidth = 1.2f
        strokeJoin = Paint.Join.ROUND
    }
    private val source = Rect()
    private val target = RectF()

    /** For pointers the computer sends no picture of. */
    private val arrow = Path().apply {
        moveTo(0f, 0f)
        for ((x, y) in listOf(0f to 15f, 3.6f to 11.8f, 6f to 17.6f, 8.6f to 16.5f, 6.2f to 10.8f, 11f to 10.6f)) {
            lineTo(x, y)
        }
        close()
    }

    var shown = false
        set(value) {
            if (field != value) invalidate()
            field = value
        }

    fun set(cursor: CursorImage?) {
        image = cursor?.let {
            val pixels = it.bgra.copyOf()
            // Android keeps red first.
            for (i in pixels.indices step 4) {
                val blue = pixels[i]
                pixels[i] = pixels[i + 2]
                pixels[i + 2] = blue
            }
            createBitmap(it.width.toInt(), it.height.toInt())
                .apply { copyPixelsFromBuffer(ByteBuffer.wrap(pixels)) }
        }
        hotX = cursor?.hotX ?: 0
        hotY = cursor?.hotY ?: 0
        invalidate()
    }

    /** [pixel] is how large a pixel of the video is here, [unit] one of the computer's coordinates. */
    fun place(at: Point, pixel: Float, unit: Float) {
        this.at = at
        this.pixel = pixel
        this.unit = unit
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        if (!shown) return
        val (x, y) = at
        val image = image
        if (image == null) {
            canvas.translate(x.toFloat(), y.toFloat())
            canvas.scale(unit, unit)
            canvas.drawPath(arrow, fill)
            canvas.drawPath(arrow, edge)
            return
        }
        val left = x.toFloat() - hotX * pixel
        val top = y.toFloat() - hotY * pixel
        source.set(0, 0, image.width, image.height)
        target.set(left, top, left + image.width * pixel, top + image.height * pixel)
        canvas.drawBitmap(image, source, target, smooth)
    }
}
