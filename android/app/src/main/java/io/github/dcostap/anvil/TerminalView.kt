package io.github.dcostap.anvil

// The screen of a remote Terminal: a Canvas that draws the Ghostty frame, and a hidden text field that takes the
// phone keyboard's input. Adapted from t3code's Android terminal (MIT, Copyright (c) 2026 T3 Tools Inc.),
// `apps/mobile/modules/t3-terminal/android`: TerminalCanvasView, T3TerminalView, TerminalInputConnection,
// TerminalEnterListener and TerminalNavigationKeyListener.

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.Typeface
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.view.ActionMode
import android.view.GestureDetector
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.Menu
import android.view.MenuItem
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.OverScroller
import android.widget.TextView
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min

// Ctrl and Alt from the key bar. Each applies to the next key, then turns off.
class StickyKeys {
    var ctrl by mutableStateOf(false)
    var alt by mutableStateOf(false)
    val mods: Int get() = (if (ctrl) TerminalNative.CTRL else 0) or (if (alt) TerminalNative.ALT else 0)
    fun clear() { ctrl = false; alt = false }
}

private const val MAX_DELETE_LENGTH = 1024

// Text the terminal already received from the hidden input. The input is empty by the time an IME deletes, so this
// is what its UTF-16 lengths refer to.
internal class TerminalSentText {
    private val text = StringBuilder()
    private var deletedHighSurrogate = false

    fun append(sent: CharSequence) {
        discardDeletedSurrogate()
        text.append(sent)
        if (text.length > MAX_DELETE_LENGTH) text.delete(0, text.length - MAX_DELETE_LENGTH)
    }

    fun removeUnits(units: Int): Int {
        val start = (text.length - units).coerceAtLeast(0)
        val removed = units - (text.length - start) + text.codePointCount(start, text.length) -
            if (deletedHighSurrogate && units > 0) 1 else 0
        // The low half already sent DEL; keep the high half only for the IME's unit count.
        deletedHighSurrogate = start > 0 && start < text.length &&
            Character.isHighSurrogate(text[start - 1]) && Character.isLowSurrogate(text[start])
        text.setLength(start)
        return removed
    }

    fun removeCodePoints(count: Int): Int {
        discardDeletedSurrogate()
        val known = count.coerceAtMost(text.codePointCount(0, text.length))
        text.setLength(text.offsetByCodePoints(text.length, -known))
        return count
    }

    private fun discardDeletedSurrogate() {
        if (deletedHighSurrogate) text.setLength(text.length - 1)
        deletedHighSurrogate = false
    }
}

// The hidden input clears after every change, so text that an IME deletes was already sent to the terminal. Some
// keyboards delete through these calls instead of KEYCODE_DEL, so they become one Backspace for each code point.
internal class TerminalInputConnection(
    target: InputConnection, private val sentText: TerminalSentText, private val sendDeletes: (count: Int) -> Unit,
) : InputConnectionWrapper(target, true) {
    override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
        if (beforeLength > 0) sendDeletes(sentText.removeUnits(beforeLength).coerceAtMost(MAX_DELETE_LENGTH))
        return super.deleteSurroundingText(beforeLength, afterLength)
    }

    override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int): Boolean {
        if (beforeLength > 0) sendDeletes(sentText.removeCodePoints(beforeLength).coerceAtMost(MAX_DELETE_LENGTH))
        return super.deleteSurroundingTextInCodePoints(beforeLength, afterLength)
    }
}

// Enter from the keyboard's action button or a hardware key. An unconsumed Enter key-up makes a single-line field
// move focus to the next view, so the terminal stops getting keys.
internal class TerminalEnterListener(private val sendEnter: () -> Unit) : TextView.OnEditorActionListener {
    override fun onEditorAction(view: TextView?, actionId: Int, event: KeyEvent?): Boolean {
        val keyUp = event?.action == KeyEvent.ACTION_UP
        val imeSend = actionId == EditorInfo.IME_ACTION_SEND && !keyUp
        val hardwareEnter = event?.keyCode == KeyEvent.KEYCODE_ENTER || event?.keyCode == KeyEvent.KEYCODE_NUMPAD_ENTER
        if (imeSend || (hardwareEnter && !keyUp)) sendEnter()
        return imeSend || hardwareEnter
    }
}

