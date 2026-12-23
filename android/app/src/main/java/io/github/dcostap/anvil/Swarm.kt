package io.github.dcostap.anvil

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.SystemClock
import android.util.Log
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.snapshots.Snapshot
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

private const val QUIET = 4000L
// While the app does not show, only the Followed Sessions use the connection, so a ping each minute is enough.
private const val HIDDEN_QUIET = 60_000L

sealed interface LinkState {
    data object Connecting : LinkState
    data object Online : LinkState
    // `reason` is null when the network cannot reach the Machine, and the Machine's answer when it refused this phone.
    data class Offline(val reason: String?) : LinkState
}

/// A message that the user sent from this phone, until Pi's transcript shows it. `created` is in Unix seconds. `paths`
// has the Machine's copy of each attachment that went out, by attachment ID, so a retry does not send it again. A
// `command` names one of Pi's commands. Pi runs it, so it goes when Pi accepts it. `posted` is true once `chat.send`
// started, so Pi can have the message.
data class Outgoing(val id: String, val project: String, val text: String, val created: Long, val state: Delivery,
    val error: String? = null, val attachments: List<Attachment> = emptyList(), val paths: Map<String, String> = emptyMap(),
    val command: Boolean = false, val posted: Boolean = false) {
    // The text that Pi gets: the message, then the path of each attachment on its own line.
    val sent: String get() = (listOf(text) + attachments.mapNotNull { paths[it.id] }).filter { it.isNotBlank() }.joinToString("\n\n")
}

enum class Delivery {
    // The Machine is not connected. The message goes out when it connects.
    Waiting,
    Sending,
    // Pi accepted the message. Its transcript does not show it yet.
    Sent,
    // The Machine refused the message, with `error`.
    Failed,
    // The connection ended before the answer, so Pi can have the message.
    Unconfirmed,
}

// The connection to one paired Machine. While started, it connects again after each disconnect, with a growing
// delay up to 5 seconds, as the desktop Client does.
// A conversation as the phone loaded it. It stays when the user leaves the conversation, so a return shows it at once
// and reads only what is new.
class ChatState {
    var instance by mutableStateOf("")
    val messages = mutableStateListOf<JSONObject>()
    var loaded by mutableStateOf(false)
    var partial by mutableStateOf("")
    var working by mutableStateOf(false)
    var older by mutableStateOf("")
    // Pi's context use from the newest page. A compaction that fails after the first page shows its reason once.
    var piContext by mutableStateOf<PiContext?>(null)
    var failureSeen by mutableStateOf<Long?>(null)
    var setup by mutableStateOf<PiSetup?>(null)
    val list = LazyListState()
}

