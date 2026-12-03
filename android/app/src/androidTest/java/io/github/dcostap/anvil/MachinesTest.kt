package io.github.dcostap.anvil

import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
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
    private inner class FakeMachine(private val socket: java.net.Socket) {
        private val input = DataInputStream(socket.getInputStream())

        fun request(method: String): Int {
            rule.waitUntil(30_000) { input.available() >= 13 }
            assertEquals(MachineFrames.REQUEST, input.readUnsignedByte())
            val id = input.readInt()
            val json = ByteArray(input.readInt())
            assertEquals(0, input.readInt()); input.readFully(json)
            assertEquals(method, JSONObject(String(json)).getString("method"))
            return id
        }

        fun reply(id: Int, result: String) {
            val body = "{\"result\":$result}".toByteArray()
            socket.getOutputStream().apply { write(MachineFrames.header(MachineFrames.REPLY, id, body.size, 0)); write(body) }
        }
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
        reply(list, "{\"projects\":[{\"path\":\"Garden\"}]}")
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
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("1 tool call", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("1 tool call", substring = true).performClick()
        rule.onNode(hasText("note.md", substring = true) and hasClickAction()).performClick()
        rule.onNodeWithText("note contents").assertExists()
        rule.onNode(hasSetTextAction()).performTextReplacement("Continue")
        rule.onNodeWithContentDescription("Send").performClick()
        rule.waitUntil(20_000) { rule.onAllNodes(hasText("Received: Continue")).fetchSemanticsNodes().isNotEmpty() }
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
