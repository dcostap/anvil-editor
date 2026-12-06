package io.github.dcostap.anvil

import androidx.compose.ui.test.assert
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.performTextReplacement
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.io.DataInputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.assertEquals

// Pairs with a real Machine server and reads its Projects and Agent Status. `tests/lua/companion/machines.lua`
// starts the server and passes `host`, `port`, `code` and `project` as runner arguments.
@RunWith(AndroidJUnit4::class)
class MachinesTest {
    @get:Rule
    val rule = createAndroidComposeRule<MainActivity>()

    private val arguments = InstrumentationRegistry.getArguments()
    private val host = arguments.getString("host")
    private val port = arguments.getString("port")

    // The Machine that the app pairs with is this test's socket. The test reads each request and writes each reply.
    private class Request(val id: Int, val method: String, val params: JSONObject)

    private inner class FakeMachine(private val socket: java.net.Socket) {
        // Replies to methods that the app repeats, such as the session list. The reader answers them at once, with the
        // reply bytes in `repeatedBytes`.
        val repeated = java.util.concurrent.ConcurrentHashMap<String, String>(mapOf("ping" to "{}"))
        val repeatedBytes = java.util.concurrent.ConcurrentHashMap<String, String>()
        private val queue = java.util.concurrent.LinkedBlockingQueue<Request>()
        var params = JSONObject()

        init {
            Thread {
                val input = DataInputStream(socket.getInputStream())
                try {
                    while (true) {
                        assertEquals(MachineFrames.REQUEST, input.readUnsignedByte())
                        val id = input.readInt()
                        val json = ByteArray(input.readInt())
                        val bytes = input.readInt()
                        input.readFully(json); input.skipBytes(bytes)
                        val body = JSONObject(String(json))
                        val method = body.getString("method")
                        val answer = repeated[method]
                        if (answer != null && queue.none { it.method == method }) reply(id, answer, repeatedBytes[method].orEmpty())
                        else queue.put(Request(id, method, body.optJSONObject("params") ?: JSONObject()))
                    }
                } catch (_: java.io.IOException) {}
            }.apply { isDaemon = true }.start()
        }

        // Waits for the next request that is not a repeated one, and checks its method.
        fun request(method: String): Int {
            while (true) {
                // Wait through the rule: it lets the app's clock run, and the app's next request can depend on it.
                try { rule.waitUntil(30_000) { queue.isNotEmpty() } } catch (e: Exception) { throw AssertionError("No $method request") }
                val next = queue.take()
                if (next.method != method && repeated.containsKey(next.method)) {
                    reply(next.id, repeated.getValue(next.method), repeatedBytes[next.method].orEmpty()); continue
                }
                assertEquals(method, next.method)
                params = next.params
                return next.id
            }
        }

        fun reply(id: Int, result: String, bytes: String = "") = reply(id, result, bytes.toByteArray())

        @Synchronized
        fun reply(id: Int, result: String, extra: ByteArray) {
            val body = "{\"result\":$result}".toByteArray()
            socket.getOutputStream().apply { write(MachineFrames.header(MachineFrames.REPLY, id, body.size, extra.size)); write(body); write(extra) }
        }

        @Synchronized
        fun fail(id: Int, code: String, message: String) {
            val body = JSONObject().put("error", JSONObject().put("code", code).put("message", message)).toString().toByteArray()
            socket.getOutputStream().apply { write(MachineFrames.header(MachineFrames.REPLY, id, body.size, 0)); write(body) }
        }

        fun close() = socket.close()
    }