// `snapshot` keeps the last list of Projects between app starts. `problem` names a reason, such as Tailscale being off,
// why the phone cannot reach a host now, so the link says it at once and does not wait for a timeout.
// `visible` tells whether the app shows. While it does not, home's list stops and a quiet connection pings less often.
class MachineLink(
    val record: MachineRecord, private val scope: CoroutineScope, private val snapshot: java.io.File? = null,
    private val problem: (String) -> String? = { null }, private val visible: () -> Boolean = { true },
    private val drafts: DraftFiles? = null, private val online: suspend (MachineLink) -> Unit,
) {
    var state by mutableStateOf<LinkState>(LinkState.Connecting)
        private set
    // The last listing of each folder that the user opened, so a folder shows at once and offline.
    val folders = HashMap<String, List<FileEntry>>()
    // The file links of recent texts, by Project and text, so a conversation does not ask again while it scrolls.
    val located = object : LinkedHashMap<String, List<FileLink>>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, List<FileLink>>) = size > 256
    }
    // The last list of Projects, so that home shows it at once, also after a restart and while offline. Null until
    // the first list.
    var projects by mutableStateOf(try {
        snapshot?.takeIf { it.exists() }?.let { projectsOf(JSONArray(it.readText())) }
    } catch (_: Exception) { null })
    private var saved = ""
    // Completes to end the wait before the next connection attempt, for example when the network changes.
    private var wake = CompletableDeferred<Unit>()
    private val chats = HashMap<String, ChatState>()

    // The loaded conversation of a Terminal Session. It stays while the app runs.
    fun chat(terminal: String): ChatState = chats.getOrPut(terminal) { ChatState() }

    var reviving by mutableStateOf<String?>(null)
        private set

    // The desktop knows whether this shell will resume Pi, even when the last record had no Agent Status.
    suspend fun revive(project: Project, terminal: Terminal): Terminal {
        reviving = terminal.id
        try {
            val result = request("terminal.revive", JSONObject().put("project", project.path).put("terminal", terminal.id))
            check(result.getString("terminal") == terminal.id) { "The Machine returned a different Terminal Session" }
            val pi = result.getBoolean("pi")
            // Read the new Pi instance before sending. Drafts stay with the Terminal ID.
            chats.remove(terminal.id)
            return terminal.copy(deferred = false, isPi = pi, starting = pi)
        } finally { reviving = null }
    }

    // The problem of the last Project list, or null. A lost connection is no problem here: the link connects again.
    var listError by mutableStateOf<String?>(null)
        private set
    private var watchers = 0
    private var watching: Job? = null
    // The Machine sends no change events for Terminal Sessions, so the list repeats every 2 seconds while a screen
    // shows it, as the desktop does. All screens that show it share one loop, so two lists never race.
    fun watch() {
        if (watchers++ > 0) return
        watching = scope.launch {
            while (true) {
                if (state != LinkState.Online || !visible()) {
                    listError = null
                    snapshotFlow { state == LinkState.Online && visible() }.first { it }
                }
                try {
                    projects = overview()
                    listError = null
                } catch (e: MachineError) {
                    if (e.code != "offline" && e.code != "disconnected") listError = e.message
                } catch (e: org.json.JSONException) {
                    listError = "The Machine sent an invalid Project list"
                }
                withTimeoutOrNull(2000) { snapshotFlow { state }.drop(1).first() }
            }
        }
    }
    fun unwatch() {
        if (--watchers > 0) return
        watching?.cancel()
        watching = null
    }

    // When each session last started to work, in seconds. Sessions sort by it, so sessions that work at the same
    // time keep their places while each one writes, and a session moves up only when it starts a new turn.
    private val starts = HashMap<String, Long>()
    private val busy = HashSet<String>()
    private fun noteWork(projects: List<Project>) {
        val now = System.currentTimeMillis() / 1000
        for (terminal in projects.flatMap { it.terminals }) {
            when {
                !terminal.working -> busy.remove(terminal.id)
                // A session that already works when the phone first sees it keeps the time that it showed then.
                busy.add(terminal.id) -> starts[terminal.id] = if (terminal.id in seenWork) now else terminal.activity
            }
            seenWork.add(terminal.id)
        }
    }
    private val seenWork = HashSet<String>()

    // Folds that this phone sent to the desktop Sidebar, by Project path, until a list shows them.
    val folding = mutableStateMapOf<String, Boolean>()
    suspend fun fold(project: Project, collapsed: Boolean) {
        folding[project.path] = collapsed
        try {
            request("projects.fold", JSONObject().put("project", project.path).put("collapsed", collapsed))
        } catch (e: Exception) {
            folding.remove(project.path)
            throw e
        }
    }
    fun rank(terminal: Terminal): Long = starts[terminal.id] ?: terminal.activity
    fun rank(project: Project): Long = project.terminals.maxOfOrNull(::rank) ?: project.activity
    // The sessions of a Project, the most recently started first. The ID breaks ties, so the Machine's order does not.
    fun ordered(terminals: List<Terminal>) = terminals.sortedWith(compareByDescending<Terminal> { rank(it) }.thenBy { it.id })
    // The methods that the Machine named in its last `hello`.
    var features: Set<String> = emptySet()
        private set
    // The draft and its attachments belong to a Terminal Session, so they stay when Pi starts a new conversation
    // there. Sent messages belong to one Pi conversation: a Terminal Session ID and a Pi instance. While Pi starts, the
    // instance is empty: the user can send, and `adopt` gives the messages to the instance when Pi reports it.
    // Each draft is the composer's own text field state, so a share, a send and the keyboard all edit one text.
    private val fields = HashMap<String, TextFieldState>()
    // Counts new fields, so the draft saver sees them. Composition creates fields, so the count changes after it.
    private var fieldCount by mutableIntStateOf(0)
    private val staged = mutableStateMapOf<String, List<Attachment>>()
    private val outboxes = mutableStateMapOf<Pair<String, String>, List<Outgoing>>()

    fun field(terminal: String): TextFieldState = fields.getOrPut(terminal) {
        scope.launch(Dispatchers.Main) { fieldCount++ }
        TextFieldState()
    }

    fun draft(terminal: String) = fields[terminal]?.text?.toString().orEmpty()

    fun edit(terminal: String, text: String) = field(terminal).setTextAndPlaceCursorAtEnd(text)

    fun attachments(terminal: String) = staged[terminal].orEmpty()

    fun attach(terminal: String, attachment: Attachment) {
        staged[terminal] = attachments(terminal) + attachment
    }

    var transcribing by mutableStateOf<String?>(null)
        private set
    private var transcriptionToken: String? = null

    fun cancelTranscription() {
        val token = transcriptionToken ?: return
        transcriptionToken = null
        cancelAudio(token)
    }

    fun cancelAudio(token: String) {
        if ("audio.cancel" in features) scope.launch {
            try { request("audio.cancel", JSONObject().put("token", token)) }
            catch (_: MachineError) { /* A disconnect also cancels the worker. */ }
        }
    }

    // Keep the job with the draft, not the current screen. Never submit the result to Pi.
    fun transcribe(swarm: Swarm, terminal: String, file: Attachment, failed: (String) -> Unit) {
        if (transcribing != null) return
        val token = UUID.randomUUID().toString()
        transcriptionToken = token
        transcribing = file.id
        scope.launch {
            swarm.hold(this@MachineLink)
            try {
                val bytes = withContext(Dispatchers.IO) { file.readBytes() }
                if (transcriptionToken == null) return@launch
                val text = call("audio.transcribe", JSONObject().put("token", token), bytes).bytes.decodeToString().trim()
                if (transcriptionToken == null) return@launch
                if (text.isEmpty()) throw AttachmentError("No speech detected")
                if (attachments(terminal).none { it.id == file.id }) return@launch
                transcriptionToken = null
                edit(terminal, listOf(draft(terminal), text).filter { it.isNotBlank() }.joinToString("\n\n"))
                replace(terminal, file.id, null)
                if (!swarm.foreground) flushDrafts()
            } catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (e: Exception) { if (transcriptionToken != null) failed(e.message ?: "Cannot transcribe the recording") }
            finally {
                transcriptionToken = null
                transcribing = null
                swarm.release(this@MachineLink)
            }
        }
    }

    // Puts messages that did not reach Pi back in the composer, before the draft, with their attachments.
    private fun giveBack(terminal: String, text: String, files: List<Attachment>) {
        if (text.isNotEmpty()) edit(terminal, listOf(text, draft(terminal)).filter { it.isNotEmpty() }.joinToString("\n\n"))
        if (files.isNotEmpty()) staged[terminal] = files + attachments(terminal)
    }
    private fun giveBack(terminal: String, messages: List<Outgoing>) =
        giveBack(terminal, messages.map { it.text }.filter { it.isNotEmpty() }.joinToString("\n\n"), messages.flatMap { it.attachments })

    // Gives the waiting messages of a starting Pi to its conversation `instance`. Messages for another conversation of
    // the Terminal cannot reach Pi now: those that Pi did not accept go back in the composer.
    suspend fun adopt(terminal: String, instance: String) {
        awaitDrafts()
        for (key in outboxes.keys.filter { it.first == terminal && it.second != instance && it.second.isNotEmpty() })
            giveBack(terminal, outboxes.remove(key).orEmpty().filter { it.state != Delivery.Sent })
        val waiting = outboxes.remove(terminal to "") ?: return
        outboxes[terminal to instance] = outbox(terminal to instance) + waiting
        pump(terminal to instance)
    }

    // Puts `attachment` in place of the attachment with its ID, such as after an edit, or removes it without one.
    fun replace(terminal: String, id: String, attachment: Attachment?) {
        if (transcribing == id) cancelTranscription()
        val next = attachments(terminal).mapNotNull { if (it.id == id) attachment else it }
        if (next.isEmpty()) staged.remove(terminal) else staged[terminal] = next
    }

    // Merge saved drafts with edits made during startup before any save or transcript check.
    private val saving = Mutex()
    private var closed = false
    private val recovery = drafts?.let { store ->
        scope.async {
            val listed = projects?.flatMap { project -> project.terminals.map { it.id } }?.toSet()
            val loaded = withContext(Dispatchers.IO) { store.load { terminal -> listed != null && terminal !in listed } }
            for ((terminal, draft) in loaded) {
                val restored = draft.restore()
                giveBack(terminal, restored.text, restored.attachments)
                for ((instance, messages) in restored.unconfirmed.groupBy({ it.instance }, { it.message }))
                    outboxes[terminal to instance] = messages + outbox(terminal to instance)
            }
        }
    }
    suspend fun awaitDrafts() { recovery?.await() }

    private val keeping = recovery?.let {
        scope.launch {
            awaitDrafts()
            snapshotFlow { draftsNow() }.collect { delay(250); flushDrafts() }
        }
    }

    // The complete drafts of this Machine. Messages that Pi accepted need no copy.
    private fun draftsNow(): Map<String, Draft> {
        fieldCount
        val terminals = fields.keys + staged.keys + outboxes.keys.map { it.first }
        return terminals.associateWith { terminal ->
            Draft(draft(terminal), attachments(terminal), outboxes.entries.filter { it.key.first == terminal }
                .flatMap { (key, list) -> list.filter { it.state != Delivery.Sent }.map { Queued(key.second, it) } })
        }.filterValues { !it.empty }
    }

    // A save that starts finishes, also when a newer change comes during it.
    suspend fun flushDrafts() = saveDrafts(closing = false)

    private suspend fun saveDrafts(closing: Boolean): Boolean = withContext(NonCancellable) {
        awaitDrafts()
        saving.withLock {
            if (closed) return@withLock false
            try {
                do {
                    val state = draftsNow()
                    withContext(Dispatchers.IO) { drafts?.save(state) }
                } while (closing && state != draftsNow())
                closed = closing
                true
            }
            catch (e: Exception) { Log.e("AnvilDrafts", "Cannot save the drafts", e); false }
        }
    }

    // Saves the drafts and stops saving them, for a link that another link replaces.
    suspend fun close() {
        check(saveDrafts(closing = true)) { "Cannot save the drafts" }
        keeping?.cancelAndJoin()
    }

    fun outbox(key: Pair<String, String>) = outboxes[key].orEmpty()

    private fun update(key: Pair<String, String>, id: String, change: (Outgoing) -> Outgoing?) {
        val list = outboxes[key] ?: return
        val next = list.mapNotNull { if (it.id == id) change(it) else it }
        if (next.isEmpty()) outboxes.remove(key) else outboxes[key] = next
    }

    // Sends the draft and its attachments. The message shows at once, and goes out when the Machine is connected.
    fun send(project: String, key: Pair<String, String>, command: Boolean = false) {
        val text = draft(key.first).trim()
        val files = attachments(key.first)
        if (text.isEmpty() && files.isEmpty()) return
        fields[key.first]?.clearText()
        staged.remove(key.first)
        val message = Outgoing(UUID.randomUUID().toString(), project, text, System.currentTimeMillis() / 1000, Delivery.Waiting,
            attachments = files, command = command && files.isEmpty())
        outboxes[key] = outbox(key) + message
        pump(key)
    }

    fun retry(key: Pair<String, String>, id: String) {
        update(key, id) { it.copy(state = Delivery.Waiting, error = null) }
        pump(key)
    }

    // Puts a message that did not go out back in the composer, with its attachments.
    fun takeBack(key: Pair<String, String>, id: String) {
        val message = outbox(key).firstOrNull { it.id == id } ?: return
        update(key, id) { null }
        giveBack(key.first, listOf(message))
    }

    // Sends the waiting messages of a conversation one at a time, in order, so a message that uploads files does not
    // let a later one reach Pi first. A starting Pi first needs its conversation.
    private val pumping = HashSet<Pair<String, String>>()
    private fun pump(key: Pair<String, String>) {
        if (key.second.isEmpty()) { outbox(key).firstOrNull()?.let { resolve(key.first, it.project) }; return }
        if (state != LinkState.Online || !pumping.add(key)) return
        scope.launch {
            try {
                while (state == LinkState.Online) {
                    val next = outbox(key).firstOrNull { it.state == Delivery.Waiting } ?: break
                    if (!deliver(key, next.id)) break
                }
            } finally {
                pumping.remove(key)
            }
        }
    }

    private suspend fun upload(file: Attachment): String {
        val bytes = withContext(Dispatchers.IO) { file.readBytes() }
        val audio = file.audio && "audio.input" in features
        if (audio && bytes.size > 15 * 1024 * 1024) throw MachineError("too_large", "Audio must not exceed 15 MiB")
        val params = JSONObject().put("name", file.name)
        if (audio && "audio.attach" in features && (file.name.endsWith(".m4a", true) || file.name.endsWith(".ogg", true))) {
            try {
                val path = call("audio.attach", params, bytes).result.getString("path")
                return "@\"$path\""
            } catch (e: MachineError) {
                // Pi can use the original recording. Never retry a lost reply or an access error.
                if (e.code != "busy" && e.code != "audio_failed") throw e
            }
        }
        val path = call("files.put_temp", params, bytes).result.getString("path")
        return if (audio) "@\"$path\"" else path
    }

    // Returns false when the message waits again, because the Machine is not connected.
    private suspend fun deliver(key: Pair<String, String>, id: String): Boolean {
        update(key, id) { it.copy(state = Delivery.Sending) }
        val (next, error) = try {
            // Each attachment goes to the Machine's temporary folder first, once.
            for (file in outbox(key).firstOrNull { it.id == id }?.attachments.orEmpty()) {
                if (outbox(key).firstOrNull { it.id == id }?.paths?.containsKey(file.id) != false) continue
                val ref = upload(file)
                update(key, id) { it.copy(paths = it.paths + (file.id to ref)) }
            }
            val message = outbox(key).firstOrNull { it.id == id } ?: return true
            update(key, id) { it.copy(posted = true) }
            if (!flushDrafts()) throw MachineError("storage", "Cannot save the message on this phone")
            if (closed || outbox(key).none { it.id == id }) return true
            val recipient = JSONObject().put("terminal", key.first).put("instance", key.second)
            request("chat.send", JSONObject().put("project", message.project).put("recipient", recipient).put("text", message.sent))
            Delivery.Sent to null
        } catch (e: MachineError) {
            when (e.code) {
                "offline" -> Delivery.Waiting to null
                "disconnected" -> Delivery.Unconfirmed to null
                "forbidden" -> Delivery.Failed to "This phone has View access"
                "unknown_method" -> Delivery.Failed to "Update Anvil on the Machine to send files"
                else -> Delivery.Failed to e.message
            }
        } catch (e: java.io.IOException) {
            Delivery.Failed to "Cannot read the attachment"
        } catch (e: org.json.JSONException) {
            Delivery.Failed to "The Machine sent an invalid reply"
        }
        update(key, id) {
            if (it.state != Delivery.Sending) it else if (next == Delivery.Sent && it.command) null else it.copy(state = next, error = error)
        }
        return next != Delivery.Waiting
    }

    // Asks the Machine for the conversation of a starting Pi while messages wait for it, also after the user left the
    // conversation.
    private val resolving = HashSet<String>()
    private fun resolve(terminal: String, project: String) {
        if (!resolving.add(terminal)) return
        scope.launch {
            try {
                while (outbox(terminal to "").isNotEmpty()) {
                    if (state == LinkState.Online) try {
                        val args = JSONObject().put("project", project).put("terminal", terminal).put("include_activity", false)
                        val instance = JSONObject(call("agent_read", args).bytes.toString(Charsets.UTF_8)).optString("instance")
                        if (instance.isNotEmpty()) { adopt(terminal, instance); break }
                    } catch (e: MachineError) {
                    } catch (e: org.json.JSONException) {
                    }
                    delay(1500)
                }
            } finally {
                resolving.remove(terminal)
            }
        }
    }

    // Pi's transcript shows these user messages, written at these Unix times. Each one ends one sent message with the
    // same text. A message written long before the send is an older message with the same text.
    fun seen(key: Pair<String, String>, messages: List<Pair<String, Long>>) {
        for ((text, time) in messages) {
            val shown = comparable(text)
            val match = outbox(key).firstOrNull { message ->
                val sent = comparable(message.sent)
                message.posted && message.state != Delivery.Failed && time >= message.created - 120 &&
                    (sent == shown || shown.length > 1000 && sent.startsWith(shown.take(1000)))
            } ?: continue
            update(key, match.id) { null }
        }
    }

    // Interrupts the conversation that Pi runs now. Without `instance`, it reads the current one first.
    suspend fun interrupt(project: String, terminal: String, instance: String? = null) {
        val target = JSONObject().put("project", project).put("terminal", terminal)
        val current = instance ?: JSONObject(call("agent_read", JSONObject(target.toString()).put("include_activity", false))
            .bytes.toString(Charsets.UTF_8)).getString("instance")
        call("agent_interrupt", target.put("instance", current).put("request_id", UUID.randomUUID().toString()))
    }

    // "full" when this phone can write files, from the last `hello`.
    var level by mutableStateOf("view")
        private set

    // The separator of the Machine's paths.
    var separator = "\\"
        private set
    private var connection: MachineConnection? = null
    private var job: Job? = null

    fun start() {
        if (job?.isActive == true) return
        job = scope.launch { run() }
    }

    fun stop() {
        job?.cancel()
        job = null
        connection?.close()
        connection = null
        state = LinkState.Connecting
    }

    private suspend fun run() {
        var wait = 250L
        val routes = record.routes
        var index = 0
        while (true) {
            try {
                val route = routes[index]
                problem(route.host)?.let { throw MachineError("unreachable", it) }
                val (opened, hello) = MachineConnection.open(route.host, route.port, record.credentials(), record.pin)
                val list = hello.optJSONArray("features")
                features = (0 until (list?.length() ?: 0)).map { list!!.getString(it) }.toSet()
                level = hello.optString("level", "view")
                separator = if (hello.optString("os") == "Windows") "\\" else "/"
                connection = opened
                state = LinkState.Online
                wait = 250L
                scope.launch { online(this@MachineLink) }
                for (key in outboxes.keys.toList()) pump(key)
                val watchdog = scope.launch { watch(opened) }
                opened.closed.await()
                watchdog.cancel()
                state = LinkState.Connecting
            } catch (e: MachineError) {
                index = (index + 1) % routes.size
                state = LinkState.Offline(if (e.code == "offline") null else e.message ?: e.code)
            } catch (e: org.json.JSONException) {
                state = LinkState.Offline("The Machine sent an invalid reply")
            }
            connection = null
            withTimeoutOrNull(wait) { wake.await() }
            wake = CompletableDeferred()
            wait = minOf(wait * 2, 5000L)
        }
    }

    // The network can drop a connection without a close, for example while Android froze the app. Such a connection
    // never answers. A ping on a quiet connection finds it, and the link connects again.
    // A write that moved no bytes in that time also ends the connection.
    private suspend fun watch(opened: MachineConnection) {
        while (true) {
            delay(QUIET)
            if (SystemClock.elapsedRealtime() - maxOf(opened.heard, opened.wrote) < (if (visible()) QUIET else HIDDEN_QUIET)) continue
            if (opened.writing || !alive(opened, QUIET)) { opened.close(); return }
        }
    }

    // Any answer counts, so a Machine without `ping` answers too. The ping can wait behind a long write, which the
    // timeout cannot stop, so it runs apart from this wait. A write that still moves also counts.
    private suspend fun alive(opened: MachineConnection, timeout: Long): Boolean {
        val answer = scope.async {
            try { opened.request("ping"); true } catch (e: MachineError) { e.code != "offline" && e.code != "disconnected" }
        }
        return withTimeoutOrNull(timeout) { answer.await() } ?: (SystemClock.elapsedRealtime() - opened.wrote < timeout)
    }

    // A changed network can reach the Machine now. A link that waits connects again at once.
    fun retry() { wake.complete(Unit) }

    // After the app was away, check the connection at once, not at the next ping.
    fun check() {
        val opened = connection ?: return
        scope.launch { if (!alive(opened, 3000)) opened.close() }
    }

    suspend fun request(method: String, params: JSONObject = JSONObject()): JSONObject = call(method, params).result

    suspend fun call(method: String, params: JSONObject = JSONObject(), bytes: ByteArray = ByteArray(0)): MachineReply {
        val open = connection ?: throw MachineError("offline", "The Machine is not connected")
        return open.call(method, params, bytes)
    }

    // The Machine's Projects, each with its Terminal Sessions, newest first. The Machine gives all sessions in
    // one reply. An older Machine needs one `terminal.list` for each Project. A changed list goes to the snapshot.
    suspend fun overview(): List<Project> = coroutineScope {
        val listsTerminals = "terminal.list" in features
        val params = JSONObject().put("sessions", listsTerminals).put("machines", true)
        if ("terminal.revive" in features) params.put("deferred", true)
        val list = request("projects.list", params).optJSONArray("projects") ?: JSONArray()
        val items = (0 until list.length()).map { i ->
            val item = list.getJSONObject(i)
            async {
                if (!item.has("sessions") && listsTerminals) item.put("sessions", terminals(item.getString("path")))
                item
            }
        }.awaitAll()
        val text = JSONArray(items).toString()
        val file = snapshot
        if (text != saved && file != null) {
            saved = text
            withContext(Dispatchers.IO) {
                try {
                    val part = java.io.File(file.path + ".part")
                    part.writeText(text)
                    part.renameTo(file)
                } catch (e: java.io.IOException) { Log.d("AnvilMachine", "Cannot save the Project list: $e") }
            }
        }
        projectsOf(JSONArray(items)).also(::noteWork).also { list ->
            // A fold waits until the desktop's list shows it.
            for ((path, collapsed) in folding.toList()) {
                val listed = list.firstOrNull { it.path == path }
                if (listed == null || listed.collapsed == collapsed) folding.remove(path)
            }
        }
    }

    private suspend fun terminals(project: String): JSONArray? {
        val sessions = try {
            request("terminal.list", JSONObject().put("project", project)).optJSONArray("sessions")
        } catch (e: MachineError) {
            if (e.code == "offline" || e.code == "disconnected") throw e
            Log.d("AnvilMachine", "No Terminal Sessions for $project: ${e.code}")
            null
        }
        return sessions
    }
}

