package io.github.dcostap.anvil

import android.util.Log
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder

// The native Terminal client (`cpp/terminal_client.c`): a Ghostty model that reads the host's records and queues
// the records that go back. Each handle has its own lock, so any thread can call it.
object TerminalNative {
    const val CHANGED = 1
    const val EXITED = 2
    const val INVALID = 4

    // Ghostty's keys (`ghostty/vt/key/event.h`) and modifiers.
    const val KEY_A = 20
    const val KEY_DIGIT_0 = 6
    const val KEY_BACKSPACE = 53
    const val KEY_ENTER = 58
    const val KEY_SPACE = 63
    const val KEY_TAB = 64
    const val KEY_DELETE = 68
    const val KEY_END = 69
    const val KEY_HOME = 71
    const val KEY_PAGE_DOWN = 73
    const val KEY_PAGE_UP = 74
    const val KEY_DOWN = 75
    const val KEY_LEFT = 76
    const val KEY_RIGHT = 77
    const val KEY_UP = 78
    const val KEY_ESCAPE = 120
    const val KEY_F1 = 121
    const val SHIFT = 1
    const val CTRL = 2
    const val ALT = 4

    init {
        System.loadLibrary("anvil_companion")
    }

    @JvmStatic external fun create(): Long
    @JvmStatic external fun destroy(handle: Long)
    @JvmStatic external fun reset(handle: Long, cols: Int, rows: Int, cellWidth: Int, cellHeight: Int)
    @JvmStatic external fun feed(handle: Long, records: ByteArray): Int
    @JvmStatic external fun outgoing(handle: Long): ByteArray?
    @JvmStatic external fun dropped(handle: Long)
    @JvmStatic external fun input(handle: Long, bytes: ByteArray): Boolean
    @JvmStatic external fun key(handle: Long, key: Int, mods: Int, text: String?): Boolean
    @JvmStatic external fun paste(handle: Long, bytes: ByteArray): Boolean
    @JvmStatic external fun resize(handle: Long, cols: Int, rows: Int, cellWidth: Int, cellHeight: Int)
    @JvmStatic external fun take(handle: Long): Boolean
    @JvmStatic external fun status(handle: Long): IntArray
    @JvmStatic external fun controller(handle: Long): ByteArray?
    @JvmStatic external fun scroll(handle: Long, rows: Int)
    @JvmStatic external fun selectWord(handle: Long, col: Int, row: Int): Boolean
    @JvmStatic external fun extendSelection(handle: Long, anchorCol: Int, anchorRow: Int, col: Int, row: Int)
    @JvmStatic external fun selectAll(handle: Long): Boolean
    @JvmStatic external fun clearSelection(handle: Long)
    @JvmStatic external fun selectionText(handle: Long): ByteArray?
    @JvmStatic external fun text(handle: Long): ByteArray?
    @JvmStatic external fun frame(handle: Long): ByteArray?
}

// One render of the visible screen, from `TerminalNative.frame`. Colours are ARGB.
class TerminalFrame(
    val cols: Int, val rows: Int, val cursorX: Int, val cursorY: Int, val cursorVisible: Boolean, val cursorStyle: Int,
    val cursorBlinking: Boolean, val scrolled: Boolean, val foreground: Int, val background: Int, val cursorColor: Int,
    val cellForegrounds: IntArray, val cellBackgrounds: IntArray, val cellFlags: IntArray, val cellText: Array<String>,
) {
    companion object {
        const val BOLD = 1 shl 0
        const val ITALIC = 1 shl 1
        const val INVISIBLE = 1 shl 4
        const val STRIKETHROUGH = 1 shl 5
        const val OVERLINE = 1 shl 6
        const val UNDERLINE = 1 shl 7
        const val SELECTED = 1 shl 8
        private const val MAGIC = 0x31545641

        fun decode(bytes: ByteArray): TerminalFrame? {
            val buffer = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            if (bytes.size < 28 || buffer.int != MAGIC) return null
            val cols = buffer.short.toInt() and 0xFFFF
            val rows = buffer.short.toInt() and 0xFFFF
            val cursorX = buffer.short.toInt() and 0xFFFF
            val cursorY = buffer.short.toInt() and 0xFFFF
            val cursorVisible = buffer.get().toInt() != 0
            val cursorStyle = buffer.get().toInt() and 0xFF
            val blinking = buffer.get().toInt() != 0
            val scrolled = buffer.get().toInt() != 0
            val foreground = buffer.int
            val background = buffer.int
            val cursorColor = buffer.int
            val count = cols * rows
            val foregrounds = IntArray(count)
            val backgrounds = IntArray(count)
            val flags = IntArray(count)
            val text = Array(count) { "" }
            for (index in 0 until count) {
                if (buffer.remaining() < 12) return null
                foregrounds[index] = buffer.int
                backgrounds[index] = buffer.int
                flags[index] = buffer.short.toInt() and 0xFFFF
                val length = buffer.short.toInt() and 0xFFFF
                if (buffer.remaining() < length) return null
                if (length > 0) {
                    text[index] = String(bytes, buffer.position(), length, Charsets.UTF_8)
                    buffer.position(buffer.position() + length)
                }
            }
            return TerminalFrame(cols, rows, cursorX, cursorY, cursorVisible, cursorStyle, blinking, scrolled, foreground,
                background, cursorColor, foregrounds, backgrounds, flags, text)
        }
    }
}