    // A Pi session in Garden whose transcript has `messages`, and opens its conversation.
    private fun FakeMachine.openPi(messages: String = "[]", features: String = "\"terminal.list\"") {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\"}]}"
        repeated["terminal.list"] = "{\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\",\"agent_app\":\"pi\",\"agent_state\":\"idle\"}]}"
        repeated["agent_transcript"] = "{}"
        repeatedBytes["agent_transcript"] = "{\"instance\":\"i1\",\"messages\":$messages}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[$features]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("π - Plant roses").performClick()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Message Pi")).fetchSemanticsNodes().isNotEmpty() }
    }

    private fun fakeMachine(block: FakeMachine.() -> Unit) {
        val store = MachineStore(InstrumentationRegistry.getInstrumentation().targetContext)
        val original = store.load()
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            server.soTimeout = 30_000
            try {
                store.save(listOf(MachineRecord(UUID.randomUUID().toString(), "127.0.0.1", server.localPort, "test", "test")))
                rule.activityRule.scenario.recreate()
                server.accept().use { socket ->
                    socket.soTimeout = 30_000
                    FakeMachine(socket).block()
                }
            } finally { store.save(original) }
        }
    }

    @Test
    fun showsLoadingUntilTheFirstProjectListArrives() = fakeMachine {
        reply(request("hello"), "{}")
        val list = request("projects.list")
        rule.onNodeWithContentDescription("Loading projects").assertExists()
        rule.onNodeWithContentDescription("Projects").performClick()
        rule.onNodeWithContentDescription("Loading project folders").assertExists()
        reply(list, "{\"projects\":[{\"path\":\"Garden\",\"loaded\":true}]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Loading projects").assertDoesNotExist()
    }

    // A View device cannot read Pi. A tap on a Pi session must say so, not do nothing.
    @Test
    fun tellsAViewDeviceThatPiNeedsFullControl() = fakeMachine {
        reply(request("hello"), "{\"level\":\"view\",\"features\":[\"terminal.list\"]}")
        reply(request("projects.list"), "{\"projects\":[{\"path\":\"Garden\"}]}")
        reply(request("terminal.list"), "{\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\"," +
            "\"agent_app\":\"pi\",\"agent_state\":\"idle\"}]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("π - Plant roses").performClick()
        rule.onNodeWithText("Full control", substring = true).assertExists()
    }

    // Each Pi session shows the mark of its model's maker.
    @Test
    fun showsTheMarkOfEachModel() = fakeMachine {
        reply(request("hello"), "{\"level\":\"view\",\"features\":[\"terminal.list\"]}")
        reply(request("projects.list"), "{\"projects\":[{\"path\":\"Garden\"}]}")
        val models = listOf("gpt-5", "claude-opus-5-5", "deepseek-v4", "gemini-3-pro", "local")
        reply(request("terminal.list"), models.mapIndexed { i, model ->
            "{\"id\":\"t$i\",\"title\":\"π - $model\",\"agent_app\":\"pi\",\"agent_model\":\"$model\"}"
        }.joinToString(",", "{\"sessions\":[", "]}"))
        for (model in models) {
            rule.waitUntil(20_000) { rule.onAllNodesWithContentDescription(model).fetchSemanticsNodes().isNotEmpty() }
        }
    }

    // A Machine that the network cannot reach shows its short name and keeps trying, not a raw socket error.
    @Test
    fun showsAnUnreachableMachineCalmly() {
        val store = MachineStore(InstrumentationRegistry.getInstrumentation().targetContext)
        val original = store.load()
        val port = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        try {
            store.save(listOf(MachineRecord(UUID.randomUUID().toString(), "localhost.example.ts.net", port, "test", "test")))
            rule.activityRule.scenario.recreate()
            rule.waitUntil(20_000) { rule.onAllNodes(hasText("Can’t reach localhost")).fetchSemanticsNodes().isNotEmpty() }
            rule.onNodeWithText("Reconnecting").assertExists()
            rule.onNodeWithText("Cannot reach", substring = true).assertDoesNotExist()
        } finally { store.save(original) }
    }

    // A long press opens the menu of a session. Stop interrupts the conversation that Pi runs now.
    @Test
    fun stopsAWorkingPiFromItsMenu() = fakeMachine {
        val sessions = "{\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\",\"agent_app\":\"pi\"," +
            "\"agent_state\":\"working\",\"agent_name\":\"brave-otter\"}]}"
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\"}]}"
        repeated["terminal.list"] = sessions
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("π - Plant roses").performTouchInput { longClick() }
        rule.onNodeWithText("Copy Agent Address").assertExists()
        rule.onNodeWithText("Stop").performClick()
        reply(request("agent_read"), "{}", "{\"instance\":\"i1\"}")
        val interrupt = request("agent_interrupt")
        assertEquals("t1", params.getString("terminal"))
        assertEquals("i1", params.getString("instance"))
        reply(interrupt, "{}", "{\"status\":\"delivered\"}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Stopped", substring = true)).fetchSemanticsNodes().isNotEmpty() }
    }

    // Snooze and Close act on the desktop's Pane. A busy session keeps the desktop's confirmation.
    @Test
    fun snoozesAndClosesASessionFromItsMenu() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\"}]}"
        repeated["terminal.list"] = "{\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\",\"agent_app\":\"pi\"}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\",\"terminal.snooze\",\"terminal.close\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("π - Plant roses").performTouchInput { longClick() }
        rule.onNodeWithText("Snooze").performClick()
        rule.onNodeWithText("2 Hours").performClick()
        reply(request("terminal.snooze"), "{}")
        assertEquals(7200, params.getInt("seconds"))
        rule.onNodeWithText("π - Plant roses").performTouchInput { longClick() }
        rule.onNodeWithText("Close").performClick()
        reply(request("terminal.close"), "{\"status\":\"confirmation_required\"}")
        assertEquals("t1", params.getString("terminal"))
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Confirm the Close", substring = true)).fetchSemanticsNodes().isNotEmpty() }
    }

    // New Pi asks the Machine to open Pi on the desktop, then opens the new conversation while Pi connects.
    @Test
    fun startsPiFromAProjectMenu() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\"}]}"
        repeated["terminal.list"] = "{\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\",\"agent_app\":\"pi\"}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\",\"pi.new\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Garden").performTouchInput { longClick() }
        rule.onNodeWithText("New Pi").performClick()
        val start = request("pi.new")
        assertEquals("Garden", params.getString("project"))
        reply(start, "{\"terminal\":\"t9\"}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Connecting to Pi")).fetchSemanticsNodes().isNotEmpty() }
    }

    // A sent message shows at the bottom at once. A refusal keeps it with Retry, and Pi's transcript replaces it.
    @Test
    fun showsASentMessageAtOnceAndRetriesARefusal() = fakeMachine {
        openPi()
        rule.onNode(hasSetTextAction()).performTextReplacement("Water the roses")
        rule.onNodeWithContentDescription("Send").performClick()
        rule.onNodeWithText("Water the roses").assertExists()
        val first = request("chat.send")
        assertEquals("Water the roses", params.getString("text"))
        fail(first, "busy", "Pi is busy")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Retry")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Pi is busy").assertExists()
        rule.onNodeWithText("Retry").performClick()
        reply(request("chat.send"), "{}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Sent")).fetchSemanticsNodes().isNotEmpty() }
        repeatedBytes["agent_transcript"] = "{\"instance\":\"i1\",\"messages\":[{\"id\":\"m1\",\"role\":\"user\"," +
            "\"text\":\"Water the roses\",\"timestamp\":\"${java.time.Instant.now()}\"}]}"
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Sent")).fetchSemanticsNodes().isEmpty() }
        assertEquals(1, rule.onAllNodes(hasText("Water the roses")).fetchSemanticsNodes().size)
    }

    // Another app shares a note and a photo. The user picks the Pi session, edits the photo and sends. Each file goes to
    // the Machine's temporary folder, and the message names their paths.
    @Test
    fun sendsSharedFilesWithTheirMachinePaths() = fakeMachine {
        openPi()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val folder = java.io.File(context.cacheDir, "camera").apply { mkdirs() }
        val note = java.io.File(folder, "notes.txt").apply { writeText("Roses need water") }
        val photo = java.io.File(folder, "dot.png")
        photo.outputStream().use { android.graphics.Bitmap.createBitmap(40, 30, android.graphics.Bitmap.Config.ARGB_8888)
            .compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }
        val uris = arrayListOf(note, photo).map { androidx.core.content.FileProvider.getUriForFile(context, context.packageName + ".files", it) }
        val share = android.content.Intent(android.content.Intent.ACTION_SEND_MULTIPLE).setType("*/*")
            .putParcelableArrayListExtra(android.content.Intent.EXTRA_STREAM, ArrayList(uris))
        rule.activityRule.scenario.onActivity { it.receive(share) }
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Tap a Pi session", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("π - Plant roses").performClick()
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("dot.png").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("notes.txt").assertExists()
        rule.onNodeWithContentDescription("dot.png").performClick()
        rule.onNodeWithText("Rotate").performClick()
        rule.onNodeWithText("Done").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithContentDescription("dot.png").fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasSetTextAction()).performTextReplacement("Read these")
        rule.onNodeWithContentDescription("Send").performClick()
        val first = request("files.put_temp")
        assertEquals("notes.txt", params.getString("name"))
        reply(first, "{\"path\":\"C:\\\\Temp\\\\anvil-pastes\\\\a\\\\notes.txt\"}")
        val second = request("files.put_temp")
        assertEquals("dot.png", params.getString("name"))
        reply(second, "{\"path\":\"C:\\\\Temp\\\\anvil-pastes\\\\b\\\\dot.png\"}")
        val send = request("chat.send")
        assertEquals("Read these\n\nC:\\Temp\\anvil-pastes\\a\\notes.txt\n\nC:\\Temp\\anvil-pastes\\b\\dot.png", params.getString("text"))
        reply(send, "{}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Sent")).fetchSemanticsNodes().isNotEmpty() }
    }

    // Pi's Markdown tables show as tables, and code blocks have their own copy button.
    @Test
    fun showsTablesAndCodeBlocks() = fakeMachine {
        val text = JSONObject.quote("| Plant | Water |\n| --- | ---: |\n| Rose | Daily |\n\n```kotlin\nwater(rose)\n```")
        openPi("[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":$text}]")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Rose")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Daily").assertExists()
        rule.onNodeWithText("|", substring = true).assertDoesNotExist()
        rule.onNodeWithText("kotlin").assertExists()
        rule.onNodeWithText("water(rose)").assertExists()
    }

    // Each tool call is its own row, with its first argument. An image in a result shows under its row, and a tap opens it.
    @Test
    fun showsEachToolCallOnItsOwnRowWithItsImage() = fakeMachine {
        openPi("[{\"id\":\"a1\",\"role\":\"assistant\",\"text\":\"Looking.\\n→ read {\\\"path\\\":\\\"shot.png\\\"}\\n→ bash {\\\"command\\\":\\\"ls\\\"}\"," +
            "\"tool_call_ids\":[\"c1\",\"c2\"]}," +
            "{\"id\":\"r1\",\"role\":\"toolResult\",\"tool_name\":\"read\",\"tool_call_id\":\"c1\",\"text\":\"Read image file\\n[image]\",\"images\":[\"s-r1-0.png\"]}," +
            "{\"id\":\"r2\",\"role\":\"toolResult\",\"tool_name\":\"bash\",\"tool_call_id\":\"c2\",\"text\":\"roses.txt\"}]",
            features = "\"terminal.list\",\"pi.image\"")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("shot.png")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("ls").assertExists()
        rule.onNodeWithText("tool call", substring = true).assertDoesNotExist()
        val image = request("pi.image")
        assertEquals("s-r1-0.png", params.getString("name"))
        val png = java.io.ByteArrayOutputStream().also { android.graphics.Bitmap.createBitmap(40, 30, android.graphics.Bitmap.Config.ARGB_8888)
            .compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        reply(image, "{\"size\":${png.size}}", png)
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("Image").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Image").performClick()
        rule.onNodeWithContentDescription("Close").performClick()
        rule.onNodeWithText("ls").performClick()
        rule.onNodeWithText("roses.txt").assertExists()
    }

    // The composer shows Pi's model. The picker switches the model, then the thinking level.
    @Test
    fun switchesPiModelAndThinking() = fakeMachine {
        openPi(features = "\"terminal.list\",\"pi.models\"")
        reply(request("pi.models"), "{\"instance\":\"i1\",\"model\":{\"provider\":\"local\",\"id\":\"fast\"},\"thinking\":\"off\",\"models\":[" +
            "{\"provider\":\"local\",\"id\":\"fast\",\"name\":\"Fast\",\"levels\":[\"off\"]}," +
            "{\"provider\":\"local\",\"id\":\"deep\",\"name\":\"Deep\",\"levels\":[\"off\",\"low\",\"high\"]}]}")
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("Model: Fast").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Model: Fast").performClick()
        rule.onNodeWithText("Deep").performClick()
        val model = request("pi.configure")
        assertEquals(listOf("i1", "local", "deep", "off"), listOf("instance", "provider", "model", "thinking").map { params.getString(it) })
        reply(model, "{}")
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("Model: Deep").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Model: Deep").performClick()
        rule.onNodeWithText("high").performClick()
        val thinking = request("pi.configure")
        assertEquals("high", params.getString("thinking"))
        assertEquals(false, params.has("model"))
        reply(thinking, "{}")
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("Model: Deep · high").fetchSemanticsNodes().isNotEmpty() }
    }

    private val phoneSetup = "{\"instance\":\"i1\",\"model\":{\"provider\":\"local\",\"id\":\"fast\"},\"thinking\":\"off\"," +
        "\"name\":\"brave-otter\",\"compact_with_model\":true,\"models\":[" +
        "{\"provider\":\"local\",\"id\":\"fast\",\"name\":\"Fast\",\"levels\":[\"off\"]}," +
        "{\"provider\":\"local\",\"id\":\"deep\",\"name\":\"Deep\",\"levels\":[\"off\",\"high\"]}]," +
        "\"commands\":[{\"name\":\"compact\",\"description\":\"Compact the session context\"},{\"name\":\"hello\",\"description\":\"Say hello\"}]}"

    // The composer shows Pi's context use as Pi's footer does. A tap shows details and compacts, also with another
    // model. A failed compaction shows its reason.
    @Test
    fun showsContextAndCompacts() = fakeMachine {
        openPi("[{\"id\":\"a1\",\"role\":\"assistant\",\"text\":\"Done.\",\"cache_miss\":{\"tokens\":85000,\"cost\":0.42," +
            "\"idle_ms\":720000,\"model_changed\":false}}]", features = "\"terminal.list\",\"pi.models\",\"pi.compact\"")
        reply(request("pi.models"), phoneSetup)
        val page = { context: String -> "{\"instance\":\"i1\",\"messages\":[],\"context\":$context}" }
        repeatedBytes["agent_transcript"] = page("{\"tokens\":56400,\"window\":400000,\"percent\":14.1,\"auto\":true,\"compacting\":false}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("14.1%/400k")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Cache miss after 12m idle: 85k tokens re-billed (~\$0.42)").assertExists()
        rule.onNodeWithText("14.1%/400k").performClick()
        rule.onNodeWithText("56k of 400k tokens").assertExists()
        rule.onNodeWithText("Compact with model").performClick()
        rule.onNodeWithText("Deep").performClick()
        val compact = request("pi.compact")
        assertEquals(listOf("i1", "local", "deep"), listOf("instance", "provider", "model").map { params.getString(it) })
        reply(compact, "{}")
        val failed = "{\"text\":\"The model is too small\",\"time\":${System.currentTimeMillis()}}"
        repeatedBytes["agent_transcript"] = page("{\"tokens\":56400,\"window\":400000,\"percent\":14.1,\"auto\":true," +
            "\"compacting\":false,\"error\":$failed}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("The model is too small")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Dismiss").performClick()
        rule.onNodeWithText("14.1%/400k").performClick()
        rule.onNodeWithText("Compact").performClick()
        val plain = request("pi.compact")
        assertEquals(false, params.has("model"))
        reply(plain, "{}")
    }

    // A draft that starts with "/" offers Pi's commands. A command that Pi ran leaves no message. The conversation copies
    // its Agent Address.
    @Test
    fun runsPiCommandsAndCopiesTheAgentAddress() = fakeMachine {
        openPi(features = "\"terminal.list\",\"pi.models\"")
        reply(request("pi.models"), phoneSetup)
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("Model: Fast").fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasSetTextAction()).performTextReplacement("/he")
        rule.onNodeWithText("Say hello").performClick()
        rule.onNode(hasSetTextAction()).assert(hasText("/hello "))
        rule.onNode(hasSetTextAction()).performTextReplacement("/hello roses")
        rule.onNodeWithContentDescription("Send").performClick()
        val send = request("chat.send")
        assertEquals("/hello roses", params.getString("text"))
        reply(send, "{}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("/hello roses")).fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithText("Sent").assertDoesNotExist()

        rule.onNodeWithContentDescription("More").performClick()
        rule.onNodeWithText("Copy Agent Address").performClick()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        var copied = ""
        rule.waitUntil(5_000) {
            rule.runOnUiThread { copied = context.getSystemService(android.content.ClipboardManager::class.java)
                .primaryClip?.getItemAt(0)?.text?.toString().orEmpty() }
            copied.contains("brave-otter")
        }
        val address = JSONObject(copied)
        assertEquals(listOf("anvil-agent-address", "t1", "brave-otter"), listOf("type", "terminal", "name").map { address.getString(it) })
        assertEquals(true, address.getString("project").startsWith("anvil-machine://") && address.getString("project").endsWith("/Garden"))
    }

    // An image from the clipboard or the keyboard joins the draft's attachments.
    @Test
    fun pastesAnImageIntoTheDraft() = fakeMachine {
        openPi(features = "\"terminal.list\",\"files.put_temp\"")
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val photo = java.io.File(java.io.File(context.cacheDir, "camera").apply { mkdirs() }, "pasted.png")
        photo.outputStream().use { android.graphics.Bitmap.createBitmap(40, 30, android.graphics.Bitmap.Config.ARGB_8888)
            .compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }
        val uri = androidx.core.content.FileProvider.getUriForFile(context, context.packageName + ".files", photo)
        rule.runOnUiThread {
            context.getSystemService(android.content.ClipboardManager::class.java)
                .setPrimaryClip(android.content.ClipData.newUri(context.contentResolver, "image", uri))
        }
        rule.onNode(hasSetTextAction()).performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.PasteText) { it() }
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("pasted.png").fetchSemanticsNodes().isNotEmpty() }
    }

    // Projects that no desktop Window shows and that run no Terminals fold by their last activity.
    @Test
    fun foldsIdleProjectsAndSearchesThePicker() = fakeMachine {
        val old = System.currentTimeMillis() / 1000 - 90 * 86400
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\",\"loaded\":true},{\"path\":\"Orchard\",\"activity\":$old}]}"
        reply(request("hello"), "{\"level\":\"full\"}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Orchard").assertDoesNotExist()
        rule.onNodeWithText("OLDER").performClick()
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Orchard")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Projects").performClick()
        rule.onNodeWithTag("project search").performTextReplacement("orc")
        rule.waitUntil(5_000) { rule.onAllNodesWithContentDescription("Open files in Garden").fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithContentDescription("Open files in Orchard").assertExists()
    }

    // A dropped connection keeps the last list and says that the link connects again, not a raw error.
    @Test
    fun keepsTheListWhileItReconnects() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\",\"loaded\":true}]}"
        reply(request("hello"), "{\"level\":\"full\"}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        close()
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Reconnecting")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Garden").assertExists()
        rule.onNodeWithText("connection ended", substring = true).assertDoesNotExist()
    }

    @Test
    fun copiesAProjectPathFromItsMenu() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"C:\\\\Garden\"}]}"
        repeated["terminal.list"] = "{\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\",\"agent_app\":\"pi\"}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Garden").performTouchInput { longClick() }
        rule.onNodeWithText("Files").assertExists()
        rule.onNodeWithText("Copy Path").performClick()
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Copied the path")).fetchSemanticsNodes().isNotEmpty() }
    }

    @After
    fun forgetMachine() {
        if (host == null) return
        val store = MachineStore(InstrumentationRegistry.getInstrumentation().targetContext)
        store.save(store.load().filter { it.host != host || it.port.toString() != port })
    }

    @Test
    fun pairsAndShowsTheAgentStatusOfEachProject() {
        pair()
        rule.onNodeWithText("Approve the edit", substring = true).assertExists()
        rule.onNodeWithText("Anvil").assertExists()
        val header = hasText(arguments.getString("project")!!) and hasClickAction()
        rule.onNode(header).performClick()
        rule.onNodeWithText("Approve the edit", substring = true).assertDoesNotExist()
        rule.onNode(header).performClick()
        rule.onNodeWithText("Approve the edit", substring = true).assertExists()
        rule.onNodeWithContentDescription("Projects").performClick()
        rule.onNodeWithContentDescription("Open files in ${arguments.getString("project")}").performClick()
        rule.onNodeWithText("Back").assertExists()
    }

    @Test
    fun opensPiAndReplies() {
        pair()
        rule.onNodeWithText("Approve the edit", substring = true).performClick()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("note.md", substring = true) and hasClickAction()).fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasText("note.md", substring = true) and hasClickAction()).performClick()
        rule.onNodeWithText("note contents").assertExists()
        rule.onNode(hasSetTextAction()).performTextReplacement("Continue")
        rule.onNodeWithContentDescription("Send").performClick()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Received: Continue")).fetchSemanticsNodes().isNotEmpty() }
        rule.onAllNodesWithContentDescription("Copy")[0].performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithContentDescription("Copied").fetchSemanticsNodes().isNotEmpty() }
    }

    private fun pair() {
        assumeTrue("Run through tests/lua/companion/machines.lua", host != null)
        rule.onNodeWithText("Pair a Machine").performClick()
        rule.onNodeWithTag("host").performTextReplacement(host!!)
        rule.onNodeWithTag("port").performTextReplacement(port!!)
        rule.onNodeWithTag("code").performTextReplacement(arguments.getString("code")!!)
        rule.onNodeWithText("Pair").performClick()
        val project = arguments.getString("project")!!
        rule.waitUntil(20_000) { rule.onAllNodes(hasText(project)).fetchSemanticsNodes().isNotEmpty() }
        rule.waitUntil(20_000) {
            rule.onAllNodes(hasText("Approve the edit", substring = true)).fetchSemanticsNodes().isNotEmpty()
        }
    }
}