internal fun terminalsOf(list: JSONArray?) = (0 until (list?.length() ?: 0)).map { Terminal.from(list!!.getJSONObject(it)) }

// Projects from `projects.list` items with their `sessions`.
private fun projectsOf(items: JSONArray) = (0 until items.length()).map { i ->
    val item = items.getJSONObject(i)
    Project(item.getString("path"), item.optBoolean("scratch"), terminalsOf(item.optJSONArray("sessions")),
        item.optBoolean("loaded"), item.optLong("activity"), item.optBoolean("collapsed"), item.optString("machine_name"))
}

// Why this phone cannot reach `host` now, or null. A Tailscale name or address needs a VPN, which is Tailscale on
// Android; without one, a connection would only wait for its timeout.
fun Context.networkProblem(host: String): String? {
    val manager = getSystemService(ConnectivityManager::class.java) ?: return null
    if (manager.activeNetwork == null) return "This phone has no network connection"
    val parts = host.split('.')
    val tailscale = host.endsWith(".ts.net", ignoreCase = true) ||
        parts.size == 4 && parts[0] == "100" && (parts[1].toIntOrNull() ?: 0) in 64..127
    @Suppress("DEPRECATION")
    val vpn = manager.allNetworks.any { manager.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true }
    return if (tailscale && !vpn) "Tailscale is off on this phone" else null
}

