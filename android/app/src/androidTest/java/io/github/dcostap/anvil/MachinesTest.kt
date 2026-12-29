package io.github.dcostap.anvil

import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsDisplayed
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
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasTestTag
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
import kotlinx.coroutines.runBlocking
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
    private class Request(val id: Int, val method: String, val params: JSONObject, val payload: ByteArray)

    private inner class FakeMachine(private val socket: java.net.Socket) {
        // Replies to methods that the app repeats, such as the session list. The reader answers them at once, with the
        // reply bytes in `repeatedBytes`.
        val repeated = java.util.concurrent.ConcurrentHashMap<String, String>(mapOf("ping" to "{}"))
        val repeatedBytes = java.util.concurrent.ConcurrentHashMap<String, String>()
        // Reply bytes that depend on the request's parameters. They take the place of `repeatedBytes`.
        val pages = java.util.concurrent.ConcurrentHashMap<String, (JSONObject) -> String>()
        private val queue = java.util.concurrent.LinkedBlockingQueue<Request>()
        var params = JSONObject()
        var payload = ByteArray(0)

        init {
            Thread {
                val input = DataInputStream(socket.getInputStream())
                try {
                    while (true) {
                        assertEquals(MachineFrames.REQUEST, input.readUnsignedByte())
                        val id = input.readInt()
                        val json = ByteArray(input.readInt())
                        val bytes = ByteArray(input.readInt())
                        input.readFully(json); input.readFully(bytes)
                        val body = JSONObject(String(json))
                        val method = body.getString("method")
                        val answer = repeated[method]
                        val params = body.optJSONObject("params") ?: JSONObject()
                        if (answer != null && queue.none { it.method == method })
                            reply(id, answer, pages[method]?.invoke(params) ?: repeatedBytes[method].orEmpty())
                        else queue.put(Request(id, method, params, bytes))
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
                payload = next.payload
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

    private fun fakeMachine(secondMachine: Boolean = false, block: FakeMachine.() -> Unit) {
        val store = MachineStore(InstrumentationRegistry.getInstrumentation().targetContext)
        val original = store.load()
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            server.soTimeout = 30_000
            try {
                val record = MachineRecord(UUID.randomUUID().toString(), "127.0.0.1", server.localPort, "test", "test")
                store.save(if (secondMachine) listOf(record, record.copy(machine = "other", host = "localhost", port = 1)) else listOf(record))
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

    // A Machine gives every Project's sessions with its Projects, in one reply: nothing answers `terminal.list` here.
    // Home keeps the list, so it shows at once after a conversation, before the Machine answers again.
    @Test
    fun listsSessionsInOneReplyAndKeepsThemAfterAConversation() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\",\"sessions\":[{\"id\":\"t1\"," +
            "\"title\":\"π - Plant roses\",\"agent_app\":\"pi\",\"agent_state\":\"idle\"}]}]}"
        repeated["agent_transcript"] = "{}"
        repeatedBytes["agent_transcript"] = "{\"instance\":\"i1\",\"messages\":[]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        fun below(action: String, text: String) = rule.onNodeWithContentDescription(action).fetchSemanticsNode().boundsInRoot.top >
            rule.onNodeWithText(text).fetchSemanticsNode().boundsInRoot.bottom
        assertEquals(BOTTOM_BARS, below("Search", "π - Plant roses"))
        rule.onNodeWithText("π - Plant roses").performClick()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Message Pi")).fetchSemanticsNodes().isNotEmpty() }
        assertEquals(BOTTOM_BARS, below("Back", "Message Pi"))
        // The Machine stops answering the list. Home still shows the last one.
        repeated.remove("projects.list")
        rule.onNodeWithContentDescription("Back").performClick()
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Loading projects").assertDoesNotExist()
    }

    @Test
    fun resumesAnOffloadedConversationOnTap() = fakeMachine {
        reply(request("hello"), """{"level":"full","features":["terminal.list","terminal.revive","terminal.attach"]}""")
        val list = request("projects.list")
        assertEquals(true, params.optBoolean("deferred"))
        repeated["projects.list"] = """{"projects":[{"path":"Garden","sessions":[{"id":"t1","title":"Plant roses","deferred":true}]}]}"""
        reply(list, repeated.getValue("projects.list"))
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Offloaded")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Plant roses").performClick()
        val revive = request("terminal.revive")
        assertEquals("Garden", params.getString("project"))
        assertEquals("t1", params.getString("terminal"))
        repeated["projects.list"] = """{"projects":[{"path":"Garden","sessions":[{"id":"t1","title":"Plant roses","agent_app":"pi"}]}]}"""
        reply(revive, """{"terminal":"t1","pi":true}""")
        val transcript = request("agent_transcript")
        assertEquals("t1", params.getString("terminal"))
        reply(transcript, "{}", """{"instance":"resumed","messages":[]}""")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Message Pi")).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test
    fun retriesAnOffloadedShellAndAttachesToItsOriginalId() = fakeMachine {
        repeated["projects.list"] = """{"projects":[{"path":"Garden","sessions":[{"id":"t2","title":"Seedlings","deferred":true}]}]}"""
        reply(request("hello"), """{"level":"full","features":["terminal.list","terminal.revive","terminal.attach"]}""")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Seedlings")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Seedlings").performClick()
        val first = request("terminal.revive")
        rule.onNodeWithText("Resuming…").assertExists()
        fail(first, "not_loaded", "Open Anvil on the desktop first")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Open Anvil on the desktop first")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Seedlings").performTouchInput { longClick() }
        rule.onNodeWithText("Resume").performClick()
        reply(request("terminal.revive"), """{"terminal":"t2","pi":false}""")
        request("terminal.attach")
        assertEquals("t2", params.getString("id"))
    }

    @Test
    fun explainsWhyViewAccessCannotResumeASession() = fakeMachine {
        repeated["projects.list"] = """{"projects":[{"path":"Garden","sessions":[{"id":"t2","title":"Seedlings","deferred":true}]}]}"""
        reply(request("hello"), """{"level":"view","features":["terminal.list","terminal.revive","terminal.attach"]}""")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Seedlings")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Seedlings").performClick()
        rule.onNodeWithText("Full control", substring = true).assertExists()
    }

    // Sessions that work at the same time keep their places on home, while their activity times trade
    // and their steps change. The Machine lists the most recent first.
    @Test
    fun keepsTheOrderOfSessionsThatWorkTogether() = fakeMachine {
        val now = System.currentTimeMillis() / 1000
        fun list(step: String, roses: Long, tulips: Long) = "{\"projects\":[{\"path\":\"Garden\",\"loaded\":true,\"sessions\":[" +
            listOf("roses" to roses, "tulips" to tulips).sortedByDescending { it.second }.joinToString(",") { (name, time) ->
                "{\"id\":\"$name\",\"title\":\"π - $name\",\"agent_app\":\"pi\",\"agent_state\":\"working\"," +
                    "\"agent_step\":\"$step $name\",\"activity\":$time}"
            } + "]}]}"
        repeated["projects.list"] = list("Reading", now - 20, now - 10)
        repeated["agent_transcript"] = "{}"
        repeatedBytes["agent_transcript"] = "{\"instance\":\"i1\",\"messages\":[]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Reading roses")).fetchSemanticsNodes().isNotEmpty() }
        fun top(text: String) = rule.onNodeWithText(text).fetchSemanticsNode().boundsInRoot.top
        assertEquals(true, top("Reading tulips") < top("Reading roses"))
        repeated["projects.list"] = list("Editing", now, now - 10)
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Editing roses")).fetchSemanticsNodes().isNotEmpty() }
        assertEquals(true, top("Editing tulips") < top("Editing roses"))
    }

    // Home names the Machine that it shows, also when it is the only one and online.
    @Test
    fun namesTheOnlyMachine() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\",\"loaded\":true,\"sessions\":[]}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("127.0.0.1")).fetchSemanticsNodes().isNotEmpty() }
    }

    // A working Pi's title starts with a spinner. The Machine sends one frame of it, so the phone turns it.
    @Test
    fun turnsTheSpinnerOfAWorkingTitle() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\",\"loaded\":true,\"sessions\":[" +
            "{\"id\":\"t1\",\"title\":\"⠋ [3 min] π - roses\",\"agent_app\":\"pi\",\"agent_state\":\"working\"}]}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("[3 min] π - roses", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        val turned = hasText("[3 min] π - roses", substring = true) and !hasText("⠋ [3 min] π - roses")
        rule.waitUntil(5_000) { rule.onAllNodes(turned).fetchSemanticsNodes().isNotEmpty() }
    }

    // Pi's text never folds behind a button. A long message loads its cut parts by itself, past two parts.
    @Test
    fun showsAllOfALongReplyWithoutATap() = fakeMachine {
        pages["agent_transcript"] = { params ->
            when (params.optInt("offset", 0)) {
                0 -> "{\"instance\":\"i1\",\"messages\":[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"First part. \"," +
                    "\"truncated\":true,\"next_offset\":12}]}"
                12 -> "{\"instance\":\"i1\",\"messages\":[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"Second part. \"," +
                    "\"truncated\":true,\"next_offset\":25}]}"
                else -> "{\"instance\":\"i1\",\"messages\":[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"The last sentence.\"}]}"
            }
        }
        openPi()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("The last sentence.", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("First part. Second part. The last sentence.", substring = true).assertExists()
        rule.onNodeWithText("Read more").assertDoesNotExist()
    }

    // A path in Pi's text that the Machine found is a link. A tap opens the file's menu. Open With shows the file
    // while it loads, because a large file takes seconds over the link.
    @Test
    fun opensTheMenuOfAFileThatPiNames() = fakeMachine {
        val asked = java.util.concurrent.atomic.AtomicReference<String>()
        repeated["files.locate"] = "{\"count\":1}"
        pages["files.locate"] = { params ->
            asked.set(params.optString("text"))
            "[{\"text\":\"out/clip.mp4\",\"path\":\"Garden\\\\out\\\\clip.mp4\",\"type\":\"file\",\"size\":30000000}]"
        }
        openPi("[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"out/clip.mp4\"}]", "\"terminal.list\",\"files.locate\"")
        rule.waitUntil(20_000) { asked.get() == "out/clip.mp4" }
        rule.waitForIdle()
        rule.onNodeWithText("out/clip.mp4").performClick()
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Open With")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Download").assertExists()
        rule.onNodeWithText("Open With").performClick()
        val read = request("files.read")
        assertEquals("Garden\\out\\clip.mp4", params.getString("path"))
        rule.waitUntil(5_000) { rule.onAllNodes(hasTestTag("file loading")).fetchSemanticsNodes().isNotEmpty() }
        reply(read, "{\"size\":4}", "clip")
        // Another app takes the file and comes to the front.
        rule.waitUntil(10_000) { rule.activityRule.scenario.state != androidx.lifecycle.Lifecycle.State.RESUMED }
    }

    // A Markdown link shows only its label. A tap opens the menu of the file that its target names.
    @Test
    fun opensTheMenuOfALinkedFile() = fakeMachine {
        val path = "C:/Garden/out/day rain.jpg"
        repeated["files.locate"] = "{\"count\":1}"
        // As the Machine does, find the target only as a quoted path, not inside the Markdown.
        pages["files.locate"] = { params ->
            if ("\"$path\"" !in params.optString("text").lines()) "[]"
            else "[{\"text\":\"$path\",\"path\":\"C:\\\\Garden\\\\out\\\\day rain.jpg\",\"type\":\"file\",\"size\":4}]"
        }
        openPi("[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"- [Daytime rain](C:/Garden/out/day%20rain.jpg)\"}]",
            "\"terminal.list\",\"files.locate\"")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Daytime rain")).fetchSemanticsNodes().isNotEmpty() }
        rule.waitUntil(10_000) {
            rule.onNodeWithText("Daytime rain").performClick()
            rule.onAllNodes(hasText("Open With")).fetchSemanticsNodes().isNotEmpty()
        }
    }

    // A file outside the Projects, such as in a worktree, also links. A note there opens as text, because the Machine
    // takes no change to it.
    @Test
    fun opensAFileOutsideTheProjects() = fakeMachine {
        val asked = java.util.concurrent.atomic.AtomicBoolean()
        repeated["files.locate"] = "{\"count\":1}"
        pages["files.locate"] = { params ->
            asked.set(params.optBoolean("outside"))
            "[{\"text\":\"D:\\\\roses-tooltips\\\\plan.md\",\"path\":\"D:\\\\roses-tooltips\\\\plan.md\",\"type\":\"file\",\"size\":9,\"outside\":true}]"
        }
        openPi("[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"`D:\\\\roses-tooltips\\\\plan.md`\"}]", "\"terminal.list\",\"files.locate\"")
        val path = "D:\\roses-tooltips\\plan.md"
        rule.waitUntil(20_000) { asked.get() && rule.onAllNodes(hasText(path)).fetchSemanticsNodes().isNotEmpty() }
        rule.waitUntil(10_000) {
            rule.onAllNodes(hasText(path))[0].performClick()
            rule.onAllNodes(hasText("Open With")).fetchSemanticsNodes().isNotEmpty()
        }
        rule.onNodeWithText("Copy Relative Path").assertDoesNotExist()
        rule.onNodeWithText("Open").performClick()
        val read = request("files.read")
        assertEquals(path, params.getString("path"))
        assertEquals(true, params.getBoolean("outside"))
        reply(read, "{\"size\":9}", "Red roses")
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Red roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(androidx.compose.ui.test.hasSetTextAction()).assertDoesNotExist()
    }

    // A web link opens in the browser, also from a Machine without `files.locate`.
    @Test
    fun opensAWebLink() = fakeMachine {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val browser = instrumentation.addMonitor(android.content.IntentFilter(android.content.Intent.ACTION_VIEW).apply {
            addDataScheme("https")
            addCategory(android.content.Intent.CATEGORY_BROWSABLE)
        }, android.app.Instrumentation.ActivityResult(0, null), true)
        try {
            openPi("[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"[Rose care](https://example.com/roses)\"}]")
            rule.waitUntil(20_000) { rule.onAllNodes(hasText("Rose care")).fetchSemanticsNodes().isNotEmpty() }
            rule.waitForIdle()
            rule.onNodeWithText("Rose care").performClick()
            rule.waitUntil(5_000) { browser.hits == 1 }
        } finally { instrumentation.removeMonitor(browser) }
    }

    // A Machine with `files.read.range` streams a file: the other app opens at once and reads the parts that it needs.
    @Test
    fun streamsAFileToTheAppThatOpensIt() = fakeMachine {
        val video = "0123456789abcdef".repeat(3 * 65536 / 16 * 16 + 1)
        val offsets = java.util.concurrent.ConcurrentLinkedQueue<Int>()
        repeated["files.locate"] = "{\"count\":1}"
        repeatedBytes["files.locate"] = "[{\"text\":\"out/clip.mp4\",\"path\":\"Garden\\\\out\\\\clip.mp4\",\"type\":\"file\",\"size\":${video.length}}]"
        repeated["files.read"] = "{\"size\":${video.length}}"
        pages["files.read"] = { params ->
            val offset = params.getInt("offset")
            offsets.add(offset)
            video.substring(minOf(offset, video.length), minOf(offset + params.getInt("length"), video.length))
        }
        openPi("[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"out/clip.mp4\"}]",
            "\"terminal.list\",\"files.locate\",\"files.read.range\"")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("out/clip.mp4")).fetchSemanticsNodes().isNotEmpty() }
        rule.waitForIdle()
        rule.onNodeWithText("out/clip.mp4").performClick()
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Open With")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Open With").performClick()
        rule.waitUntil(10_000) { rule.activityRule.scenario.state != androidx.lifecycle.Lifecycle.State.RESUMED }

        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val link = Swarm.of(context).links.single()
        val uri = runBlocking { MachineFiles.open(context, link, "Garden\\out\\clip.mp4") }
        offsets.clear()
        val read = context.contentResolver.openInputStream(uri)!!.use { String(it.readBytes()) }
        assertEquals(video, read)
        // Each part comes on its own. Photos can read too, so the order and count can differ.
        assertEquals(true, offsets.containsAll(listOf(0, 1 shl 20, 2 shl 20, 3 shl 20)))
    }

    // A download shows its progress in a bar that leaves the conversation usable. Back stops it.
    @Test
    fun showsTheProgressOfADownloadAndBackStopsIt() = fakeMachine {
        repeated["files.locate"] = "{\"count\":1}"
        repeatedBytes["files.locate"] = "[{\"text\":\"out/clip.mp4\",\"path\":\"Garden\\\\out\\\\clip.mp4\",\"type\":\"file\",\"size\":3145728}]"
        openPi("[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"out/clip.mp4\"}]",
            "\"terminal.list\",\"files.locate\",\"files.read.range\"")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("out/clip.mp4")).fetchSemanticsNodes().isNotEmpty() }
        rule.waitForIdle()
        rule.onNodeWithText("out/clip.mp4").performClick()
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Download")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Download").performClick()
        val first = request("files.read")
        assertEquals(0, params.getInt("offset"))
        reply(first, "{\"size\":3145728}", "x".repeat(1 shl 20))
        request("files.read")
        assertEquals(1 shl 20, params.getInt("offset"))
        rule.waitUntil(5_000) { rule.onAllNodes(hasText(" / ", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Message Pi").assertExists()
        rule.activityRule.scenario.onActivity { it.onBackPressedDispatcher.onBackPressed() }
        rule.waitUntil(5_000) { rule.onAllNodes(hasTestTag("file loading")).fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithText("Message Pi").assertExists()
    }

    // A Machine without `files.locate` gives no links, so a tap on a path does nothing.
    @Test
    fun showsAPathAsTextWithoutFilesLocate() = fakeMachine {
        openPi("[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"out/clip.mp4\"}]")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("out/clip.mp4")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("out/clip.mp4").performClick()
        rule.waitForIdle()
        rule.onNodeWithText("Open With").assertDoesNotExist()
    }

    // A page caps an entry with a large tool call and gives it no offsets. When the page cuts its text before the call,
    // the text reads the whole entry again by itself.
    @Test
    fun showsTheTextOfACappedEntry() = fakeMachine {
        pages["agent_transcript"] = { params ->
            if (params.has("entry_id")) "{\"instance\":\"i1\",\"messages\":[{\"id\":\"m1\",\"role\":\"assistant\"," +
                "\"text\":\"First part. The last sentence.\"}]}"
            else "{\"instance\":\"i1\",\"messages\":[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"First part. \"," +
                "\"truncated\":true,\"capped\":true}]}"
        }
        openPi()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("The last sentence.", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Read more").assertDoesNotExist()
    }

    // When a cut tool call ends a capped entry, its text is whole. The phone does not read the large call unasked.
    @Test
    fun leavesACutToolCallToItsRow() = fakeMachine {
        val reads = java.util.concurrent.atomic.AtomicInteger()
        pages["agent_transcript"] = { params ->
            if (params.has("entry_id")) reads.incrementAndGet()
            "{\"instance\":\"i1\",\"messages\":[{\"id\":\"a1\",\"role\":\"assistant\",\"text\":\"Writing it.\\n" +
                "→ write {\\\"path\\\":\\\"big.txt\\\",\\\"content\\\":\\\"aaaa…\",\"truncated\":true,\"capped\":true," +
                "\"tool_call_ids\":[\"c1\"]}]}"
        }
        openPi()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Writing it.", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        Thread.sleep(2000)
        rule.waitForIdle()
        assertEquals(0, reads.get())
    }

    // A Pi on this Machine can work on another person's PC. The phone talks to it, but this Machine has none of its files.
    @Test
    fun followsAPiThatWorksOnAnotherMachineWithoutOfferingItsFiles() = fakeMachine {
        val key = "anvil-machine://322b1bc1741815de/C:\\Users\\Ann\\Downloads"
        val projects = JSONObject().put("projects", org.json.JSONArray().put(JSONObject().put("path", key)
            .put("machine_name", "ANN-PC").put("sessions", org.json.JSONArray().put(JSONObject().put("id", "t1")
                .put("title", "π - Sort photos").put("agent_app", "pi").put("agent_state", "idle"))))).toString()
        repeated["agent_transcript"] = "{}"
        repeatedBytes["agent_transcript"] =
            "{\"instance\":\"i1\",\"messages\":[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"Sorted into out/photos.png\"}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\",\"pi.new\",\"terminal.start\",\"files.locate\"]}")
        // A Machine gives these Projects only to a Client that asks for them.
        val list = request("projects.list")
        assertEquals(true, params.optBoolean("machines"))
        repeated["projects.list"] = projects
        reply(list, projects)
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Downloads @ ANN-PC")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Downloads @ ANN-PC").performTouchInput { longClick() }
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Copy Path")).fetchSemanticsNodes().isNotEmpty() }
        for (action in listOf("New Pi", "New Terminal", "Files")) rule.onNodeWithText(action).assertDoesNotExist()
        rule.onNodeWithText("Copy Path").performClick()
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Copy Path")).fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithText("π - Sort photos").performClick()
        // The path is on the other Machine, so the phone asks this one for no file: any such request fails `request`.
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Sorted into", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Files").assertDoesNotExist()
        rule.onNode(hasSetTextAction()).performTextReplacement("Thanks")
        tapSend()
        request("chat.send")
        assertEquals(key, params.getString("project"))
        assertEquals("t1", params.getJSONObject("recipient").getString("terminal"))
    }

    // A fold of a Project that the desktop shows goes to the desktop Sidebar, and the next list keeps it.
    @Test
    fun foldsAProjectOnTheDesktop() = fakeMachine {
        fun list(collapsed: Boolean) = "{\"projects\":[{\"path\":\"Garden\",\"loaded\":true,\"collapsed\":$collapsed," +
            "\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\",\"agent_app\":\"pi\",\"agent_state\":\"idle\"}]}]}"
        repeated["projects.list"] = list(false)
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\",\"projects.fold\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Garden").performClick()
        val fold = request("projects.fold")
        assertEquals(listOf("Garden", "true"), listOf(params.getString("project"), params.getBoolean("collapsed").toString()))
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isEmpty() }
        repeated["projects.list"] = list(true)
        reply(fold, "{}")
        Thread.sleep(3000)
        rule.onNodeWithText("π - Plant roses").assertDoesNotExist()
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

    // An agent reads and types in a shell through its address. An unloaded shell has none, as on the desktop.
    @Test
    fun copiesTheTerminalAddressOfARunningShell() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\"}]}"
        repeated["terminal.list"] = "{\"sessions\":[{\"id\":\"t2\",\"title\":\"npm run dev\"}," +
            "{\"id\":\"t3\",\"title\":\"Seedlings\",\"deferred\":true}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("npm run dev")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Seedlings").performTouchInput { longClick() }
        rule.onNodeWithText("Resume").assertExists()
        rule.onNodeWithText("Copy Terminal Address").assertDoesNotExist()
        InstrumentationRegistry.getInstrumentation().sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Resume")).fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithText("npm run dev").performTouchInput { longClick() }
        rule.onNodeWithText("Copy Agent Address").assertDoesNotExist()
        rule.onNodeWithText("Copy Terminal Address").performClick()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        var copied = ""
        rule.waitUntil(5_000) {
            rule.runOnUiThread { copied = context.getSystemService(android.content.ClipboardManager::class.java)
                .primaryClip?.getItemAt(0)?.text?.toString().orEmpty() }
            copied.contains("anvil-terminal-address")
        }
        val address = JSONObject(copied)
        assertEquals(listOf("t2", "npm run dev"), listOf("terminal", "title").map { address.getString(it) })
        assertEquals(true, address.getString("project").startsWith("anvil-machine://") && address.getString("project").endsWith("/Garden"))
        assertEquals(false, address.has("name"))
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

    // New Pi asks the Machine to open Pi on the desktop, then opens the new conversation while Pi connects. The user can
    // write and send while Pi starts. The message and the draft go to Pi's conversation when Pi reports it.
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
        val read = request("agent_transcript")
        rule.onNode(hasSetTextAction()).performTextReplacement("Plant tulips")
        tapSend()
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Waiting for Pi")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasSetTextAction()).performTextReplacement("And daisies")
        // The link also asks for the conversation while the message waits.
        val asked = request("agent_read")
        repeated["agent_transcript"] = "{}"
        repeatedBytes["agent_transcript"] = "{\"instance\":\"i9\",\"messages\":[]}"
        reply(read, "{}", "{\"instance\":\"i9\",\"messages\":[]}")
        reply(asked, "{}", "{\"instance\":\"i9\"}")
        val send = request("chat.send")
        assertEquals("Plant tulips", params.getString("text"))
        assertEquals("i9", params.getJSONObject("recipient").getString("instance"))
        reply(send, "{}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Sent")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasSetTextAction()).assert(hasText("And daisies"))
    }

    // A sent message shows at the bottom at once. A refusal keeps it with Retry, and Pi's transcript replaces it.
    @Test
    fun showsASentMessageAtOnceAndRetriesARefusal() = fakeMachine {
        openPi()
        rule.onNode(hasSetTextAction()).performTextReplacement("Water the roses")
        tapSend()
        rule.onNodeWithText("Water the roses").assertExists()
        val first = request("chat.send")
        assertEquals("Water the roses", params.getString("text"))
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val saved = DraftFiles(draftFolder(context, MachineStore(context).load().single().machine)).load { false }
        val pending = saved.getValue("t1").restore().unconfirmed.single()
        assertEquals("i1", pending.instance)
        assertEquals("Water the roses", pending.message.text)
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

    // While the user was away, Pi wrote more than a page after the sent message. A search finds the message, so it
    // leaves the outbox.
    @Test
    fun findsASentMessageOlderThanTheFirstPage() = fakeMachine {
        openPi()
        rule.onNode(hasSetTextAction()).performTextReplacement("Water the roses")
        tapSend()
        reply(request("chat.send"), "{}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Sent")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Back").performClick()
        val now = java.time.Instant.now()
        pages["agent_transcript"] = { params ->
            when {
                params.has("query") -> "{\"instance\":\"i1\",\"messages\":[{\"id\":\"m1\",\"role\":\"user\"," +
                    "\"text\":\"Water the roses\",\"timestamp\":\"$now\"}]}"
                params.has("before") -> "{\"instance\":\"i1\",\"messages\":[]}"
                else -> "{\"instance\":\"i1\",\"next_before\":\"m2\",\"messages\":[{\"id\":\"m2\",\"role\":\"assistant\"," +
                    "\"text\":\"The roses have water\",\"timestamp\":\"$now\"}]}"
            }
        }
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("π - Plant roses").performClick()
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("The roses have water")).fetchSemanticsNodes().isNotEmpty() }
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Sent")).fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithText("Water the roses").assertDoesNotExist()
    }

    // Pi started a new conversation in the Terminal. The screen follows it, without an error. The draft stays, and a
    // message that the old conversation refused goes back in the composer before it.
    @Test
    fun followsPiToItsNewConversation() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\"}]}"
        repeated["terminal.list"] = "{\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\",\"agent_app\":\"pi\",\"agent_state\":\"idle\"}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("π - Plant roses").performClick()
        reply(request("agent_transcript"), "{}", "{\"instance\":\"i1\",\"messages\":[{\"id\":\"m1\",\"role\":\"assistant\",\"text\":\"Old plan\"}]}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Old plan")).fetchSemanticsNodes().isNotEmpty() }
        val stale = request("agent_transcript")
        assertEquals("i1", params.optString("instance"))
        rule.onNode(hasSetTextAction()).performTextReplacement("Water the roses")
        tapSend()
        fail(request("chat.send"), "replaced", "Instance i1 is not this Terminal's current Pi conversation (i2)")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Retry")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasSetTextAction()).performTextReplacement("Plant tulips")
        fail(stale, "replaced", "Instance i1 is not this Terminal's current Pi conversation (i2)")
        reply(request("agent_transcript"), "{}", "{\"instance\":\"i2\",\"messages\":[{\"id\":\"n1\",\"role\":\"assistant\",\"text\":\"New plan\"}]}")
        assertEquals(false, params.has("instance"))
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("New plan")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Old plan").assertDoesNotExist()
        rule.onNodeWithText("current Pi conversation", substring = true).assertDoesNotExist()
        rule.onNode(hasSetTextAction()).assert(hasText("Water the roses\n\nPlant tulips"))
    }

    @Test
    fun keepsReplyControlsWhenSteeringStartsMoreWork() = fakeMachine {
        val answer = "The roses are ready."
        val time = java.time.Instant.now()
        val clock = android.text.format.DateFormat.getTimeFormat(InstrumentationRegistry.getInstrumentation().targetContext)
        val entries = """[{"id":"a","role":"assistant","text":"$answer","timestamp":"$time","stop_reason":"stop"},
            {"id":"b","role":"custom","custom_type":"anvil-steering","text":"Check again"},
            {"id":"c","role":"assistant","text":"Checking.\n→ read {\"path\":\"garden\"}","stop_reason":"toolUse"}]"""
        pages["agent_transcript"] = { """{"instance":"i1","active_turn":true,"messages":$entries}""" }
        openPi(features = "\"terminal.list\",\"audio.speak\",\"audio.cancel\"")
        rule.waitUntil(10000) { rule.onAllNodes(hasText("Checking.")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText(clock.format(java.util.Date.from(time))).assertExists()
        rule.onNodeWithContentDescription("Copy").assertExists()
        rule.onNodeWithContentDescription("Read aloud").performClick()
        val speech = request("audio.speak")
        assertEquals(answer, payload.decodeToString().trim())
        fail(speech, "audio_failed", "Cannot generate speech")
        rule.waitUntil(10000) { SpeechService.current == null }
    }

    @Test
    fun readsOnlyTheReplyAndReplaysItFromCache() = fakeMachine {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val notifications = context.getSystemService(android.app.NotificationManager::class.java)
        if (android.os.Build.VERSION.SDK_INT >= 33)
            InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        val text = "**Done**. See [the report](https://example.com).\n\n```c\n" + "private code\n".repeat(60) + "```"
        openPi("""[{"id":"a","role":"user","text":"prompt"},{"id":"b","role":"assistant","text":${JSONObject.quote(text)}}]""",
            "\"terminal.list\",\"audio.speak\",\"audio.cancel\"")
        fun waitFor(name: String) = rule.waitUntil(15000) { rule.onAllNodesWithContentDescription(name).fetchSemanticsNodes().isNotEmpty() }
        fun tap(name: String) { waitFor(name); rule.onNodeWithContentDescription(name).performClick() }
        tap("Read aloud")
        val first = request("audio.speak")
        assertEquals("Done. See the report.", payload.decodeToString().trim())
        val token = params.getString("token")
        tap("Stop reading")
        val cancel = request("audio.cancel")
        assertEquals(token, params.getString("token"))
        reply(cancel, "{}")
        fail(first, "cancelled", "Stopped")
        tap("Read aloud")
        fail(request("audio.speak"), "quota", "Speech quota reached")
        rule.waitUntil(10000) { rule.onAllNodes(hasText("Speech quota reached")).fetchSemanticsNodes().isNotEmpty() }
        tap("Read aloud")
        val size = 16000 * 20
        val wav = java.nio.ByteBuffer.allocate(44 + size).order(java.nio.ByteOrder.LITTLE_ENDIAN).apply {
            put("RIFF".toByteArray()); putInt(size + 36); put("WAVEfmt ".toByteArray()); putInt(16)
            putShort(1); putShort(1); putInt(8000); putInt(16000); putShort(2); putShort(16); put("data".toByteArray()); putInt(size)
        }
        val speech = request("audio.speak")
        rule.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.CREATED)
        reply(speech, "{}", wav.array())
        fun session() = notifications.activeNotifications.firstNotNullOfOrNull {
            it.notification.extras.getParcelable<android.media.session.MediaSession.Token>(android.app.Notification.EXTRA_MEDIA_SESSION)
        }?.let { android.media.session.MediaController(context, it) }
        rule.waitUntil(15000) { session()?.playbackState?.state == android.media.session.PlaybackState.STATE_PLAYING }
        val controller = session()!!
        controller.transportControls.pause()
        rule.waitUntil(10000) { controller.playbackState?.state == android.media.session.PlaybackState.STATE_PAUSED }
        controller.transportControls.seekTo(5000L)
        rule.waitUntil(10000) { controller.playbackState?.position == 5000L }
        rule.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.RESUMED)
        tap("Playback speed")
        rule.onNodeWithText("1.5×").performClick()
        rule.onNodeWithContentDescription("Resume reading").assertExists()
        assertEquals(5000L, controller.playbackState?.position)
        tap("Resume reading")
        rule.waitUntil(10000) { controller.playbackState?.playbackSpeed == 1.5f }
        tap("Playback speed")
        rule.onNodeWithText("0.75×").performClick()
        rule.waitUntil(10000) { controller.playbackState?.playbackSpeed == 0.75f }
        tap("Pause reading")
        tap("Resume reading")
        tap("Stop reading")
        tap("Read aloud")
        waitFor("Pause reading")
        rule.waitUntil(10000) { session()?.playbackState?.playbackSpeed == 0.75f }
        session()!!.transportControls.setPlaybackSpeed(1f)
        rule.waitUntil(10000) { session()?.playbackState?.playbackSpeed == 1f }
        rule.onNodeWithText("1×").assertExists()
        tap("Stop reading")
    }

    @Test
    fun hidesSpeechOnMachinesWithoutIt() = fakeMachine {
        openPi("""[{"id":"a","role":"assistant","text":"Done."}]""")
        rule.waitUntil(10000) { rule.onAllNodes(hasText("Done.")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Read aloud").assertDoesNotExist()
    }

    private fun allowRecording() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        instrumentation.uiAutomation.grantRuntimePermission(context.packageName, android.Manifest.permission.RECORD_AUDIO)
        if (android.os.Build.VERSION.SDK_INT >= 33)
            instrumentation.uiAutomation.grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
    }

    @Test
    fun keepsRecordedAudioWhenTheServiceStopsUnexpectedly() {
        allowRecording()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val folder = context.recordings()
        val previous = folder.listFiles().orEmpty().toSet()
        val audio = context.getSystemService(android.media.AudioManager::class.java)
        val changes = java.util.concurrent.ConcurrentLinkedQueue<Int>()
        val music = android.media.AudioFocusRequest.Builder(android.media.AudioManager.AUDIOFOCUS_GAIN)
            .setOnAudioFocusChangeListener { changes.add(it) }.build()
        assertEquals(android.media.AudioManager.AUDIOFOCUS_REQUEST_GRANTED, audio.requestAudioFocus(music))
        try {
            rule.onNodeWithContentDescription("Record audio").performClick()
            rule.waitUntil(20000) { (RecordingService.take?.elapsed ?: 0) > 2500 }
            assertEquals(android.media.AudioManager.AUDIOFOCUS_LOSS_TRANSIENT, changes.poll())
            context.stopService(android.content.Intent(context, RecordingService::class.java))
            rule.waitUntil(20000) { RecordingService.take == null && changes.isNotEmpty() }
            assertEquals(android.media.AudioManager.AUDIOFOCUS_GAIN, changes.poll())
            val saved = folder.listFiles().orEmpty().filter { it !in previous && it.name.matches(recordingName) && it.length() > 0 }
            assertEquals(1, saved.size)
            val media = android.media.MediaExtractor()
            try {
                media.setDataSource(saved.single().path)
                val track = media.getTrackFormat(0)
                assertEquals("audio/opus", track.getString(android.media.MediaFormat.KEY_MIME))
                assertEquals(1, track.getInteger(android.media.MediaFormat.KEY_CHANNEL_COUNT))
                assertEquals("ogg", saved.single().extension)
            } finally { media.release() }
        } finally {
            audio.abandonAudioFocusRequest(music)
            context.stopService(android.content.Intent(context, RecordingService::class.java))
            folder.listFiles().orEmpty().filterNot { it in previous }.forEach { it.delete() }
        }
    }

    @Test
    fun recordsOfflineAndPlaysTheSavedNotificationInsideAnvil() {
        allowRecording()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val folder = context.recordings()
        val previous = folder.listFiles().orEmpty().toSet()
        val notifications = context.getSystemService(android.app.NotificationManager::class.java)
        fun action(title: String) = notifications.activeNotifications.flatMap { it.notification.actions.orEmpty().toList() }
            .firstOrNull { it.title.toString() == title }
        try {
            rule.onNodeWithContentDescription("Record audio").performClick()
            rule.waitUntil(20000) { rule.onAllNodesWithContentDescription("Pause recording").fetchSemanticsNodes().isNotEmpty() }
            rule.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.CREATED)
            rule.waitUntil(20000) { action("Stop") != null && (RecordingService.take?.elapsed ?: 0) > 2500 }
            action("Stop")!!.actionIntent.send()
            rule.waitUntil(20000) { action("Play") != null && action("Attach") != null }
            rule.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.RESUMED)
            action("Play")!!.actionIntent.send()
            rule.waitUntil(20000) { rule.onAllNodesWithContentDescription("Pause playback").fetchSemanticsNodes().isNotEmpty() }
            rule.onNodeWithContentDescription("Pause playback").performClick()
            rule.onNodeWithContentDescription("Recording actions").performClick()
            rule.onNodeWithText("Delete").performClick()
            rule.onNodeWithText("Delete").performClick()
            rule.waitUntil(10000) { folder.listFiles().orEmpty().all { it in previous } }
        } finally {
            if (RecordingService.take != null) RecordingService.control(context, RecordingService.STOP)
            folder.listFiles().orEmpty().filterNot { it in previous }.forEach { it.delete() }
        }
    }

    @Test
    fun recordsAcrossScreensAndTranscribesOnlyIntoTheDraft() = fakeMachine {
        allowRecording()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val folder = java.io.File(context.filesDir, "recordings")
        val previous = folder.listFiles().orEmpty().toSet()
        try {
            openPi(features = "\"terminal.list\",\"files.put_temp\",\"audio.input\",\"audio.attach\",\"audio.transcribe\",\"audio.cancel\"")
            rule.onNodeWithContentDescription("Record audio").performClick()
            rule.waitUntil(10000) { rule.onAllNodesWithContentDescription("Pause recording").fetchSemanticsNodes().isNotEmpty() }
            rule.onNodeWithContentDescription("Back").performClick()
            rule.waitUntil(10000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
            rule.waitForIdle()
            val pause = rule.onNodeWithContentDescription("Pause recording").fetchSemanticsNode().boundsInRoot
            val home = rule.onNodeWithText("π - Plant roses").fetchSemanticsNode().boundsInRoot
            assertEquals(BOTTOM_BARS, pause.top > home.bottom)
            rule.onNodeWithContentDescription("Pause recording").performClick()
            val notifications = context.getSystemService(android.app.NotificationManager::class.java)
            fun action(title: String) = notifications.activeNotifications.flatMap { it.notification.actions.orEmpty().toList() }
                .firstOrNull { it.title.toString() == title }
            rule.waitUntil(10000) { action("Resume") != null }
            action("Resume")!!.actionIntent.send()
            rule.waitUntil(10000) { action("Pause") != null }
            action("Stop")!!.actionIntent.send()
            rule.waitUntil(10000) { RecordingService.take == null && folder.listFiles().orEmpty().any { it !in previous && it.extension == "ogg" } }
            // The composer's microphone started the take, so its conversation opens with the take in the draft.
            rule.waitUntil(10000) { rule.onAllNodes(hasText("Message Pi")).fetchSemanticsNodes().isNotEmpty() }
            rule.waitUntil(10000) { rule.onAllNodesWithContentDescription("Audio actions").fetchSemanticsNodes().isNotEmpty() }
            assertEquals(1, rule.onAllNodesWithContentDescription("Audio actions").fetchSemanticsNodes().size)
            val take = folder.listFiles().orEmpty().single { it !in previous && it.extension == "ogg" }
            rule.onNodeWithContentDescription("Audio actions").performClick()
            rule.onNodeWithText("Transcribe").performClick()
            val first = request("audio.transcribe")
            val token = params.getString("token")
            rule.onNodeWithContentDescription("Cancel transcription").performClick()
            val cancel = request("audio.cancel")
            assertEquals(token, params.getString("token"))
            fail(first, "cancelled", "Audio processing stopped")
            reply(cancel, "{}")
            rule.waitUntil(10000) { rule.onAllNodesWithContentDescription("Cancel transcription").fetchSemanticsNodes().isEmpty() }
            rule.onNodeWithContentDescription("Audio actions").performClick()
            rule.onNodeWithText("Transcribe").performClick()
            fail(request("audio.transcribe"), "audio_failed", "Cannot decode audio")
            rule.waitUntil(10000) { rule.onAllNodes(hasText("Cannot decode audio")).fetchSemanticsNodes().isNotEmpty() }
            rule.onNodeWithContentDescription("Audio actions").performClick()
            rule.onNodeWithText("Transcribe").performClick()
            val job = request("audio.transcribe")
            rule.onNode(hasSetTextAction()).performTextReplacement("Keep this")
            reply(job, "{}", "Buenos días")
            rule.waitUntil(10000) { rule.onAllNodes(hasText("Keep this\n\nBuenos días")).fetchSemanticsNodes().isNotEmpty() }
            rule.onNodeWithContentDescription("Audio actions").assertDoesNotExist()
            rule.onNodeWithContentDescription("Attach").performClick()
            rule.onNodeWithText("Recordings").performClick()
            rule.waitUntil(10000) { rule.onAllNodes(hasText("Just now")).fetchSemanticsNodes().isNotEmpty() }
            rule.onNodeWithText("Just now").performClick()
            rule.waitUntil(10000) { rule.onAllNodesWithContentDescription("Audio actions").fetchSemanticsNodes().isNotEmpty() }
            tapSend()
            // The Machine converts the Ogg to an MP3 with the same base name.
            val mp3 = take.nameWithoutExtension + ".mp3"
            reply(request("audio.attach"), """{"path":"/tmp/anvil-pastes/a/$mp3"}""")
            val send = request("chat.send")
            assertEquals("Keep this\n\nBuenos días\n\n@\"/tmp/anvil-pastes/a/$mp3\"", params.getString("text"))
            reply(send, "{}")
            // Pi's entry names the Machine's MP3. The phone plays its own Ogg.
            val label = "[Audio: $mp3 #0123456789ab]"
            val entry = JSONObject().put("id", "u1").put("role", "user").put("text", "Keep this\n\nBuenos días\n\n$label")
                .put("timestamp", java.time.Instant.now().toString())
            repeatedBytes["agent_transcript"] = JSONObject().put("instance", "i1").put("messages", org.json.JSONArray().put(entry)).toString()
            rule.waitUntil(20000) { rule.onAllNodes(hasText("Sent")).fetchSemanticsNodes().isEmpty() &&
                rule.onAllNodes(hasText("Keep this\n\nBuenos días")).fetchSemanticsNodes().isNotEmpty() }
            rule.onNodeWithContentDescription("Play recording").performClick()
            rule.waitUntil(10000) { rule.onAllNodesWithContentDescription("Pause playback").fetchSemanticsNodes().isNotEmpty() }
            rule.onNodeWithContentDescription("Pause playback").performClick()
        } finally { folder.listFiles().orEmpty().filterNot { it in previous }.forEach { it.delete() } }
    }

    @Test
    fun keepsTheMachineUntilTheBackgroundTranscriptReachesTheDraft() = fakeMachine {
        openPi(features = "\"terminal.list\",\"files.put_temp\",\"audio.transcribe\"")
        val swarm = Swarm.of(InstrumentationRegistry.getInstrumentation().targetContext)
        val link = swarm.links.first()
        rule.runOnIdle { link.attach("t1", Attachment("voice", "note.wav", "audio/wav", byteArrayOf(1, 2))) }
        rule.onNodeWithContentDescription("Audio actions").performClick()
        rule.onNodeWithText("Transcribe").performClick()
        val job = request("audio.transcribe")
        rule.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.CREATED)
        try {
            rule.runOnUiThread { swarm.connect(); assertEquals(LinkState.Online, link.state) }
            reply(job, "{}", "Still here")
            rule.waitUntil(20000) { link.state != LinkState.Online }
            rule.runOnUiThread { assertEquals("Still here", link.draft("t1")); assertEquals(0, link.attachments("t1").size) }
        } finally { rule.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.RESUMED) }
    }

    @Test
    fun showsTheAudioSendBeforeTheUploadFinishes() = fakeMachine {
        val history = (1..20).joinToString(",") { """{"id":"u$it","role":"user","text":"Question $it"}""" }
        openPi("[$history]", "\"terminal.list\",\"files.put_temp\",\"audio.input\",\"audio.attach\"")
        val link = Swarm.of(InstrumentationRegistry.getInstrumentation().targetContext).links.first()
        rule.runOnIdle {
            link.attach("t1", Attachment("take", "voice-123.ogg", "audio/ogg", ByteArray(4 * 1024 * 1024)))
            link.chat("t1").list.requestScrollToItem(14)
        }
        rule.waitUntil(10000) { rule.onAllNodesWithContentDescription("Newest messages").fetchSemanticsNodes().isNotEmpty() }
        rule.waitForIdle()
        rule.mainClock.autoAdvance = false
        try {
            tapSend()
            repeat(2) { rule.mainClock.advanceTimeByFrame() }
            rule.onNodeWithContentDescription("Audio actions").assertDoesNotExist()
            rule.onNodeWithText("Sending").assertIsDisplayed()
            rule.onNodeWithText("Sent").assertDoesNotExist()
        } finally { rule.mainClock.autoAdvance = true }
        val upload = request("audio.attach")
        rule.onNode(hasSetTextAction()).performTextReplacement("Next question")
        fail(upload, "forbidden", "Denied")
        rule.waitUntil(10000) { rule.onAllNodes(hasText("Edit")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Edit").performClick()
        rule.onNodeWithContentDescription("Audio actions").assertExists()
        rule.onNode(hasSetTextAction()).assert(hasText("Next question"))
    }

    @Test
    fun sendsNativeAudioWithoutAnEncoder() = fakeMachine {
        openPi(features = "\"terminal.list\",\"files.put_temp\",\"audio.input\"")
        val link = Swarm.of(InstrumentationRegistry.getInstrumentation().targetContext).links.first()
        rule.runOnIdle {
            link.edit("t1", "Listen")
            link.attach("t1", Attachment("sound", "talk.mp3", "audio/mpeg", byteArrayOf(1, 2, 3)))
        }
        tapSend()
        reply(request("files.put_temp"), """{"path":"/tmp/anvil-pastes/a/talk.mp3"}""")
        val send = request("chat.send")
        assertEquals("Listen\n\n@\"/tmp/anvil-pastes/a/talk.mp3\"", params.getString("text"))
        reply(send, "{}")
    }

    @Test
    fun sendsTheOriginalWhenConversionFailsOrIsBusy() = fakeMachine {
        openPi(features = "\"terminal.list\",\"files.put_temp\",\"audio.input\",\"audio.attach\"")
        val link = Swarm.of(InstrumentationRegistry.getInstrumentation().targetContext).links.first()
        val files = mapOf("busy" to "busy.m4a", "audio_failed" to "audio_failed.ogg")
        rule.runOnIdle {
            for ((id, name) in files) link.attach("t1", Attachment(id, name, if (name.endsWith(".ogg")) "audio/ogg" else "audio/mp4", byteArrayOf(1, 2)))
        }
        tapSend()
        for ((error, name) in files) {
            fail(request("audio.attach"), error, "Cannot convert")
            val upload = request("files.put_temp")
            assertEquals(name, params.getString("name"))
            reply(upload, """{"path":"/tmp/anvil-pastes/a/$name"}""")
        }
        val send = request("chat.send")
        assertEquals(files.values.joinToString("\n\n") { "@\"/tmp/anvil-pastes/a/$it\"" }, params.getString("text"))
        reply(send, "{}")
    }

    @Test
    fun sendsAudioAsAnOrdinaryFileWithoutThePiExtension() = fakeMachine {
        openPi(features = "\"terminal.list\",\"files.put_temp\"")
        val link = Swarm.of(InstrumentationRegistry.getInstrumentation().targetContext).links.first()
        rule.runOnIdle { link.attach("t1", Attachment("sound", "talk.mp3", "audio/mpeg", byteArrayOf(1, 2, 3))) }
        rule.onNodeWithContentDescription("Audio actions").performClick()
        rule.onNodeWithText("Transcribe").assertDoesNotExist()
        InstrumentationRegistry.getInstrumentation().sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
        tapSend()
        reply(request("files.put_temp"), """{"path":"/tmp/anvil-pastes/a/talk.mp3"}""")
        val send = request("chat.send")
        assertEquals("/tmp/anvil-pastes/a/talk.mp3", params.getString("text"))
        reply(send, "{}")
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
        tapSend()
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

    @Test
    fun keepsRunningCommandsPinnedAfterAnInterruptedWait() = fakeMachine {
        val running = java.util.concurrent.atomic.AtomicBoolean(true)
        val history = (1..15).joinToString(",") { """{"id":"u$it","role":"user","text":"Question $it"}""" }
        pages["agent_transcript"] = { args ->
            val details = if (args.optString("background") == "bg-3")
                ""","command":"npm test","cwd":"Garden","preview":"42 passed"""" else ""
            val jobs = if (!running.get() || !args.has("background")) "" else
                ""","background":[{"id":"bg-3","title":"Running tests","elapsed_ms":42000$details},{"id":"bg-4","title":"Server","elapsed_ms":5000}]"""
            """{"instance":"i1","messages":[$history,
                {"id":"c","role":"assistant","text":"→ bash_bg_wait {\"ids\":[\"bg-3\"]}","tool_call_ids":["wait"]},
                {"id":"r","role":"toolResult","tool_name":"bash_bg_wait","tool_call_id":"wait","interrupted":"steer","text":"Still running"}]$jobs}"""
        }
        openPi(features = "\"terminal.list\",\"pi.background\"")
        rule.waitUntil(10000) { rule.onAllNodes(hasText("bash_bg_wait")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Wait interrupted").assertExists()
        rule.onNodeWithText("Running tests").assertIsDisplayed()
        rule.runOnIdle { Swarm.of(rule.activity).links.first().chat("t1").list.requestScrollToItem(10) }
        rule.waitUntil(10000) { rule.onAllNodesWithContentDescription("Newest messages").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Running tests").performClick()
        rule.waitUntil(10000) { rule.onAllNodes(hasText("42 passed")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("npm test").assertExists()
        rule.onNodeWithText("bg-3").assertExists()
        running.set(false)
        rule.waitUntil(10000) { rule.onAllNodes(hasText("Running tests")).fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithText("42 passed").assertDoesNotExist()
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

    @Test
    fun switchingMachinesClosesHomeSearch() = fakeMachine(secondMachine = true) {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\",\"loaded\":true}]}"
        reply(request("hello"), "{}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Search").performClick()
        rule.onNodeWithTag("home search").performTextReplacement("nothing")
        rule.onNodeWithContentDescription("Machines").performClick()
        rule.onNodeWithText("localhost").performClick()
        rule.onNodeWithTag("home search").assertDoesNotExist()
        rule.onNodeWithContentDescription("Machines").performClick()
        rule.onNodeWithText("127.0.0.1").performClick()
        rule.onNodeWithText("Garden").assertExists()
    }

    // The title names the Machine. Its menu lists the paired Machines and ends with Pair a Machine.
    @Test
    fun switchesAndPairsMachinesFromTheTitle() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\"}]}"
        repeated["terminal.list"] = "{\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\",\"agent_app\":\"pi\"}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("No Machine").assertDoesNotExist()
        rule.onNodeWithContentDescription("Machines").performClick()
        rule.onNodeWithContentDescription("Shown").assertExists()
        rule.onNodeWithText("Pair a Machine").performClick()
        rule.onNodeWithTag("host").assertExists()
    }

    @Test
    fun opensAndClosesALargeCompaction() = fakeMachine {
        val summary = buildString {
            append("## Goal\nKeep the roses.\n\n## Progress\n")
            for (i in 1..240) {
                if (i % 20 == 1) append("\n### Checks $i\n\n")
                append("- [x] **Step $i**: checked `src/roses$i.kt` and verified that watering on schedule works after restarting.\n")
            }
            append("\n1. First line\n   continuation\n2. Last line\n")
            append("\n<modified-files>\nGarden/final.kt\n</modified-files>")
        }
        val history = (1..8).joinToString(",") { """{"id":"u$it","role":"user","text":"Question $it"}""" }
        val page = """{"instance":"i1","messages":[$history,{"id":"c","role":"compaction_summary","tokens_before":362898,"text":${JSONObject.quote(summary)}},{"id":"a","role":"assistant","text":"Done."}]}"""
        pages["agent_transcript"] = { if (it.has("after")) """{"instance":"i1","messages":[]}""" else page }
        repeated["files.locate"] = "{}"
        repeatedBytes["files.locate"] = (1..40).joinToString(",", "[", "]") { """{"text":"src/roses$it.kt","path":"Garden/src/roses$it.kt"}""" }
        openPi(features = "\"terminal.list\",\"files.locate\"")
        rule.waitUntil(10000) { rule.onAllNodes(hasText("Context compacted")).fetchSemanticsNodes().isNotEmpty() }
        rule.waitForIdle()
        val card = rule.onNodeWithText("Context compacted")
        fun top() = card.fetchSemanticsNode().boundsInRoot.top
        val start = top()
        card.performClick()
        assertEquals("Unfolded", start, top(), 2f)
        rule.onNodeWithText("363k tokens before compaction").assertExists()
        rule.onNodeWithText("First line\n   continuation", useUnmergedTree = true).assertExists()
        val last = rule.onNodeWithText("Garden/final.kt", useUnmergedTree = true)
        last.assertExists()
        card.performClick()
        assertEquals("Folded", start, top(), 2f)
        last.assertDoesNotExist()
        card.performClick()
        last.performScrollTo().assertIsDisplayed()
    }

    // A tool row that opens or closes keeps its top in place in each frame, and the rows above it do not move.
    @Test
    fun opensAToolRowWithoutMovingItsTop() = fakeMachine {
        val earlier = (1..12).joinToString(",") { "{\"id\":\"u$it\",\"role\":\"user\",\"text\":\"Question $it\"}," +
            "{\"id\":\"a$it\",\"role\":\"assistant\",\"text\":\"Answer $it\"}" }
        val lines = (1..40).joinToString("\\n") { "rose $it" }
        openPi("[$earlier,{\"id\":\"t1\",\"role\":\"assistant\",\"text\":\"→ bash {\\\"command\\\":\\\"ls\\\"}\",\"tool_call_ids\":[\"c1\"]}," +
            "{\"id\":\"r1\",\"role\":\"toolResult\",\"tool_name\":\"bash\",\"tool_call_id\":\"c1\",\"text\":\"$lines\"}," +
            "{\"id\":\"z1\",\"role\":\"assistant\",\"text\":\"Done.\"}]")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("ls")).fetchSemanticsNodes().isNotEmpty() }
        rule.waitForIdle()
        fun top(text: String) = rule.onNodeWithText(text).fetchSemanticsNode().boundsInRoot.top
        val row = top("bash")
        val above = top("Answer 12")
        for (step in 0..1) {
            rule.mainClock.autoAdvance = false
            rule.onNodeWithText("bash").performClick()
            repeat(30) {
                rule.mainClock.advanceTimeByFrame()
                assertEquals("Row top in frame $it", row, top("bash"), 1.5f)
                assertEquals("Row above in frame $it", above, top("Answer 12"), 1.5f)
            }
            rule.mainClock.autoAdvance = true
            rule.waitForIdle()
            if (step == 0) rule.onNodeWithText("rose 1", substring = true).assertExists() else rule.onNodeWithText("rose 1", substring = true).assertDoesNotExist()
        }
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
        repeatedBytes["agent_transcript"] = page("{\"tokens\":56400,\"window\":400000,\"percent\":14.1,\"auto\":true,\"compacting\":false," +
            "\"limits\":{\"name\":\"Claude\",\"session\":12,\"weekly\":34}}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("14.1%/400k")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Cache miss after 12m idle: 85k tokens re-billed (~\$0.42)").assertExists()
        rule.onNodeWithText("14.1%/400k").performClick()
        rule.onNodeWithText("56k of 400k tokens").assertExists()
        rule.onNodeWithText("5-hour 12%").assertExists()
        rule.onNodeWithText("Weekly 34%").assertExists()
        val button = rule.onNodeWithText("Compact with model").performScrollTo()
        button.performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { get ->
            val layouts = mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
            assertEquals(true, get(layouts))
            val label = layouts.single()
            val last = label.lineCount - 1
            assertEquals(label.layoutInput.text.length, label.getLineEnd(last, visibleEnd = true))
            org.junit.Assert.assertTrue("Label width: ${label.getLineRight(last)} of ${label.size.width}",
                label.getLineRight(last) <= label.size.width + 1)
            org.junit.Assert.assertTrue("Label height: ${label.getLineBottom(last)} of ${label.size.height}",
                label.getLineBottom(last) <= label.size.height + 1)
        }
        button.performClick()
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

    @Test
    fun showsQueuedMessagesAndCompletedCompaction() = fakeMachine {
        openPi()
        repeatedBytes["agent_transcript"] = """{"instance":"i1","messages":[],"active_turn":true,
            "context":{"window":400000,"percent":90.7,"compacting":true}}"""
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Compacting")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Working").assertDoesNotExist()
        rule.onNodeWithText("Compacting").assertIsDisplayed()
        rule.onNodeWithText("90.7%/400k").assertIsDisplayed()
        rule.onNode(hasSetTextAction()).performTextReplacement("Continue the work")
        tapSend()
        reply(request("chat.send"), "{}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Queued until compaction finishes")).fetchSemanticsNodes().isNotEmpty() }
        val now = java.time.Instant.now()
        repeatedBytes["agent_transcript"] = """{"instance":"i1","active_turn":true,"context":{"window":400000,"compacting":false},"messages":[
            {"id":"c","role":"compaction_summary","tokens_before":362898,"text":"## Goal\nKeep the roses.\n\nWater each morning.","timestamp":"$now"},
            {"id":"m","role":"user","text":"Continue the work","timestamp":"$now"}]}"""
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Context compacted")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Compacting").assertDoesNotExist()
        rule.onNodeWithText("Working").assertIsDisplayed()
        rule.onNodeWithText("Queued until compaction finishes").assertDoesNotExist()
        rule.onNodeWithText("Continue the work").assertExists()
        rule.onNodeWithText("Keep the roses.").assertExists()
        rule.onNodeWithText("Context compacted").performClick()
        rule.onNodeWithText("363k tokens before compaction").assertExists()
        rule.onNodeWithText("Water each morning.", substring = true).assertExists()
    }

    // The user scrolls the conversation while Pi finishes its turn. The list stays where the user's finger holds it.
    @Test
    fun keepsTheScrollPositionWhilePiFinishesItsTurn() = fakeMachine {
        val now = java.time.Instant.now()
        fun entry(index: Int) = """{"id":"m$index","role":"assistant","text":"Step $index\n\n${"Water the roses. ".repeat(12)}","timestamp":"$now"}"""
        val earlier = (1..12).joinToString(",") { entry(it) }
        openPi("[$earlier]")
        repeatedBytes["agent_transcript"] = """{"instance":"i1","active_turn":true,"messages":[$earlier]}"""
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Working")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Newest messages").assertDoesNotExist()
        rule.onNodeWithText("Step 12", substring = true).performTouchInput { down(center); moveBy(androidx.compose.ui.geometry.Offset(0f, 400f)) }
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("Newest messages").fetchSemanticsNodes().isNotEmpty() }
        repeatedBytes["agent_transcript"] = """{"instance":"i1","active_turn":false,"messages":[$earlier,${entry(13)}]}"""
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Working")).fetchSemanticsNodes().isEmpty() }
        rule.waitForIdle()
        rule.onNodeWithContentDescription("Newest messages").assertExists()
        rule.onNodeWithText("Step 12", substring = true).performTouchInput { up() }
        rule.waitForIdle()
        rule.onNodeWithContentDescription("Newest messages").assertExists()
    }

    @Test
    fun offersCommandsWithoutDuplicatingTheComposerControls() = fakeMachine {
        openPi(features = "\"terminal.list\",\"pi.models\",\"pi.compact\"")
        reply(request("pi.models"), phoneSetup.replace("\"id\":\"fast\"},", "\"id\":\"deep\"},"))
        repeatedBytes["agent_transcript"] = "{\"instance\":\"i1\",\"messages\":[],\"context\":" +
            "{\"tokens\":56400,\"window\":400000,\"percent\":14.1,\"auto\":true,\"compacting\":false}}"
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("14.1%/400k")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasSetTextAction()).performTextReplacement("/")
        rule.onNodeWithText("/hello").assertExists()
        for (command in listOf("/compact", "/model", "/thinking", "/compact-with-model")) rule.onNodeWithText(command).assertDoesNotExist()
        rule.onNode(hasSetTextAction()).performTextReplacement("/compact keep test results")
        tapSend()
        val send = request("chat.send")
        assertEquals("/compact keep test results", params.getString("text"))
        reply(send, "{}")
    }

    @Test
    fun offersPlainCompactionWithoutTheExtension() = fakeMachine {
        openPi(features = "\"terminal.list\",\"pi.models\",\"pi.compact\"")
        reply(request("pi.models"), phoneSetup.replace("\"compact_with_model\":true", "\"compact_with_model\":false"))
        repeatedBytes["agent_transcript"] = "{\"instance\":\"i1\",\"messages\":[],\"context\":" +
            "{\"tokens\":56400,\"window\":400000,\"percent\":14.1,\"auto\":true,\"compacting\":false}}"
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("14.1%/400k")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithContentDescription("Model: Fast").assertExists()
        rule.onNodeWithText("14.1%/400k").performClick()
        rule.onNodeWithText("Compact").assertExists()
        rule.onNodeWithText("Compact with model").assertDoesNotExist()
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
        tapSend()
        val send = request("chat.send")
        assertEquals("/hello roses", params.getString("text"))
        reply(send, "{}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("/hello roses")).fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithText("Sent").assertDoesNotExist()

        // The conversation's More button opens the menu of home's session row.
        // It opens after the keyboard has closed.
        rule.onNodeWithContentDescription("More").performClick()
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Copy Agent Address")).fetchSemanticsNodes().isNotEmpty() }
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

    // The prompt that a Pi extension predicts shows above an empty draft. A tap puts it in the draft and sends nothing.
    @Test
    fun offersThePredictedPromptForAnEmptyDraft() = fakeMachine {
        val suggestion = java.util.concurrent.atomic.AtomicReference("run the tests")
        val reads = java.util.concurrent.atomic.AtomicInteger()
        pages["agent_transcript"] = {
            reads.incrementAndGet()
            """{"instance":"i1","messages":[],"prompt_suggestion":${JSONObject.quote(suggestion.get())}}"""
        }
        openPi()
        fun offered(text: String) = rule.onAllNodes(hasText(text) and hasSetTextAction().not()).fetchSemanticsNodes().isNotEmpty()
        rule.waitUntil(10_000) { offered("run the tests") }
        rule.onNode(hasSetTextAction()).performTextReplacement("roses")
        rule.waitUntil(5_000) { !offered("run the tests") }
        rule.onNode(hasSetTextAction()).performTextReplacement("")
        rule.waitUntil(5_000) { offered("run the tests") }
        rule.onNodeWithText("run the tests").performClick()
        rule.onNode(hasSetTextAction()).assert(hasText("run the tests"))
        rule.waitUntil(5_000) { !offered("run the tests") }

        // The Machine can still give the old suggestion until Pi starts on the message. It does not come back.
        suggestion.set("commit it")
        tapSend()
        val send = request("chat.send")
        assertEquals("run the tests", params.getString("text"))
        reply(send, "{}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Sent")).fetchSemanticsNodes().isNotEmpty() }
        // The app starts the third read after it has shown the second.
        val before = reads.get()
        rule.waitUntil(15_000) { reads.get() >= before + 3 }
        assertEquals(false, offered("commit it"))
    }

    // A pick keeps the draft after the command.
    @Test
    fun picksPiCommandsFromTheCommandMenu() = fakeMachine {
        openPi(features = "\"terminal.list\",\"pi.models\"")
        reply(request("pi.models"), phoneSetup)
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("Model: Fast").fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasSetTextAction()).performTextReplacement("roses")
        rule.onNodeWithContentDescription("Attach").performClick()
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Commands")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Camera").assertDoesNotExist()
        rule.onNodeWithText("Commands").performClick()
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("/hello")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("/compact").assertExists()
        rule.onNodeWithText("/model").assertDoesNotExist()
        rule.onNodeWithText("Say hello").performClick()
        rule.onNode(hasSetTextAction()).assert(hasText("/hello roses"))
    }

    // The plus button opens its menu over the keyboard. The keyboard stays open, and a tap outside closes the menu.
    @Test
    fun opensTheAttachMenuOverTheKeyboard() = fakeMachine {
        openPi(features = "\"terminal.list\",\"files.put_temp\"")
        rule.onNode(hasSetTextAction()).performTextReplacement("Look at this")
        val decor = rule.activity.window.decorView
        fun keyboard(): Boolean {
            var shown = false
            rule.runOnUiThread { shown = androidx.core.view.ViewCompat.getRootWindowInsets(decor)
                ?.isVisible(androidx.core.view.WindowInsetsCompat.Type.ime()) == true }
            return shown
        }
        rule.waitUntil(10_000) { keyboard() }
        rule.onNodeWithContentDescription("Attach").performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.OnClick)
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Photos")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Camera").assertExists()
        rule.onNodeWithText("Files").assertExists()
        Thread.sleep(1_000)
        assertEquals("The keyboard stays open under the menu", true, keyboard())
        rule.onNode(hasSetTextAction()).assert(hasText("Look at this"))
        // A tap on the draft, through Android's input, as a finger taps. Compose test clicks skip the window system.
        val center = rule.onNode(hasSetTextAction()).fetchSemanticsNode().boundsInWindow.center
        val origin = IntArray(2).also { decor.getLocationOnScreen(it) }
        val (x, y) = origin[0] + center.x to origin[1] + center.y
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val time = android.os.SystemClock.uptimeMillis()
        instrumentation.sendPointerSync(android.view.MotionEvent.obtain(time, time, android.view.MotionEvent.ACTION_DOWN, x, y, 0))
        instrumentation.sendPointerSync(android.view.MotionEvent.obtain(time, time + 50, android.view.MotionEvent.ACTION_UP, x, y, 0))
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Photos")).fetchSemanticsNodes().isEmpty() }
        assertEquals(true, keyboard())
    }

    // Messages go out in order: a text sent while an earlier message uploads its photo waits for that message.
    @Test
    fun sendsMessagesInOrderWhileAPhotoUploads() = fakeMachine {
        openPi(features = "\"terminal.list\",\"files.put_temp\"")
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val photo = java.io.File(java.io.File(context.cacheDir, "camera").apply { mkdirs() }, "first.png")
        photo.outputStream().use { android.graphics.Bitmap.createBitmap(40, 30, android.graphics.Bitmap.Config.ARGB_8888)
            .compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }
        val uri = androidx.core.content.FileProvider.getUriForFile(context, context.packageName + ".files", photo)
        rule.runOnUiThread {
            context.getSystemService(android.content.ClipboardManager::class.java)
                .setPrimaryClip(android.content.ClipData.newUri(context.contentResolver, "image", uri))
        }
        rule.onNode(hasSetTextAction()).performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.PasteText) { it() }
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("first.png").fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasSetTextAction()).performTextReplacement("Look")
        tapSend()
        val upload = request("files.put_temp")
        rule.onNode(hasSetTextAction()).performTextReplacement("Then this")
        tapSend()
        reply(upload, "{\"path\":\"C:\\\\Temp\\\\anvil-pastes\\\\a\\\\first.png\"}")
        val first = request("chat.send")
        assertEquals("Look\n\nC:\\Temp\\anvil-pastes\\a\\first.png", params.getString("text"))
        reply(first, "{}")
        reply(request("chat.send"), "{}")
        assertEquals("Then this", params.getString("text"))
    }

    // A message sent while Pi starts goes out after the user leaves the conversation: the link asks for Pi's
    // conversation itself.
    @Test
    fun sendsAStartupMessageAfterTheUserLeaves() = fakeMachine {
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\"}]}"
        repeated["terminal.list"] = "{\"sessions\":[{\"id\":\"t1\",\"title\":\"π - Plant roses\",\"agent_app\":\"pi\"}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\",\"pi.new\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Garden").performTouchInput { longClick() }
        rule.onNodeWithText("New Pi").performClick()
        reply(request("pi.new"), "{\"terminal\":\"t9\"}")
        rule.waitUntil(10_000) { rule.onAllNodes(hasText("Connecting to Pi")).fetchSemanticsNodes().isNotEmpty() }
        val read = request("agent_transcript")
        rule.onNode(hasSetTextAction()).performTextReplacement("Plant tulips")
        tapSend()
        rule.onNodeWithContentDescription("Back").performClick()
        fail(read, "not_found", "Pi is not connected yet")
        reply(request("agent_read"), "{}", "{\"instance\":\"i9\"}")
        val send = request("chat.send")
        assertEquals("Plant tulips", params.getString("text"))
        assertEquals("i9", params.getJSONObject("recipient").getString("instance"))
        reply(send, "{}")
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

    // A tap on a photo of a message that is not in the transcript yet shows it over the whole screen.
    @Test
    fun opensThePhotoOfAQueuedMessage() = fakeMachine {
        openPi(features = "\"terminal.list\",\"files.put_temp\"")
        val link = Swarm.of(InstrumentationRegistry.getInstrumentation().targetContext).links.first()
        val png = java.io.ByteArrayOutputStream().also { android.graphics.Bitmap.createBitmap(40, 30, android.graphics.Bitmap.Config.ARGB_8888)
            .compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        rule.runOnIdle { link.attach("t1", Attachment("photo", "queued.png", "image/png", png)) }
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("queued.png").fetchSemanticsNodes().isNotEmpty() }
        tapSend()
        request("files.put_temp")
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("Remove queued.png").fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithContentDescription("queued.png").performClick()
        rule.waitUntil(10_000) { rule.onAllNodesWithContentDescription("Image").fetchSemanticsNodes().isNotEmpty() }
    }

    // Projects that no desktop Window shows and that run no Terminals fold by their last activity. The search shows
    // the Projects that match, also in a folded group.
    @Test
    fun foldsIdleProjectsAndSearchesHome() = fakeMachine {
        val old = System.currentTimeMillis() / 1000 - 90 * 86400
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\",\"loaded\":true},{\"path\":\"Orchard\",\"activity\":$old}]}"
        reply(request("hello"), "{\"level\":\"full\"}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Garden")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Orchard").assertDoesNotExist()
        rule.onNodeWithContentDescription("Search").performClick()
        rule.onNodeWithTag("home search").performTextReplacement("orc")
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Orchard")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Garden").assertDoesNotExist()
        rule.onNodeWithText("Orchard").performClick()
        rule.onNodeWithContentDescription("Back").performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithContentDescription("Back").fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithTag("home search").assertDoesNotExist()
        rule.onNodeWithText("Garden").assertExists()
        rule.onNodeWithText("Orchard").assertDoesNotExist()
        rule.onNodeWithText("OLDER").performClick()
        rule.waitUntil(5_000) { rule.onAllNodes(hasText("Orchard")).fetchSemanticsNodes().isNotEmpty() }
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

    // Open With and Share give another app a file from the cache's `open` folder through the FileProvider.
    @Test
    fun givesAFileFromTheOpenCacheToOtherApps() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val file = java.io.File(java.io.File(context.cacheDir, "open/test").apply { mkdirs() }, "notes.txt")
        file.writeText("garden")
        val uri = androidx.core.content.FileProvider.getUriForFile(context, context.packageName + ".files", file)
        assertEquals("garden", context.contentResolver.openInputStream(uri)!!.use { it.readBytes().decodeToString() })
        file.parentFile!!.deleteRecursively()
    }

    // Some phones save a screenshot whose end is missing. Android shows it, but Pi cannot read it, so the image goes
    // out as a new, complete PNG.
    @Test
    fun sendsACutScreenshotAsACompleteImage() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val random = java.util.Random(7)
        val bitmap = android.graphics.Bitmap.createBitmap(600, 500, android.graphics.Bitmap.Config.ARGB_8888)
        for (y in 0 until 500) for (x in 0 until 600) bitmap.setPixel(x, y, random.nextInt() or (0xFF shl 24))
        val whole = java.io.ByteArrayOutputStream().also { bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        val file = java.io.File(java.io.File(context.cacheDir, "open/cut").apply { mkdirs() }, "shot.png")
        file.writeBytes(whole.copyOf(whole.size * 9 / 10))
        val uri = androidx.core.content.FileProvider.getUriForFile(context, context.packageName + ".files", file)
        val attachment = kotlinx.coroutines.runBlocking { context.attachment(uri) }
        file.parentFile!!.deleteRecursively()
        assertEquals("image/png", attachment.mime)
        val bytes = attachment.readBytes()
        val end = bytes.copyOfRange(bytes.size - 8, bytes.size - 4).decodeToString()
        assertEquals("The image must end with its IEND chunk", "IEND", end)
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

    // The pairing pins the Machine's TLS certificate, and a connection refuses another certificate before it sends
    // the token.
    @Test
    fun pairsAndShowsTheAgentStatusOfEachProject() {
        pair()
        val record = MachineStore(InstrumentationRegistry.getInstrumentation().targetContext).load()
            .single { it.host == host && it.port.toString() == port }
        assertEquals(arguments.getString("pin"), record.pin)
        val credentials = JSONObject().put("device", record.device).put("token", record.token)
        val refused = runCatching { runBlocking { MachineConnection.open(host!!, port!!.toInt(), credentials, "0".repeat(64)) } }
        assertEquals("certificate", (refused.exceptionOrNull() as? MachineError)?.code)
        rule.onNodeWithText("Approve the edit", substring = true).assertExists()
        rule.onNodeWithText("No Machine").assertDoesNotExist()
        val header = hasText(arguments.getString("project")!!) and hasClickAction()
        rule.onNode(header).performClick()
        rule.onNodeWithText("Approve the edit", substring = true).assertDoesNotExist()
        rule.onNode(header).performClick()
        rule.onNodeWithText("Approve the edit", substring = true).assertExists()
        rule.onNode(header).performTouchInput { longClick() }
        rule.onNodeWithText("Files").performClick()
        rule.onNodeWithContentDescription("Filter").assertExists()
    }

    @Test
    fun opensPiAndReplies() {
        pair()
        rule.onNodeWithText("Approve the edit", substring = true).performClick()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("note.md", substring = true) and hasClickAction()).fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(hasText("note.md", substring = true) and hasClickAction()).performClick()
        rule.onNodeWithText("note contents").assertExists()
        rule.onNode(hasSetTextAction()).performTextReplacement("Continue")
        tapSend()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Received: Continue")).fetchSemanticsNodes().isNotEmpty() }
        rule.onAllNodesWithContentDescription("Copy")[0].performClick()
        rule.waitUntil(5_000) { rule.onAllNodesWithContentDescription("Copied").fetchSemanticsNodes().isNotEmpty() }
    }

    // The desktop controls the "phone-shell" session, so the phone opens it as a Viewer. A tap takes control, and keys
    // from the hidden input reach the shell. A new Terminal from the Project's menu starts its own shell.
    @Test
    fun opensATerminalAndTypes() {
        pair()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("phone-shell", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("phone-shell", substring = true).performClick()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Take Control")).fetchSemanticsNodes().isNotEmpty() }
        typeInTerminal("echo phone-ok\n", "phone-ok")
        rule.onNodeWithText("Take Control").assertDoesNotExist()
        rule.onNodeWithContentDescription("Back").performClick()
        rule.waitUntil(10_000) { terminalViews().isEmpty() }
        rule.onNode(hasText(arguments.getString("project")!!) and hasClickAction()).performTouchInput { longClick() }
        rule.onNodeWithText("New Terminal").performClick()
        typeInTerminal("echo fresh-ok\n", "fresh-ok")
        // The phone's shell ends, so the test's Project folder is free again.
        InstrumentationRegistry.getInstrumentation().sendStringSync("exit\n")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("The shell has exited")).fetchSemanticsNodes().isNotEmpty() }
    }

    // Waits for the Terminal's screen, taps it and types `keys` as hardware keys. Each `marker` shows twice: in the
    // typed command and in its output.
    private fun typeInTerminal(keys: String, marker: String) {
        rule.waitUntil(20_000) { terminalViews().singleOrNull()?.screenText()?.isNotBlank() == true }
        val view = terminalViews().single()
        rule.runOnUiThread { view.showKeyboard() }
        InstrumentationRegistry.getInstrumentation().sendStringSync(keys)
        try {
            rule.waitUntil(20_000) { view.screenText().windowed(marker.length).count { it == marker } >= 2 }
        } catch (e: Exception) { throw AssertionError("The Terminal shows:\n${view.screenText()}") }
    }

    // A Followed Session shows its step in a notification, and tells Pi's answer once the result held for the grace time.
    // A result that a new run ends within that time tells nothing. Here the test answers each wait for a change.
    @Test
    fun notifiesWhenAFollowedPiFinishes() = fakeMachine {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        if (android.os.Build.VERSION.SDK_INT >= 33)
            instrumentation.uiAutomation.grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        val notifications = context.getSystemService(android.app.NotificationManager::class.java)
        notifications.cancelAll()
        fun shown() = notifications.activeNotifications.map { it.notification.extras.let { extras ->
            "${extras.getCharSequence(android.app.Notification.EXTRA_TITLE)}: ${extras.getCharSequence(android.app.Notification.EXTRA_TEXT)}" } }
        // Android ignores a notification whose time is long past, so the times are recent.
        val now = System.currentTimeMillis() / 1000
        fun sessions(state: String, since: Long, step: String = "") = "[{\"id\":\"t1\",\"title\":\"π - Plant roses\"," +
            "\"agent_app\":\"pi\",\"agent_state\":\"$state\",\"agent_since\":$since,\"agent_step\":\"$step\"}]"
        fun list(revision: Int, state: String, since: Long, step: String = "") =
            "{\"revision\":$revision,\"sessions\":${sessions(state, since, step)}}"
        // Home gets the sessions with the Projects, so each `terminal.list` comes from the Followed Session.
        repeated["projects.list"] = "{\"projects\":[{\"path\":\"Garden\",\"sessions\":${sessions("working", now - 60, "bash: dig")}}]}"
        repeated["agent_transcript"] = "{}"
        repeatedBytes["agent_transcript"] = "{\"instance\":\"i1\",\"messages\":[{\"id\":\"e1\",\"role\":\"assistant\"," +
            "\"text\":\"The roses are planted.\"}]}"
        reply(request("hello"), "{\"level\":\"full\",\"features\":[\"terminal.list\",\"terminal.list.wait\"]}")
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("π - Plant roses")).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("π - Plant roses").performTouchInput { longClick() }
        rule.onNodeWithText("Notify me").performClick()
        try {
            reply(request("terminal.list"), list(1, "working", now - 60, "bash: dig"))
            assertEquals(false, params.optBoolean("wait"))
            rule.waitUntil(20_000) { "Plant roses: bash: dig" in shown() }
            rule.onNodeWithContentDescription("Notifies").assertExists()
            // Pi looks done for 3 seconds, then works again.
            reply(request("terminal.list"), list(2, "done", now - 30))
            assertEquals(1, params.getInt("known"))
            assertEquals(true, params.getBoolean("wait"))
            val next = request("terminal.list")
            Thread.sleep(3000)
            reply(next, list(3, "working", now - 27, "bash: water"))
            val last = request("terminal.list")
            Thread.sleep(9000)
            assertEquals(listOf("Plant roses: bash: water"), shown())
            reply(last, list(4, "done", now))
            val after = request("terminal.list")
            // The session's own notification becomes the alert: there is no second one.
            rule.waitUntil(30_000) { "Plant roses: The roses are planted." in shown() }
            assertEquals(listOf("Plant roses: The roses are planted."), shown())
            assertEquals("alerts", notifications.activeNotifications.single().notification.channelId)
            // A new run turns it back into the quiet line.
            reply(after, list(5, "working", now, "bash: rake"))
            rule.waitUntil(10_000) { shown() == listOf("Plant roses: bash: rake") }
            assertEquals("sessions", notifications.activeNotifications.single().notification.channelId)
        } finally {
            rule.onNodeWithText("π - Plant roses").performTouchInput { longClick() }
            rule.onNodeWithText("Stop notifying").performClick()
        }
        rule.waitUntil(10_000) { shown().none { it.startsWith("Plant roses") } }
        notifications.cancelAll()
    }

    private fun terminalViews(): List<TerminalView> {
        val found = mutableListOf<TerminalView>()
        fun walk(view: android.view.View) {
            if (view is TerminalView) found += view
            if (view is android.view.ViewGroup) for (i in 0 until view.childCount) walk(view.getChildAt(i))
        }
        rule.runOnUiThread { walk(rule.activity.window.decorView) }
        return found
    }

    // The keyboard opens when a test types, and the composer moves up with it. A tap at a screen position can miss the
    // moving button, so the test runs the button's click action.
    private fun tapSend() {
        rule.onNodeWithContentDescription("Send").performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.OnClick)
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