// The Ghostty key of a hardware key that types no text, or null.
internal fun ghosttyKeyOf(keyCode: Int): Int? = when (keyCode) {
    KeyEvent.KEYCODE_DPAD_UP -> TerminalNative.KEY_UP
    KeyEvent.KEYCODE_DPAD_DOWN -> TerminalNative.KEY_DOWN
    KeyEvent.KEYCODE_DPAD_LEFT -> TerminalNative.KEY_LEFT
    KeyEvent.KEYCODE_DPAD_RIGHT -> TerminalNative.KEY_RIGHT
    KeyEvent.KEYCODE_TAB -> TerminalNative.KEY_TAB
    KeyEvent.KEYCODE_ESCAPE -> TerminalNative.KEY_ESCAPE
    KeyEvent.KEYCODE_MOVE_HOME -> TerminalNative.KEY_HOME
    KeyEvent.KEYCODE_MOVE_END -> TerminalNative.KEY_END
    KeyEvent.KEYCODE_PAGE_UP -> TerminalNative.KEY_PAGE_UP
    KeyEvent.KEYCODE_PAGE_DOWN -> TerminalNative.KEY_PAGE_DOWN
    KeyEvent.KEYCODE_FORWARD_DEL -> TerminalNative.KEY_DELETE
    in KeyEvent.KEYCODE_F1..KeyEvent.KEYCODE_F12 -> TerminalNative.KEY_F1 + (keyCode - KeyEvent.KEYCODE_F1)
    else -> null
}

// The Ghostty key that types `char` on a US layout, for a key with Ctrl or Alt, or null.
internal fun ghosttyKeyOf(char: Char): Int? = when (val c = char.lowercaseChar()) {
    in 'a'..'z' -> TerminalNative.KEY_A + (c - 'a')
    in '0'..'9' -> TerminalNative.KEY_DIGIT_0 + (c - '0')
    ' ' -> TerminalNative.KEY_SPACE
    '`' -> 1; '\\' -> 2; '[' -> 3; ']' -> 4; ',' -> 5; '=' -> 16; '-' -> 46; '.' -> 47; '\'' -> 48; ';' -> 49; '/' -> 50
    else -> null
}

private fun eventMods(event: KeyEvent): Int = (if (event.isShiftPressed) TerminalNative.SHIFT else 0) or
    (if (event.isCtrlPressed) TerminalNative.CTRL else 0) or (if (event.isAltPressed) TerminalNative.ALT else 0)