private const val MACHINE_KEY = "anvil-machine://"

internal fun projectName(path: String) = path.trimEnd('/', '\\').substringAfterLast('/').substringAfterLast('\\')

// `loaded` marks a Project that a desktop Window shows. `activity` is its last activity in Unix seconds, or 0.
// `collapsed` is the desktop Sidebar's fold of the Project.
// A Project can be on another Machine, `machineName`, with only its Terminal Sessions on this one, such as a Pi that
// works on another person's PC. Its `path` is then a key, `anvil-machine://<Machine ID>/<folder>`, and this Machine has
// none of its files.
data class Project(val path: String, val scratch: Boolean, val terminals: List<Terminal>, val loaded: Boolean = false,
    val activity: Long = 0, val collapsed: Boolean = false, val machineName: String = "") {
    val elsewhere: Boolean get() = path.startsWith(MACHINE_KEY)
    // The folder on the Machine that has it.
    val folder: String get() = if (elsewhere) path.removePrefix(MACHINE_KEY).substringAfter('/') else path
    val name: String get() = when {
        scratch -> "Scratch"
        elsewhere -> "${projectName(folder)} @ ${machineName.ifEmpty { "Machine " + path.removePrefix(MACHINE_KEY).take(8) }}"
        else -> projectName(path)
    }

    // The latest activity of the Project or of one of its Terminal Sessions.
    val lastActivity: Long get() = maxOf(activity, terminals.maxOfOrNull { it.activity } ?: 0)
}

