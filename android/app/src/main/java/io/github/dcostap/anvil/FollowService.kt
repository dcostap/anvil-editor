package io.github.dcostap.anvil

import android.annotation.SuppressLint
import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.compose.runtime.snapshotFlow
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import androidx.core.graphics.drawable.toBitmap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

// Follows the Followed Sessions while the app is in the background. Each one has one ongoing notification with what home
// shows for it. When Pi finishes, fails or asks, and that outcome held for `SETTLE_GRACE`, the notification becomes an
// alert with Pi's answer, error or question, until the user sees the session or a new run starts. The first
// session's notification is the service's own. The service runs while any session is followed. For each Project with a
// Followed Session, it waits for changes of the Project's session list (`terminal.list` with `wait`).
class FollowService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var swarm: Swarm
    private lateinit var manager: NotificationManagerCompat
    private lateinit var wake: PowerManager.WakeLock
    private var running = false
    // By Follow key: the last listed Terminal, the settle of its outcome, its timer, its alert and its shown notification.
    private val sessions = HashMap<String, Terminal>()
    private val alerts = HashMap<String, Alert>()
    private val settles = HashMap<String, Settle>()
    private val timers = HashMap<String, Job>()
    private val shown = HashMap<String, String>()
    // The list loop of each Machine and Project.
    private val loops = HashMap<Pair<String, String>, Job>()
    private var primary: String? = null

    override fun onBind(intent: Intent?) = null

    override fun onCreate() {
        super.onCreate()
        swarm = Swarm.of(this)
        manager = NotificationManagerCompat.from(this)
        channels(this)
        wake = getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Anvil::FollowService")
            .apply { setReferenceCounted(false) }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val first = swarm.follows.firstOrNull()
        if (first == null || !promote(row(first))) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (!running) {
            running = true
            primary = first.key
            // After Android restarted the service, the app does not show: connect the followed Machines.
            swarm.connect()
            scope.launch { snapshotFlow { swarm.follows.toList() }.collect { sync(it) } }
            scope.launch {
                snapshotFlow { swarm.links.map { it.record.machine to it.state } }.collect { render() }
            }
            scope.launch { snapshotFlow { swarm.viewing.takeIf { swarm.foreground } }.collect { key -> if (key != null) check(key) } }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        scope.cancel()
        if (wake.isHeld) wake.release()
        for (key in shown.keys) if (key != primary) manager.cancel(key, ROW)
        super.onDestroy()
    }

    // Puts the service in the foreground with `notification`, or updates its notification.
    private fun promote(notification: Notification): Boolean = try {
        ServiceCompat.startForeground(this, SERVICE, notification,
            if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0)
        true
    } catch (e: Exception) {
        // Android refuses a start from the background, such as a restart after it stopped the app.
        Log.d(TAG, "Cannot follow sessions in the background: $e")
        false
    }

    private fun sync(follows: List<Follow>) {
        if (follows.isEmpty()) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            stopSelf()
            return
        }
        val keys = follows.map { it.key }.toSet()
        for (key in settles.keys - keys) {
            settles.remove(key); sessions.remove(key); alerts.remove(key); timers.remove(key)?.cancel()
            if (shown.remove(key) != null && key != primary) manager.cancel(key, ROW)
        }
        for (follow in follows) if (follow.key !in settles) settles[follow.key] = Settle(follow.told)
        val places = follows.map { it.machine to it.project }.toSet()
        for (place in loops.keys - places) loops.remove(place)?.cancel()
        for (place in places - loops.keys) loops[place] = scope.launch { watch(place.first, place.second) }
        if (timers.isEmpty() && wake.isHeld) wake.release()
        render()
    }

    // Lists the Project's sessions, then waits for each change. A Machine without `terminal.list.wait` answers at
    // once, so the list repeats every 5 seconds.
    private suspend fun watch(machine: String, project: String) {
        var known: Long? = null
        while (true) {
            val link = snapshotFlow { swarm.links.firstOrNull { it.record.machine == machine }?.takeIf { it.state == LinkState.Online } }
                .first { it != null || swarm.links.none { link -> link.record.machine == machine } }
            if (link == null) { swarm.unfollow(machine, project = project); return }
            val waits = "terminal.list.wait" in link.features
            try {
                val params = JSONObject().put("project", project)
                if (waits && known != null) params.put("known", known).put("wait", true)
                val result = link.request("terminal.list", params)
                known = result.optLong("revision")
                update(machine, project, terminalsOf(result.optJSONArray("sessions")))
            } catch (e: MachineError) {
                known = null
                if (e.code == "offline" || e.code == "disconnected") continue
                if (e.code == "outside_project") { swarm.unfollow(machine, project = project); return }
                Log.d(TAG, "Cannot list the sessions of $project: ${e.code}")
                delay(5000)
                continue
            } catch (e: org.json.JSONException) {
                known = null
                delay(5000)
                continue
            }
            if (!waits) delay(5000)
        }
    }

    private fun update(machine: String, project: String, terminals: List<Terminal>) {
        for (follow in swarm.follows.filter { it.machine == machine && it.project == project }) {
            val terminal = terminals.firstOrNull { it.id == follow.terminal }
            // The session ended.
            if (terminal == null) { swarm.unfollow(machine, follow.terminal); continue }
            sessions[follow.key] = terminal
            check(follow.key)
        }
        render()
    }

    // Tells the session's outcome once it held. While the user looks at the conversation, it is no news.
    private fun check(key: String) {
        val terminal = sessions[key] ?: return
        val settle = settles[key] ?: return
        val follow = swarm.follows.firstOrNull { it.key == key } ?: return
        val outcome = terminal.outcome()
        val viewing = swarm.foreground && swarm.viewing == key
        if ((terminal.working || viewing) && alerts.remove(key) != null) render()
        if (viewing) {
            settle.seen(outcome)
        } else settle.update(SystemClock.elapsedRealtime(), outcome)?.let { alert(follow, terminal, it) }
        if (settle.told != follow.told) swarm.told(key, settle.told)
        timers.remove(key)?.cancel()
        settle.due?.let { due ->
            // The phone must not sleep before the grace ends.
            wake.acquire(SETTLE_GRACE + 30_000)
            timers[key] = scope.launch {
                delay((due - SystemClock.elapsedRealtime()).coerceAtLeast(0))
                timers.remove(key)
                check(key)
            }
        }
        if (timers.isEmpty() && wake.isHeld) wake.release()
    }

    // Tells the user: Pi's last answer when it finished, its error, or its question.
    private fun alert(follow: Follow, terminal: Terminal, outcome: Outcome) = scope.launch {
        val link = swarm.links.firstOrNull { it.record.machine == follow.machine }
        val answer = if (outcome.state == "done" && link?.level == "full") {
            wake.acquire(15_000)
            try { withTimeoutOrNull(8000) { lastAnswer(link, follow) } } finally { if (timers.isEmpty() && wake.isHeld) wake.release() }
        } else null
        // A new run started, the user opened the session, or the session stopped being followed while the answer loaded.
        if (sessions[follow.key]?.working != false || follow.key !in settles || (swarm.foreground && swarm.viewing == follow.key))
            return@launch
        alerts[follow.key] = Alert(when (outcome.state) {
            "blocked" -> if (terminal.agentMessage.isBlank()) "Needs you" else "Needs you: ${terminal.agentMessage}"
            "error" -> if (terminal.agentMessage.isBlank()) "Error" else "Error: ${terminal.agentMessage}"
            else -> answer ?: "Done"
        })
        render()
    }

    private suspend fun lastAnswer(link: MachineLink, follow: Follow): String? = try {
        val args = JSONObject().put("project", follow.project).put("terminal", follow.terminal).put("format", "json")
            .put("limit", 6).put("max_chars", 4000)
        val messages = JSONObject(link.call("agent_transcript", args).bytes.toString(Charsets.UTF_8)).optJSONArray("messages")
        (messages?.length()?.minus(1) ?: -1).downTo(0).map { messages!!.getJSONObject(it) }
            .firstOrNull { it.optString("role") == "assistant" && it.optString("text").isNotBlank() }
            ?.optString("text")?.withoutImageMarks()?.take(2000)
    } catch (e: Exception) {
        if (e is kotlinx.coroutines.CancellationException) throw e
        null
    }

    // Shows each session's notification when it changed, at most once a second: Android drops faster updates.
    private var rendering: Job? = null
    private var rendered = 0L
    private fun render() {
        // The scope runs a coroutine at once until it waits, so a render without a wait ends inside `launch`.
        if (rendering?.isActive == true) return
        val wait = (rendered + 1000 - SystemClock.elapsedRealtime()).coerceAtLeast(0)
        rendering = scope.launch {
            delay(wait)
            rendering = null
            rendered = SystemClock.elapsedRealtime()
            val follows = swarm.follows.toList()
            val first = follows.firstOrNull() ?: return@launch
            // The service's own notification moves to the next session when the first one ends.
            if (primary != first.key) {
                manager.cancel(first.key, ROW)
                shown.remove(first.key)
                primary = first.key
            }
            for (follow in follows) {
                val notification = row(follow)
                val content = notification.extras.let { "${notification.channelId}|${it.get(Notification.EXTRA_TITLE)}|${it.get(Notification.EXTRA_TEXT)}|" +
                    "${it.get(Notification.EXTRA_SUB_TEXT)}|${notification.`when`}|${it.getBoolean(Notification.EXTRA_SHOW_CHRONOMETER)}|${sessions[follow.key]?.agentModel}" }
                if (shown[follow.key] == content) continue
                shown[follow.key] = content
                if (follow.key == first.key) promote(notification) else post(follow.key, ROW, notification)
                alerts[follow.key]?.told = true
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun post(key: String, id: Int, notification: Notification) {
        if (manager.areNotificationsEnabled()) manager.notify(key, id, notification)
    }

    // The session's line on home: its title, its step or status and its time, with the Project, or why the Machine
    // does not answer. With an alert, its text replaces the status, and its first post alerts the user.
    private fun row(follow: Follow): Notification {
        val terminal = sessions[follow.key]
        val alert = alerts[follow.key]
        val status = alert?.text ?: terminal?.status()?.first.orEmpty()
        val link = swarm.links.firstOrNull { it.record.machine == follow.machine }
        val place = when (val state = link?.state) {
            LinkState.Online, null -> projectName(follow.project)
            LinkState.Connecting -> "Reconnecting"
            is LinkState.Offline -> state.reason ?: "Can’t reach ${link?.record?.name}"
        }
        val since = terminal?.let { if (it.agentSince > 0) it.agentSince else it.activity } ?: 0
        return NotificationCompat.Builder(this, if (alert != null) ALERTS else SESSIONS)
            .setSmallIcon(R.drawable.agent_pi)
            .setContentTitle(terminal?.displayTitle ?: follow.title)
            .setContentText(status)
            .setStyle(NotificationCompat.BigTextStyle().bigText(status))
            .setSubText(place)
            .setLargeIcon(terminal?.let { mark(it) })
            .setShowWhen(since > 0)
            .setWhen(since * 1000)
            .setUsesChronometer(terminal?.working == true && since > 0)
            .setOngoing(true)
            .setOnlyAlertOnce(alert?.told != false)
            .setSilent(alert == null)
            .setPriority(if (alert != null) NotificationCompat.PRIORITY_HIGH else NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(open(follow))
            .setDeleteIntent(PendingIntent.getBroadcast(this, 0,
                Intent(this, FollowReceiver::class.java).setData(follow.uri()), PendingIntent.FLAG_IMMUTABLE))
            .build()
    }

    private fun open(follow: Follow): PendingIntent = PendingIntent.getActivity(this, 0,
        Intent(this, MainActivity::class.java).setAction(ACTION_OPEN).setData(follow.uri())
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    // The model maker's mark, as on home. The plain marks take the text colour of the notification.
    private fun mark(terminal: Terminal): Bitmap? {
        val id = terminal.mark ?: return null
        val drawable = ContextCompat.getDrawable(this, id)?.mutate() ?: return null
        if (id == R.drawable.agent_openai || id == R.drawable.agent_pi) {
            val night = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
            drawable.setTint(if (night) Color.WHITE else Color.BLACK)
        }
        val size = (40 * resources.displayMetrics.density).toInt()
        return drawable.toBitmap(size, size)
    }

    companion object {
        private const val TAG = "AnvilMachine"
        const val ACTION_OPEN = "io.github.dcostap.anvil.OPEN_SESSION"
        private const val SESSIONS = "sessions"
        private const val ALERTS = "alerts"
        private const val SERVICE = 1
        private const val ROW = 2

        fun channels(context: Context) {
            val manager = NotificationManagerCompat.from(context)
            manager.createNotificationChannel(NotificationChannelCompat.Builder(SESSIONS, NotificationManagerCompat.IMPORTANCE_LOW)
                .setName("Followed sessions").setShowBadge(false).build())
            manager.createNotificationChannel(NotificationChannelCompat.Builder(ALERTS, NotificationManagerCompat.IMPORTANCE_HIGH)
                .setName("Pi alerts").build())
        }

        // Starts the service. The app must show, because Android refuses a foreground service from the background.
        fun start(context: Context) {
            try {
                ContextCompat.startForegroundService(context, Intent(context, FollowService::class.java))
            } catch (e: Exception) {
                Log.d(TAG, "Cannot start following sessions: $e")
            }
        }
    }
}

// Pi's answer, error or question for a session's notification. `told` is true once the notification alerted.
private class Alert(val text: String, var told: Boolean = false)

fun Follow.uri(): Uri = Uri.Builder().scheme("anvil").authority("follow").appendPath(machine).appendPath(project)
    .appendPath(terminal).build()

// A swipe on a Followed Session's notification stops following it.
class FollowReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val (machine, _, terminal) = intent.data?.pathSegments?.takeIf { it.size == 3 } ?: return
        Swarm.of(context).unfollow(machine, terminal)
    }
}

private fun projectName(path: String) = path.trimEnd('/', '\\').substringAfterLast('/').substringAfterLast('\\')