// `full`: the phone has Full control. With View access, the Machine refuses input, so the phone only watches.
class TerminalView(context: Context, private val terminal: RemoteTerminal, private val sticky: StickyKeys,
    private val full: Boolean) : FrameLayout(context) {
    private val canvas = TerminalCanvas(context)
    private val sentText = TerminalSentText()
    private var clearing = false
    private val preferences = context.getSharedPreferences("terminal", Context.MODE_PRIVATE)

    // Newer Android can request autofill even with importantForAutofill=no. No autofill type keeps terminal input
    // out of credential autofill.
    private val input = object : EditText(context) {
        override fun getAutofillType(): Int = View.AUTOFILL_TYPE_NONE

        override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection? =
            super.onCreateInputConnection(outAttrs)?.let { connection ->
                TerminalInputConnection(connection, sentText) { count -> repeat(count) { press(TerminalNative.KEY_BACKSPACE) } }
            }
    }

    init {
        setBackgroundColor(BACKGROUND)
        canvas.fontSizeSp = preferences.getFloat("font_size", canvas.fontSizeSp)
        canvas.onScrollRows = { terminal.scroll(it) }
        canvas.onTap = { showKeyboard() }
        canvas.onCellMetricsChanged = { measureGrid() }
        canvas.onFontSizeChanged = { preferences.edit().putFloat("font_size", it).apply() }
        canvas.terminal = terminal
        configureInput()
        addView(canvas, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        addView(input, LayoutParams(1, 1))
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        terminal.onFrame = { canvas.setFrame(it) }
        terminal.refresh()
    }

    override fun onDetachedFromWindow() {
        terminal.onFrame = null
        super.onDetachedFromWindow()
    }

    override fun onSizeChanged(width: Int, height: Int, oldWidth: Int, oldHeight: Int) {
        super.onSizeChanged(width, height, oldWidth, oldHeight)
        post { measureGrid() }
    }

    private fun measureGrid() {
        if (canvas.width <= 0 || canvas.height <= 0) return
        val cols = (canvas.usableWidth() / canvas.cellWidthPx).toInt().coerceIn(2, 500)
        val rows = (canvas.usableHeight() / canvas.cellHeightPx).toInt().coerceIn(2, 300)
        terminal.resize(cols, rows, canvas.cellWidthPx.toInt(), canvas.cellHeightPx.toInt())
    }

    // A tap opens the keyboard and takes control, so the session gets this screen's size.
    fun showKeyboard() {
        if (!full) return
        terminal.take()
        input.requestFocus()
        context.getSystemService(InputMethodManager::class.java)?.showSoftInput(input, 0)
    }

    // The screen and its scrollback as text.
    fun screenText(): String = terminal.text()

    // A key from the key bar or the keyboard, with the sticky modifiers.
    fun press(key: Int, mods: Int = 0) {
        terminal.key(key, mods or sticky.mods)
        sticky.clear()
    }

    private fun typeText(text: String) {
        val mods = sticky.mods
        // Sticky Ctrl and Alt apply to one key. A longer commit, such as a swiped word, clears them.
        sticky.clear()
        if (mods != 0 && text.codePointCount(0, text.length) == 1) {
            val key = ghosttyKeyOf(text[0])
            when {
                key != null -> terminal.key(key, mods, text.lowercase())
                mods and TerminalNative.ALT != 0 -> terminal.type("\u001b$text")
                else -> terminal.type(text)
            }
            return
        }
        terminal.type(text)
    }

    fun paste() {
        val clip = context.getSystemService(ClipboardManager::class.java)?.primaryClip ?: return
        val text = (0 until clip.itemCount).joinToString("") { clip.getItemAt(it).coerceToText(context) }
        terminal.paste(text)
    }

    private fun configureInput() {
        input.setSingleLine(true)
        input.setTextColor(Color.TRANSPARENT)
        input.setBackgroundColor(Color.TRANSPARENT)
        input.alpha = 0.01f
        input.isFocusableInTouchMode = true
        input.imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_EXTRACT_UI or
            EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
        // No suggestions: each key goes to the program at once, as on a hardware keyboard.
        input.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or
            InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        input.setPadding(0, 0, 0, 0)
        // Enter sends CR: raw-mode programs read LF as Ctrl+J.
        input.setOnEditorActionListener(TerminalEnterListener { press(TerminalNative.KEY_ENTER) })
        input.setOnKeyListener { _, keyCode, event ->
            val key = ghosttyKeyOf(keyCode)
            val letter = event.unicodeChar.takeIf { it > 0 }?.toChar()?.let(::ghosttyKeyOf)
            when {
                // Unconsumed arrow and Tab key events move focus away from the terminal input.
                key != null -> { if (event.action == KeyEvent.ACTION_DOWN) press(key, eventMods(event)); true }
                event.action != KeyEvent.ACTION_DOWN -> false
                keyCode == KeyEvent.KEYCODE_DEL -> { sentText.removeCodePoints(1); press(TerminalNative.KEY_BACKSPACE, eventMods(event)); true }
                (event.isCtrlPressed || event.isAltPressed) && letter != null -> {
                    terminal.key(letter, eventMods(event), event.getUnicodeChar(0).toChar().toString()); true
                }
                else -> false
            }
        }
        input.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit

            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {
                if (clearing || s == null || count <= 0) return
                val end = (start + count).coerceAtMost(s.length)
                if (start < end) {
                    val text = s.subSequence(start, end).toString()
                    sentText.append(text)
                    typeText(text)
                }
            }

            override fun afterTextChanged(editable: Editable?) {
                if (clearing || editable.isNullOrEmpty()) return
                clearing = true
                editable.clear()
                clearing = false
            }
        })
    }

    companion object {
        const val BACKGROUND = 0xFF1C1E26.toInt()
    }
}