// A Terminal Session from its record on the Machine. A deferred session has no running host.
data class Terminal(
    val id: String, val title: String, val busy: Boolean?, val agentState: String, val agentMessage: String,
    val agentStep: String, val agentModel: String, val agentSince: Long, val isPi: Boolean,
    val activity: Long, val commandStarted: Long, val commandFinished: Long, val commandExit: Int,
    val agentName: String = "", val snoozedUntil: Long = 0, val starting: Boolean = false, val deferred: Boolean = false,
) {
    companion object {
        // A session that this phone just started (`starting`). Its record arrives with the next list.
        fun started(id: String) = Terminal(id, "π - Pi", null, "", "", "", "", 0, true, 0, 0, 0, 0, starting = true)

        fun from(item: JSONObject) = Terminal(
            id = item.optString("id"), title = item.optString("title"),
            // The record keeps `busy` as 1 or 0. It has no value while the host has not reported yet.
            busy = when (val busy = item.opt("busy")) { is Boolean -> busy; is Number -> busy.toInt() == 1; else -> null },
            agentState = item.optString("agent_state"), agentMessage = item.optString("agent_message"),
            agentStep = item.optString("agent_step"), agentModel = item.optString("agent_model"),
            agentSince = item.optLong("agent_since"),
            isPi = item.optString("agent_app") == "pi",
            activity = item.optLong("activity"), commandStarted = item.optLong("command_started"),
            commandFinished = item.optLong("command_finished"), commandExit = item.optInt("command_exit"),
            agentName = item.optString("agent_name"), snoozedUntil = item.optLong("snoozed_until"),
            deferred = item.optBoolean("deferred"),
        )
    }
}

