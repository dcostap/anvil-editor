package io.github.dcostap.anvil

import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

private const val TAG = "AnvilDrafts"
// A draft of a Terminal Session that the Machine no longer lists goes after this time without a change.
private const val CLOSED_KEEP = 30L * 24 * 3600 * 1000

// A message that did not reach Pi yet, and the Pi conversation that it was for. `instance` is empty while Pi starts.
data class Queued(val instance: String, val message: Outgoing)

// What one Terminal Session's composer holds, and its messages that Pi did not accept. Android can stop the app at
// any time, so the link keeps it on disk.
data class Draft(val text: String, val attachments: List<Attachment>, val messages: List<Queued>) {
    val empty get() = text.isEmpty() && attachments.isEmpty() && messages.isEmpty()

    // The draft as the next app run takes it. A message that Pi can have, because `chat.send` started and did not
    // fail, waits as Unconfirmed: the transcript removes it when Pi has it. Other messages never reached Pi. They go
    // back into the draft, before its text, and do not go out by themselves.
    fun restore(): Restored {
        val (maybe, back) = messages.filter { it.message.state != Delivery.Sent }
            .partition { it.message.posted && it.message.state != Delivery.Failed }
        return Restored((back.map { it.message.text } + text).filter { it.isNotEmpty() }.joinToString("\n\n"),
            back.flatMap { it.message.attachments } + attachments,
            maybe.map { it.copy(message = it.message.copy(state = Delivery.Unconfirmed, error = null)) })
    }
}

data class Restored(val text: String, val attachments: List<Attachment>, val unconfirmed: List<Queued>)

// The drafts of one Machine's Terminal Sessions on disk: a JSON file for each session, and a file for each
// attachment, written once. Each file is written whole and then renamed, so a stop never leaves half a file.
class DraftFiles(private val folder: File) {
    private val files = File(folder, "files")
    // The JSON of each session as the folder has it.
    private val written = HashMap<String, String>()

    private fun name(key: String) = contentVersion(key.toByteArray()).take(32)
    private fun record(terminal: String) = File(folder, name(terminal) + ".json")
    private fun data(attachment: String) = File(files, name(attachment))

    private fun put(target: File, bytes: ByteArray) {
        target.parentFile?.mkdirs()
        val next = File(target.parentFile, target.name + ".new")
        next.writeBytes(bytes)
        check(next.renameTo(target)) { "Cannot save ${target.name}" }
    }

    // Reads the saved drafts. A draft of a session that `closed` names is deleted after 30 days without a change.
    fun load(closed: (String) -> Boolean): Map<String, Draft> {
        val drafts = HashMap<String, Draft>()
        for (file in folder.listFiles { f -> f.name.endsWith(".json") }.orEmpty()) try {
            val text = file.readText()
            val json = JSONObject(text)
            val terminal = json.getString("terminal")
            if (System.currentTimeMillis() - file.lastModified() > CLOSED_KEEP && closed(terminal)) { file.delete(); continue }
            fun attachments(list: JSONArray?) = (0 until (list?.length() ?: 0)).mapNotNull { index ->
                val item = list!!.getJSONObject(index)
                val source = data(item.getString("id")).takeIf { it.isFile }
                    ?: return@mapNotNull null.also { Log.e(TAG, "An attachment of a draft is missing") }
                Attachment(item.getString("id"), item.getString("name"), item.getString("mime"), source::readBytes)
            }
            val list = json.optJSONArray("messages") ?: JSONArray()
            val messages = (0 until list.length()).map { index ->
                val item = list.getJSONObject(index)
                val paths = item.optJSONObject("paths") ?: JSONObject()
                Queued(item.getString("instance"), Outgoing(item.getString("id"), item.getString("project"),
                    item.getString("text"), item.getLong("created"), Delivery.valueOf(item.getString("state")),
                    item.optString("error").takeIf { item.has("error") }, attachments(item.optJSONArray("attachments")),
                    paths.keys().asSequence().associateWith { paths.getString(it) }, item.optBoolean("command"),
                    item.optBoolean("posted")))
            }
            drafts[terminal] = Draft(json.optString("text"), attachments(json.optJSONArray("attachments")), messages)
            written[terminal] = text
        } catch (e: Exception) {
            Log.e(TAG, "Cannot read the draft ${file.name}", e)
        }
        return drafts
    }

    // Saves `drafts`, the complete drafts of this Machine, and deletes the others with their attachments.
    fun save(drafts: Map<String, Draft>) {
        fun attachments(list: List<Attachment>) = JSONArray(list.map { file ->
            if (!data(file.id).exists()) put(data(file.id), file.readBytes())
            JSONObject().put("id", file.id).put("name", file.name).put("mime", file.mime)
        })
        for ((terminal, draft) in drafts) {
            val json = JSONObject().put("terminal", terminal).put("text", draft.text)
                .put("attachments", attachments(draft.attachments))
                .put("messages", JSONArray(draft.messages.map { (instance, message) ->
                    JSONObject().put("instance", instance).put("id", message.id).put("project", message.project)
                        .put("text", message.text).put("created", message.created).put("state", message.state.name)
                        .also { if (message.error != null) it.put("error", message.error) }
                        .put("attachments", attachments(message.attachments)).put("paths", JSONObject(message.paths))
                        .put("command", message.command).put("posted", message.posted)
                })).toString()
            if (written[terminal] == json) continue
            put(record(terminal), json.toByteArray())
            written[terminal] = json
        }
        for (terminal in written.keys - drafts.keys) { record(terminal).delete(); written.remove(terminal) }
        val used = drafts.values.flatMap { draft -> draft.attachments + draft.messages.flatMap { it.message.attachments } }
            .mapTo(HashSet()) { name(it.id) }
        for (file in files.listFiles().orEmpty()) if (file.name !in used) file.delete()
    }
}

// The folder of a Machine's drafts in the app's files.
fun draftFolder(context: android.content.Context, machine: String) =
    File(File(context.filesDir, "drafts"), contentVersion(machine.toByteArray()).take(32))