// What the screen of a remote Terminal shows above the session.
sealed interface TerminalPhase {
    data object Connecting : TerminalPhase
    data object Live : TerminalPhase
    data object Reconnecting : TerminalPhase
    data class Ended(val message: String) : TerminalPhase
}

// One Terminal Session of a Machine on this phone. `run` attaches through `terminal.attach`, or starts a shell in
// `project` with `terminal.start` when `id` is null, then reads its records until the screen closes. A lost
// connection attaches again with a new snapshot. The phone is a Viewer until it types or takes control, unless the
// session has no Controller.
class RemoteTerminal(private val link: MachineLink, private val project: String, id: String?) {
    // The native client lives while `run` runs. All calls run on the main thread, except `feed` during a read,
    // which the native lock orders.
    private var handle = 0L
    private var closed = false
    private val live get() = !closed && handle != 0L
    var id by mutableStateOf(id)
        private set
    var phase by mutableStateOf<TerminalPhase>(TerminalPhase.Connecting)
        private set
    var viewer by mutableStateOf(true)
        private set
    var controller by mutableStateOf("")
        private set
    var others by mutableStateOf(0)
        private set
    // Called on the main thread with each new screen.
    var onFrame: ((TerminalFrame) -> Unit)? = null

    private var linkId: String? = null
    private val writes = Mutex()
    private var scope: CoroutineScope? = null
    // The size that fits the screen. The first attach waits for it.
    private var size = intArrayOf(80, 24, 10, 20)
    private val sized = CompletableDeferred<Unit>()

    suspend fun run() {
        handle = TerminalNative.create()
        if (handle == 0L) { phase = TerminalPhase.Ended("The phone has no memory for the Terminal"); return }
        TerminalNative.resize(handle, size[0], size[1], size[2], size[3])
        try {
            coroutineScope {
                scope = this
                sized.await()
                loop()
            }
        } finally {
            closed = true
            scope = null
            val attached = linkId
            linkId = null
            withContext(NonCancellable) {
                if (attached != null) detach(attached)
                TerminalNative.destroy(handle)
                handle = 0L
            }
        }
    }

    // Ends a link on the Machine, so it stops counting as a Client of the session.
    private suspend fun detach(current: String) {
        withTimeoutOrNull(3000) {
            try { link.request("terminal.detach", JSONObject().put("link", current)) } catch (_: MachineError) {}
        }
    }

    private suspend fun loop() {
        var attached = false
        while (true) {
            if (link.state != LinkState.Online) {
                phase = if (attached) TerminalPhase.Reconnecting else TerminalPhase.Connecting
                snapshotFlow { link.state }.first { it == LinkState.Online }
            }
            val (cols, rows, cellWidth, cellHeight) = size
            val params = JSONObject().put("cols", cols).put("rows", rows).put("cell_width", cellWidth).put("cell_height", cellHeight)
            val starting = id == null
            val result = try {
                if (starting) link.request("terminal.start", params.put("project", project).put("cwd", project).put("shell", "")
                    .put("scrollback_lines", 10000))
                else link.request("terminal.attach", params.put("id", id))
            } catch (e: MachineError) {
                when (e.code) {
                    "offline", "disconnected" -> { delay(250); continue }
                    "not_found" -> { phase = TerminalPhase.Ended("The Terminal Session has ended"); return }
                    else -> { phase = TerminalPhase.Ended(e.message ?: "The Terminal did not open"); return }
                }
            }
            id = result.optString("session_id").ifEmpty { id }
            val current = result.getString("link")
            TerminalNative.reset(handle, size[0], size[1], size[2], size[3])
            linkId = current
            attached = true
            phase = TerminalPhase.Live
            if (!read(current)) return
            linkId = null
            detach(current)
            delay(250)
        }
    }

