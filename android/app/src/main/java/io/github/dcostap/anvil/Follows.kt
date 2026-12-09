package io.github.dcostap.anvil

import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

// A Followed Session: a Pi session that this phone follows with notifications. `title` shows until the first list
// arrives. `told` is the last outcome that the user heard about or saw, so a restart does not tell it again.
data class Follow(val machine: String, val project: String, val terminal: String, val title: String, val told: Outcome?) {
    val key: String get() = "$machine/$terminal"
}

// What a Terminal's agent needs the user for since the Unix time `since`: Pi finished ("done"), failed ("error") or
// asks ("blocked").
data class Outcome(val state: String, val since: Long)

fun Terminal.outcome(): Outcome? = when {
    agentState == "blocked" -> Outcome("blocked", agentSince)
    working -> null
    agentState == "done" || agentState == "error" -> Outcome(agentState, agentSince)
    else -> null
}

// How long an outcome must hold before the user hears about it, in milliseconds.
const val SETTLE_GRACE = 10_000L

// Tells each new outcome once, after it held for `grace` milliseconds. Pi can look done for a few seconds between two
// runs, for example while a session moves to another folder. A new run in that time cancels the outcome. Times come
// from a clock that also counts sleep.
class Settle(told: Outcome?, private val grace: Long = SETTLE_GRACE) {
    var told = told
        private set
    private var waiting: Outcome? = null
    private var since = 0L

    // When `update` must run again to tell the waiting outcome, or null.
    val due: Long? get() = waiting?.let { since + grace }

    // Returns the outcome to tell now, or null.
    fun update(now: Long, outcome: Outcome?): Outcome? {
        if (outcome == null || outcome == told) { waiting = null; return null }
        if (outcome != waiting) { waiting = outcome; since = now }
        if (now - since < grace) return null
        waiting = null
        told = outcome
        return outcome
    }

    // The user sees the session, so its outcome now is no news.
    fun seen(outcome: Outcome?) {
        if (outcome != null) told = outcome
        waiting = null
    }
}

// Keeps the Followed Sessions in the app's private storage.
class FollowStore(context: Context) {
    private val file = File(context.filesDir, "follows.json")

    fun load(): List<Follow> = try {
        if (!file.exists()) emptyList() else JSONArray(file.readText()).let { list ->
            (0 until list.length()).map { i ->
                val item = list.getJSONObject(i)
                val told = item.optJSONObject("told")?.let { Outcome(it.getString("state"), it.getLong("since")) }
                Follow(item.getString("machine"), item.getString("project"), item.getString("terminal"), item.optString("title"), told)
            }
        }
    } catch (e: Exception) {
        Log.e("AnvilMachine", "Cannot read the Followed Sessions", e)
        emptyList()
    }

    fun save(follows: List<Follow>) {
        val list = JSONArray()
        for (follow in follows) list.put(JSONObject().put("machine", follow.machine).put("project", follow.project)
            .put("terminal", follow.terminal).put("title", follow.title)
            .put("told", follow.told?.let { JSONObject().put("state", it.state).put("since", it.since) }))
        try {
            val next = File(file.parentFile, file.name + ".new")
            next.writeText(list.toString())
            check(next.renameTo(file))
        } catch (e: Exception) {
            Log.e("AnvilMachine", "Cannot save the Followed Sessions", e)
        }
    }
}