// Text and files that another app shared with Anvil, until the user picks a Pi session for them.
class Shared(val text: String, val attachments: List<Attachment>)

// All paired Machines, their open notes and the Followed Sessions, for the whole app process. The connections run
// while the app shows (between `start` and `stop`), and the connections of Machines with Followed Sessions also run
// while it is in the background.
class Swarm private constructor(private val context: Context) {
    private val store = MachineStore(context)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    // Whether the app shows.
    var foreground by mutableStateOf(false)
        private set
    private var stopping: Job? = null
    val notes = Notes(RecoveryStore(context), scope)
    val links = mutableStateListOf<MachineLink>().apply { addAll(store.load().map { link(it) }) }
    var shared by mutableStateOf<Shared?>(null)
    // The Follow key of the conversation that the app shows, and a conversation to show: a Followed Session whose
    // notification the user tapped, or the conversation that just got a recording.
    var viewing by mutableStateOf<String?>(null)
    var opening by mutableStateOf<Follow?>(null)

    // A Machine that comes online gets the recovered text of its notes.
    private fun snapshot(record: MachineRecord) = java.io.File(context.filesDir, "projects-" + record.machine + ".json")
    private fun link(record: MachineRecord) = MachineLink(record, scope, snapshot(record), { context.networkProblem(it) }, { foreground },
        DraftFiles(draftFolder(context, record.machine))) { notes.resume(it) }