    // Reads the link until it ends. Returns false when the session ended, true to attach again.
    private suspend fun read(current: String): Boolean {
        while (true) {
            val reply = try {
                link.call("terminal.read", JSONObject().put("link", current))
            } catch (e: MachineError) {
                return true
            }
            if (reply.result.optBoolean("done")) return true
            val flags = withContext(Dispatchers.Default) { TerminalNative.feed(handle, reply.bytes) }
            if (closed) return false
            flush()
            // The frame comes from the main thread, so it is never older than one that a scroll showed.
            refresh()
            if (flags and TerminalNative.EXITED != 0) {
                phase = TerminalPhase.Ended("The shell has exited")
                return false
            }
            // The desktop also stops at records that it cannot read; attaching again would get the same records.
            if (flags and TerminalNative.INVALID != 0) {
                Log.d("AnvilMachine", "Terminal $id sent records that the phone cannot read")
                phase = TerminalPhase.Ended("This phone cannot read the Terminal's output")
                return false
            }
        }
    }

    private fun show(frame: TerminalFrame?) {
        val status = TerminalNative.status(handle)
        viewer = status[1] != 0
        others = maxOf(0, status[2] - 1)
        if (viewer) controller = TerminalNative.controller(handle)?.toString(Charsets.UTF_8).orEmpty()
        frame?.let { onFrame?.invoke(it) }
    }

    // Shows the current screen after a local change, such as a scroll or a selection.
    fun refresh() {
        if (!live) return
        show(TerminalNative.frame(handle)?.let(TerminalFrame::decode))
    }

    // Sends the queued records in order. The Machine refuses a write while the program reads slowly; it goes again.
    private fun flush() {
        val scope = scope ?: return
        scope.launch {
            writes.withLock {
                if (!live) return@withLock
                // Records wait in the client until a link exists.
                val current = linkId ?: return@withLock
                val bytes = TerminalNative.outgoing(handle)
                if (bytes == null || bytes.isEmpty()) return@withLock
                for (attempt in 1..20) {
                    try {
                        link.call("terminal.write", JSONObject().put("link", current), bytes)
                        return@withLock
                    } catch (e: MachineError) {
                        if (e.code != "busy") break
                        delay(100)
                    }
                }
                if (live) TerminalNative.dropped(handle)
            }
        }
    }

    private fun after(sent: Boolean) {
        if (!sent || !live) return
        flush()
        refresh()
    }

    fun type(text: String) { if (live && text.isNotEmpty()) after(TerminalNative.input(handle, text.toByteArray())) }
    fun key(key: Int, mods: Int = 0, text: String? = null) { if (live) after(TerminalNative.key(handle, key, mods, text)) }
    fun paste(text: String) { if (live && text.isNotEmpty()) after(TerminalNative.paste(handle, text.toByteArray())) }
    fun take() { if (live) after(TerminalNative.take(handle)) }

    fun resize(cols: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        if (closed) return
        size = intArrayOf(cols, rows, cellWidth, cellHeight)
        sized.complete(Unit)
        if (!live) return
        TerminalNative.resize(handle, cols, rows, cellWidth, cellHeight)
        flush()
        refresh()
    }

    fun scroll(rows: Int) { if (live) { TerminalNative.scroll(handle, rows); refresh() } }
    fun selectWord(col: Int, row: Int) = live && TerminalNative.selectWord(handle, col, row).also { refresh() }
    fun extendSelection(anchorCol: Int, anchorRow: Int, col: Int, row: Int) {
        if (live) { TerminalNative.extendSelection(handle, anchorCol, anchorRow, col, row); refresh() }
    }
    fun selectAll() = live && TerminalNative.selectAll(handle).also { refresh() }
    fun clearSelection() { if (live) { TerminalNative.clearSelection(handle); refresh() } }
    fun selectionText(): String? = if (!live) null else TerminalNative.selectionText(handle)?.toString(Charsets.UTF_8)
    // The screen and its scrollback as text, for tests.
    fun text(): String = if (!live) "" else TerminalNative.text(handle)?.toString(Charsets.UTF_8).orEmpty()
}