private class TerminalTypefaces(context: Context) {
    val regular: Typeface = try {
        Typeface.createFromAsset(context.assets, "fonts/JetBrainsMono-Regular.ttf")
    } catch (_: RuntimeException) { Typeface.MONOSPACE }
}

// Draws the frame. A Viewer shows the Controller's grid scaled to the width, with its bottom in view.
internal class TerminalCanvas(context: Context) : View(context) {
    private companion object {
        const val MENU_COPY = 1
        const val MENU_SELECT_ALL = 2
        const val MENU_PASTE = 3
        const val HANDLE_COLOR = 0xFF7AA2F7.toInt()
        const val MIN_FONT = 6f
        const val MAX_FONT = 24f
    }

    private val density = resources.displayMetrics.density
    private val scaledDensity = density * resources.configuration.fontScale
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG)
    private val typefaces = TerminalTypefaces(context)
    private val gestures = GestureDetector(context, Gestures())
    private val pinch = ScaleGestureDetector(context, Pinch())
    private val padding = 4f * density
    private var frame: TerminalFrame? = null
    private var scrollRemainder = 0f
    private val scroller = OverScroller(context)
    private var flingLastY = 0
    private val flingRunnable = object : Runnable {
        override fun run() {
            if (!scroller.computeScrollOffset()) return
            val y = scroller.currY
            scrollBy((flingLastY - y).toFloat())
            flingLastY = y
            postOnAnimation(this)
        }
    }
    private var cursorOn = true
    private val cursorBlink = object : Runnable {
        override fun run() {
            val current = frame ?: return
            if (!current.cursorBlinking || !current.cursorVisible) return
            cursorOn = !cursorOn
            invalidate()
            postDelayed(this, 500)
        }
    }

    var terminal: RemoteTerminal? = null
    var onScrollRows: ((Int) -> Unit)? = null
    var onTap: (() -> Unit)? = null
    var onCellMetricsChanged: (() -> Unit)? = null
    var onFontSizeChanged: ((Float) -> Unit)? = null

    private val handlePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private var selectionActive = false
    private var dragSelecting = false
    private var draggingHandle = false
    private var anchorCol = 0
    private var anchorRow = 0
    private var extentCol = 0
    private var extentRow = 0
    // The word-snapped span of the first long press. Extending anchors to the far word edge, so the word never
    // shrinks during a drag.
    private var wordStartCol = 0
    private var wordStartRow = 0
    private var wordEndCol = 0
    private var wordEndRow = 0
    private var actionMode: ActionMode? = null
    // The selection's ends in viewport cells, from the frame, for the handles.
    private var selectionEndpointsValid = false
    private var selectionStartCol = 0
    private var selectionStartRow = 0
    private var selectionEndCol = 0
    private var selectionEndRow = 0

    var fontSizeSp: Float = 13f
        set(value) {
            val size = value.coerceIn(MIN_FONT, MAX_FONT)
            if (field == size) return
            field = size
            updateCellMetrics()
        }

    var cellWidthPx = 1f
        private set
    var cellHeightPx = 1f
        private set
    private var baselineOffsetPx = 1f
    // The scale and offset of the grid inside the padding. A Viewer's wider grid scales down.
    private var scale = 1f
    private var offsetY = 0f

    init {
        isClickable = true
        isFocusable = true
        updateCellMetrics()
    }

    fun setFrame(value: TerminalFrame) {
        frame = value
        cursorOn = true
        updateLayout()
        updateSelectionEndpoints()
        removeCallbacks(cursorBlink)
        if (value.cursorBlinking && value.cursorVisible) postDelayed(cursorBlink, 500)
        invalidate()
    }

    fun usableWidth(): Float = max(width - padding * 2f, 1f)
    fun usableHeight(): Float = max(height - padding * 2f, 1f)

    private fun updateLayout() {
        val current = frame ?: return
        val gridWidth = current.cols * cellWidthPx
        val gridHeight = current.rows * cellHeightPx
        scale = min(1f, usableWidth() / gridWidth)
        offsetY = min(0f, usableHeight() - gridHeight * scale)
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        updateLayout()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val current = frame
        canvas.drawColor(current?.background ?: TerminalView.BACKGROUND)
        if (current == null) return
        canvas.save()
        canvas.clipRect(padding, padding, width - padding, height - padding)
        canvas.translate(padding, padding + offsetY)
        canvas.scale(scale, scale)
        val firstRow = max(0, (-offsetY / scale / cellHeightPx).toInt())
        for (row in firstRow until current.rows) {
            val top = row * cellHeightPx
            val bottom = top + cellHeightPx
            for (column in 0 until current.cols) {
                val index = row * current.cols + column
                val left = column * cellWidthPx
                val background = current.cellBackgrounds[index]
                val flags = current.cellFlags[index]
                paint.style = Paint.Style.FILL
                paint.color = if (flags and TerminalFrame.SELECTED != 0) blend(current.cursorColor, background, 0.32f) else background
                if (paint.color != current.background || flags and TerminalFrame.SELECTED != 0) {
                    canvas.drawRect(left, top, left + cellWidthPx + 0.5f, bottom + 0.5f, paint)
                }
                val text = current.cellText[index]
                if (text.isNotEmpty() && flags and TerminalFrame.INVISIBLE == 0) {
                    configureTextPaint(flags, current.cellForegrounds[index])
                    canvas.drawText(text, left, top + baselineOffsetPx, paint)
                    drawOverline(canvas, flags, left, top, left + cellWidthPx)
                }
            }
        }
        if (current.cursorVisible && cursorOn && current.cursorX in 0 until current.cols && current.cursorY in 0 until current.rows) {
            drawCursor(canvas, current)
        }
        canvas.restore()
        drawSelectionHandles(canvas)
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        pinch.onTouchEvent(event)
        if (event.actionMasked == MotionEvent.ACTION_DOWN) {
            parent?.requestDisallowInterceptTouchEvent(true)
            // A touch always stops a fling, also when a selection handle takes the touch.
            scroller.forceFinished(true)
            removeCallbacks(flingRunnable)
        } else if (event.actionMasked == MotionEvent.ACTION_UP || event.actionMasked == MotionEvent.ACTION_CANCEL) {
            parent?.requestDisallowInterceptTouchEvent(false)
        }
        if (pinch.isInProgress) return true
        return when {
            dragSelecting -> {
                when (event.actionMasked) {
                    MotionEvent.ACTION_MOVE -> extendSelectionTo(event.x, event.y)
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> { dragSelecting = false; showSelectionActions() }
                }
                true
            }
            event.actionMasked == MotionEvent.ACTION_DOWN && grabHandleAt(event.x, event.y) -> true
            else -> gestures.onTouchEvent(event) || super.onTouchEvent(event)
        }
    }

    override fun onDetachedFromWindow() {
        removeCallbacks(cursorBlink)
        removeCallbacks(flingRunnable)
        actionMode?.finish()
        super.onDetachedFromWindow()
    }

    private fun updateCellMetrics() {
        paint.textSize = fontSizeSp * scaledDensity
        paint.typeface = typefaces.regular
        cellWidthPx = ceil(paint.measureText("M").toDouble()).toFloat().coerceAtLeast(1f)
        val metrics = paint.fontMetrics
        val glyphHeight = metrics.descent - metrics.ascent
        cellHeightPx = ceil((glyphHeight * 1.1f).toDouble()).toFloat().coerceAtLeast(1f)
        baselineOffsetPx = (cellHeightPx - glyphHeight) / 2f - metrics.ascent
        updateLayout()
        // A pinch resizes the session once, at its end.
        if (!pinch.isInProgress) onCellMetricsChanged?.invoke()
        invalidate()
    }

    private fun configureTextPaint(flags: Int, color: Int) {
        paint.typeface = typefaces.regular
        paint.isFakeBoldText = flags and TerminalFrame.BOLD != 0
        paint.textSkewX = if (flags and TerminalFrame.ITALIC != 0) -0.2f else 0f
        paint.textSize = fontSizeSp * scaledDensity
        paint.color = color
        paint.style = Paint.Style.FILL
        paint.isUnderlineText = flags and TerminalFrame.UNDERLINE != 0
        paint.isStrikeThruText = flags and TerminalFrame.STRIKETHROUGH != 0
    }

    private fun drawCursor(canvas: Canvas, current: TerminalFrame) {
        val left = current.cursorX * cellWidthPx
        val top = current.cursorY * cellHeightPx
        val right = left + cellWidthPx
        val bottom = top + cellHeightPx
        paint.color = current.cursorColor
        paint.isUnderlineText = false
        paint.isStrikeThruText = false
        when (current.cursorStyle) {
            0 -> canvas.drawRect(left, top, left + max(2f * density, 2f), bottom, paint)
            2 -> canvas.drawRect(left, bottom - max(2f * density, 2f), right, bottom, paint)
            3 -> {
                paint.style = Paint.Style.STROKE
                paint.strokeWidth = max(density, 1f)
                canvas.drawRect(left, top, right, bottom, paint)
            }
            else -> {
                paint.style = Paint.Style.FILL
                canvas.drawRect(left, top, right, bottom, paint)
                val index = current.cursorY * current.cols + current.cursorX
                val text = current.cellText[index]
                val flags = current.cellFlags[index]
                if (text.isNotEmpty() && flags and TerminalFrame.INVISIBLE == 0) {
                    configureTextPaint(flags, current.background)
                    canvas.drawText(text, left, top + baselineOffsetPx, paint)
                    drawOverline(canvas, flags, left, top, right)
                }
            }
        }
    }

    private fun drawOverline(canvas: Canvas, flags: Int, left: Float, top: Float, right: Float) {
        if (flags and TerminalFrame.OVERLINE != 0) canvas.drawRect(left, top + 1f, right, top + max(2f, density), paint)
    }

    private fun scrollBy(pixels: Float) {
        scrollRemainder += pixels / (cellHeightPx * scale)
        val rows = scrollRemainder.toInt()
        if (rows != 0) {
            scrollRemainder -= rows
            // Ghostty scrolls up with a negative delta. A drag up shows newer rows.
            onScrollRows?.invoke(rows)
        }
    }

    private fun columnAt(px: Float): Int {
        val cols = frame?.cols ?: return 0
        return ((px - padding) / scale / cellWidthPx).toInt().coerceIn(0, max(cols - 1, 0))
    }

    private fun rowAt(py: Float): Int {
        val rows = frame?.rows ?: return 0
        return ((py - padding - offsetY) / scale / cellHeightPx).toInt().coerceIn(0, max(rows - 1, 0))
    }

    private fun startWordSelection(px: Float, py: Float) {
        val terminal = terminal ?: return
        val col = columnAt(px)
        val row = rowAt(py)
        // Set before the selection: the terminal shows the frame at once, and the ends update only while a
        // selection is active.
        selectionActive = true
        if (!terminal.selectWord(col, row)) {
            selectionActive = false
            return
        }
        dragSelecting = true
        draggingHandle = false
        if (selectionEndpointsValid) {
            wordStartCol = selectionStartCol; wordStartRow = selectionStartRow
            wordEndCol = selectionEndCol; wordEndRow = selectionEndRow
        } else {
            wordStartCol = col; wordStartRow = row; wordEndCol = col; wordEndRow = row
        }
        anchorCol = wordStartCol; anchorRow = wordStartRow
        extentCol = col; extentRow = row
        performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
    }

    private fun extendSelectionTo(px: Float, py: Float) {
        if (!selectionActive) return
        val col = columnAt(px)
        val row = rowAt(py)
        if (col == extentCol && row == extentRow) return
        extentCol = col; extentRow = row
        if (!draggingHandle) {
            val beforeWord = row < wordStartRow || (row == wordStartRow && col < wordStartCol)
            if (beforeWord) { anchorCol = wordEndCol; anchorRow = wordEndRow } else { anchorCol = wordStartCol; anchorRow = wordStartRow }
        }
        terminal?.extendSelection(anchorCol, anchorRow, col, row)
    }

    private fun clearSelection() {
        if (!selectionActive) return
        selectionActive = false
        dragSelecting = false
        draggingHandle = false
        selectionEndpointsValid = false
        actionMode?.finish()
        terminal?.clearSelection()
    }

    private fun copySelection() {
        val text = terminal?.selectionText() ?: return
        if (text.isEmpty()) return
        context.getSystemService(ClipboardManager::class.java)?.setPrimaryClip(ClipData.newPlainText("Terminal", text))
    }

    private fun handleCenterX(col: Int, leadingEdge: Boolean): Float = padding + (col + if (leadingEdge) 0 else 1) * cellWidthPx * scale
    private fun handleCenterY(row: Int): Float = padding + offsetY + (row + 1) * cellHeightPx * scale + handleRadius()
    private fun handleRadius(): Float = max(cellHeightPx * scale * 0.45f, 12f)

    private fun grabHandleAt(px: Float, py: Float): Boolean {
        if (!selectionActive || !selectionEndpointsValid) return false
        val slop = max(handleRadius() * 2f, 24 * density)
        fun near(cx: Float, cy: Float): Boolean {
            val dx = px - cx
            val dy = py - cy
            return dx * dx + dy * dy <= slop * slop
        }
        val startGrabbed = near(handleCenterX(selectionStartCol, true), handleCenterY(selectionStartRow))
        val endGrabbed = !startGrabbed && near(handleCenterX(selectionEndCol, false), handleCenterY(selectionEndRow))
        if (!startGrabbed && !endGrabbed) return false
        if (startGrabbed) {
            anchorCol = selectionEndCol; anchorRow = selectionEndRow
            extentCol = selectionStartCol; extentRow = selectionStartRow
        } else {
            anchorCol = selectionStartCol; anchorRow = selectionStartRow
            extentCol = selectionEndCol; extentRow = selectionEndRow
        }
        dragSelecting = true
        draggingHandle = true
        actionMode?.finish()
        return true
    }

    private fun updateSelectionEndpoints() {
        selectionEndpointsValid = false
        val current = frame
        if (!selectionActive || current == null) return
        var first = -1
        var last = -1
        for (index in 0 until current.cols * current.rows) {
            if (current.cellFlags[index] and TerminalFrame.SELECTED != 0) {
                if (first < 0) first = index
                last = index
            }
        }
        if (first >= 0 && current.cols > 0) {
            selectionStartCol = first % current.cols; selectionStartRow = first / current.cols
            selectionEndCol = last % current.cols; selectionEndRow = last / current.cols
            selectionEndpointsValid = true
        }
    }

    private fun selectionBounds(): Rect {
        val startCol = if (selectionEndpointsValid) selectionStartCol else min(anchorCol, extentCol)
        val endCol = if (selectionEndpointsValid) selectionEndCol else max(anchorCol, extentCol)
        val startRow = if (selectionEndpointsValid) selectionStartRow else min(anchorRow, extentRow)
        val endRow = if (selectionEndpointsValid) selectionEndRow else max(anchorRow, extentRow)
        val left = padding + min(startCol, endCol) * cellWidthPx * scale
        val right = padding + (max(startCol, endCol) + 1) * cellWidthPx * scale
        val top = padding + offsetY + startRow * cellHeightPx * scale
        val bottom = padding + offsetY + (endRow + 1) * cellHeightPx * scale
        return Rect(left.toInt(), top.toInt(), right.toInt(), bottom.toInt())
    }

    private fun showSelectionActions() {
        if (actionMode != null || !selectionActive) return
        actionMode = startActionMode(object : ActionMode.Callback2() {
            override fun onCreateActionMode(mode: ActionMode, menu: Menu): Boolean {
                menu.add(Menu.NONE, MENU_COPY, 0, android.R.string.copy)
                menu.add(Menu.NONE, MENU_PASTE, 1, android.R.string.paste)
                menu.add(Menu.NONE, MENU_SELECT_ALL, 2, android.R.string.selectAll)
                return true
            }

            override fun onPrepareActionMode(mode: ActionMode, menu: Menu): Boolean = false

            override fun onActionItemClicked(mode: ActionMode, item: MenuItem): Boolean = when (item.itemId) {
                MENU_COPY -> { copySelection(); clearSelection(); true }
                MENU_PASTE -> { clearSelection(); (parent as? TerminalView)?.paste(); true }
                MENU_SELECT_ALL -> {
                    val current = frame
                    if (current != null && terminal?.selectAll() == true) {
                        anchorCol = 0; anchorRow = 0
                        extentCol = max(current.cols - 1, 0); extentRow = max(current.rows - 1, 0)
                    }
                    true
                }
                else -> false
            }

            override fun onDestroyActionMode(mode: ActionMode) {
                actionMode = null
                // Closing the toolbar, for example with Back, drops the selection too, except during a drag, where
                // grabHandleAt closes it on purpose.
                if (selectionActive && !dragSelecting) clearSelection()
            }

            override fun onGetContentRect(mode: ActionMode, view: View, outRect: Rect) { outRect.set(selectionBounds()) }
        }, ActionMode.TYPE_FLOATING)
    }

    private fun drawSelectionHandles(canvas: Canvas) {
        if (!selectionActive || !selectionEndpointsValid) return
        val radius = handleRadius()
        handlePaint.color = HANDLE_COLOR
        val stemWidth = max(radius / 4f, 2f)
        fun drawHandle(cx: Float, row: Int) {
            val cornerY = padding + offsetY + (row + 1) * cellHeightPx * scale
            val cy = handleCenterY(row)
            canvas.drawRect(cx - stemWidth / 2f, cornerY, cx + stemWidth / 2f, cy, handlePaint)
            canvas.drawCircle(cx, cy, radius, handlePaint)
        }
        drawHandle(handleCenterX(selectionStartCol, true), selectionStartRow)
        drawHandle(handleCenterX(selectionEndCol, false), selectionEndRow)
    }

    private fun blend(foreground: Int, background: Int, amount: Float): Int {
        val inverse = 1f - amount
        return Color.rgb(
            (Color.red(foreground) * amount + Color.red(background) * inverse).toInt(),
            (Color.green(foreground) * amount + Color.green(background) * inverse).toInt(),
            (Color.blue(foreground) * amount + Color.blue(background) * inverse).toInt(),
        )
    }

    // Two fingers change the font size, so the grid gets more or fewer columns.
    private inner class Pinch : ScaleGestureDetector.SimpleOnScaleGestureListener() {
        override fun onScale(detector: ScaleGestureDetector): Boolean {
            fontSizeSp *= detector.scaleFactor
            return true
        }

        override fun onScaleEnd(detector: ScaleGestureDetector) {
            onFontSizeChanged?.invoke(fontSizeSp)
            onCellMetricsChanged?.invoke()
        }
    }

    private inner class Gestures : GestureDetector.SimpleOnGestureListener() {
        override fun onDown(event: MotionEvent): Boolean {
            scroller.forceFinished(true)
            removeCallbacks(flingRunnable)
            return true
        }

        override fun onSingleTapUp(event: MotionEvent): Boolean {
            if (selectionActive) clearSelection() else { performClick(); onTap?.invoke() }
            return true
        }

        override fun onLongPress(event: MotionEvent) {
            if (!pinch.isInProgress) startWordSelection(event.x, event.y)
        }

        override fun onScroll(first: MotionEvent?, current: MotionEvent, distanceX: Float, distanceY: Float): Boolean {
            scrollBy(distanceY)
            return true
        }

        override fun onFling(first: MotionEvent?, current: MotionEvent, velocityX: Float, velocityY: Float): Boolean {
            flingLastY = 0
            scroller.fling(0, 0, 0, velocityY.toInt(), 0, 0, Int.MIN_VALUE / 2, Int.MAX_VALUE / 2)
            postOnAnimation(flingRunnable)
            return true
        }
    }
}