    init {
        // Compose sends state changes to `snapshotFlow` only while a window shows. The Followed Sessions also need
        // them in the background.
        val applying = java.util.concurrent.atomic.AtomicBoolean(false)
        val main = android.os.Handler(android.os.Looper.getMainLooper())
        Snapshot.registerGlobalWriteObserver {
            if (applying.compareAndSet(false, true)) main.post { applying.set(false); Snapshot.sendApplyNotifications() }
        }
    }

    companion object {
        @Volatile private var instance: Swarm? = null
        fun of(context: Context): Swarm = instance ?: synchronized(this) {
            instance ?: Swarm(context.applicationContext).also { instance = it }
        }
    }

    // Reads the paired Machines again, as when the app's window starts again after a test changed them.
    private val changingLinks = Mutex()

    private suspend fun retire(link: MachineLink) {
        link.stop()
        link.close()
        links.remove(link)
    }

    fun reload() = scope.launch { changingLinks.withLock { reloadLinks() } }

    private suspend fun reloadLinks() {
        val records = store.load()
        for (link in links.filter { it.record !in records }) try { retire(link) }
        catch (e: IllegalStateException) { Log.e("AnvilDrafts", "Cannot replace the Machine link", e); connect(); return }
        for (record in records) if (links.none { it.record == record }) links.add(link(record))
        links.sortBy { records.indexOf(it.record) }
        connect()
    }

    // Puts a finished recording in the draft of the conversation whose composer started it, as a copy, like a
    // recording that the user attaches from the + menu. That conversation then shows, now or when the app returns.
    fun attachRecording(machine: String, terminal: String, file: java.io.File) = scope.launch {
        val link = links.firstOrNull { it.record.machine == machine } ?: return@launch
        try {
            val attachment = context.attachment(context.audioUri(file))
            link.awaitDrafts()
            link.attach(terminal, attachment)
            val project = link.projects?.firstOrNull { project -> project.terminals.any { it.id == terminal } }
            if (project != null) opening = Follow(machine, project.path, terminal, "Pi", null)
        } catch (e: kotlinx.coroutines.CancellationException) { throw e }
        catch (e: Exception) {
            Log.w("AnvilRecording", "Cannot attach the recording", e)
            android.widget.Toast.makeText(context, "Cannot attach the recording", android.widget.Toast.LENGTH_LONG).show()
        }
    }

    private val followStore = FollowStore(context)
    val follows = mutableStateListOf<Follow>().apply { addAll(followStore.load()) }

    fun followed(machine: String, terminal: String) = follows.any { it.machine == machine && it.terminal == terminal }

    // Follows the session with notifications. Its outcome now is no news.
    fun follow(link: MachineLink, project: Project, terminal: Terminal) {
        if (followed(link.record.machine, terminal.id)) return
        follows.add(Follow(link.record.machine, project.path, terminal.id, terminal.displayTitle, terminal.outcome()))
        followStore.save(follows)
        connect()
    }

    // Stops following the Machine's session `terminal`, or all its sessions in `project`.
    fun unfollow(machine: String, terminal: String? = null, project: String? = null) {
        if (!follows.removeAll { it.machine == machine && (terminal == null || it.terminal == terminal) &&
                (project == null || it.project == project) }) return
        followStore.save(follows)
        connect()
    }

    // The user heard about the session's outcome, or saw it.
    fun told(key: String, outcome: Outcome?) {
        val index = follows.indexOfFirst { it.key == key }
        if (index < 0 || follows[index].told == outcome) return
        follows[index] = follows[index].copy(told = outcome)
        followStore.save(follows)
    }

    // A new or changed network, such as Tailscale turning on, can reach the Machines now.
    private val network = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) { scope.launch { links.forEach { it.retry() } } }
        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) { onAvailable(network) }
    }
    private var watching = false

    fun start() {
        foreground = true
        stopping?.cancel()
        connect()
        links.forEach { it.check() }
    }

    // Keep links open for file readers and audio jobs, even when no screen shows.
    private val holds = HashMap<MachineLink, Int>()

    fun hold(link: MachineLink) = scope.launch { holds[link] = (holds[link] ?: 0) + 1; connect() }

    fun release(link: MachineLink) = scope.launch {
        val count = (holds[link] ?: 1) - 1
        if (count > 0) holds[link] = count else holds.remove(link)
        connect()
    }

    // Connects the Machines that the app shows, that have Followed Sessions, or whose files another app reads, and
    // disconnects the others. The service of the Followed Sessions runs while there are any.
    fun connect() {
        val wanted = links.filter { link -> foreground || link in holds || follows.any { it.machine == link.record.machine } }
        for (link in links) if (link in wanted) link.start() else link.stop()
        if (wanted.isNotEmpty() && !watching) try {
            context.getSystemService(ConnectivityManager::class.java)?.registerDefaultNetworkCallback(network)
            watching = true
        } catch (_: Exception) {}
        if (wanted.isEmpty() && watching) try {
            context.getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(network)
        } catch (_: Exception) {}
        if (wanted.isEmpty()) watching = false
        if (follows.isNotEmpty() && foreground) FollowService.start(context)
    }

    // The drafts save at once. Unsaved notes get up to 5 seconds to save before the connections close. A save that does
    // not finish keeps its recovery record, so it saves on the next start.
    fun stop() {
        foreground = false
        stopping = scope.launch {
            try {
                links.toList().forEach { it.flushDrafts() }
                withTimeoutOrNull(5000) { notes.flush() }
            } finally {
                if (!foreground) connect()
            }
        }
    }

    // Pairs this phone with the Machine at `host:port` through its pairing code. Pairing the same Machine again
    // replaces its record. The pairing uses TLS and pins the Machine's certificate, as the desktop does. It trusts
    // the certificate that it sees first, so a device in the middle at the moment of pairing could take its place.
    suspend fun pair(host: String, port: Int, code: String, name: String, pin: String = "", alternate: String? = null): MachineLink {
        val route = MachineRoute(host, port)
        var known: MachineRecord? = null
        val pairing = JSONObject().put("pair", code).put("name", name)
        val (connection, hello) = MachineConnection.open(host, port, pairing, pin) { seen ->
            known = links.map { it.record }.singleOrNull { !seen.isNullOrEmpty() && seen == it.pin }
            if (code.isEmpty()) known?.credentials() ?: throw MachineError("code", "Enter a pairing code for this Machine.")
            else pairing.put("device", known?.device).put("token", known?.token)
        }
        connection.close()
        val machine = hello.getString("machine")
        val previous = links.find { it.record.machine == machine }?.record
        if (known != null && known?.machine != machine) throw MachineError("identity", "The Machine ID does not match.")
        if (previous?.pin != null && previous.pin != connection.pin && route !in previous.routes)
            throw MachineError("certificate", "This address has a different certificate from the paired Machine.")
        val base = if (code.isEmpty()) requireNotNull(known) else run {
            val device = hello.optJSONObject("device") ?: throw MachineError("invalid_reply", "The Machine sent no device token")
            MachineRecord(machine, host, port, device.getString("id"), device.getString("token"), connection.pin)
        }
        val routes = (listOf(route) + listOfNotNull(alternate?.let { MachineRoute(it, port) }) +
            previous?.takeIf { it.pin == connection.pin }?.routes.orEmpty()).distinct()
        val record = base.copy(host = host, port = port, alternates = routes.drop(1))
        return withContext(NonCancellable) { changingLinks.withLock { install(record) } }
    }

    private suspend fun install(record: MachineRecord): MachineLink {
        val replaced = links.filter { it.record.machine == record.machine }
        val records = links.filter { it !in replaced }.map { it.record } + record
        withContext(Dispatchers.IO) { store.save(records) }
        replaced.forEach { retire(it) }
        // The new grant can have less access than the one that saved this list.
        withContext(Dispatchers.IO) { snapshot(record).delete() }
        val link = link(record)
        links.add(link)
        notes.rebind(link)
        connect()
        return link
    }
}
