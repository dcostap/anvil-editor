package io.github.dcostap.anvil

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.UUID

// Android can stop the app at any time. A new app run finds each session's draft, its attachments and its messages
// that did not reach Pi.
@RunWith(AndroidJUnit4::class)
class DraftsStoreTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val folder = File(context.cacheDir, "drafts-test-" + UUID.randomUUID())
    private val record = MachineRecord(UUID.randomUUID().toString(), "127.0.0.1", 1, "test", "test")
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    @After
    fun clean() {
        scope.cancel()
        folder.deleteRecursively()
    }

    // A link as a new app run makes it. It is never started, so the Machine is not connected.
    private fun link() = MachineLink(record, scope, drafts = DraftFiles(folder)) {}

    private fun <T> main(block: suspend () -> T): T = runBlocking { withContext(Dispatchers.Main) { block() } }

    private suspend fun until(condition: () -> Boolean) = withTimeout(10_000) { while (!condition()) delay(20) }

    @Test fun savesWhileTypingContinues() = main {
        val link = link()
        link.awaitDrafts()
        var revision = 0
        withTimeout(10_000) {
            do {
                link.edit("t1", "Line ${++revision}")
                androidx.compose.runtime.snapshots.Snapshot.sendApplyNotifications()
                delay(25)
            } while (withContext(Dispatchers.IO) { DraftFiles(folder).load { false }["t1"] == null })
        }
        link.close()
    }

    @Test
    fun aNewRunPutsTheDraftAndWaitingMessagesInTheComposer() {
        main {
            val first = link()
            first.edit("t1", "Water the roses")
            first.attach("t1", Attachment("a1", "roses.png", "image/png", byteArrayOf(1, 2, 3)))
            first.send("Garden", "t1" to "i1")
            first.edit("t1", "And the tulips")
            first.attach("t1", Attachment("a2", "notes.txt", "text/plain", "Tulips".toByteArray()))
            first.close()

            val second = link()
            until { second.draft("t1").isNotEmpty() }
            assertEquals("Water the roses\n\nAnd the tulips", second.draft("t1"))
            assertEquals(listOf("roses.png", "notes.txt"), second.attachments("t1").map { it.name })
            assertEquals("Tulips", second.attachments("t1")[1].readBytes().decodeToString())
            assertEquals(emptyList<Outgoing>(), second.outbox("t1" to "i1"))

            // An empty composer leaves no file behind, also no attachment.
            second.edit("t1", "")
            for (file in second.attachments("t1")) second.replace("t1", file.id, null)
            second.flushDrafts()
            assertEquals(emptyList<String>(), folder.walkTopDown().filter { it.isFile }.map { it.name }.toList())
        }
    }

    @Test
    fun aNewRunWaitsForTheTranscriptOfAMessageThatPiCanHave() {
        main {
            withContext(Dispatchers.IO) {
                DraftFiles(folder).save(mapOf("t1" to Draft("", emptyList(), listOf(
                    Queued("i1", Outgoing("m1", "Garden", "Water the roses", 100, Delivery.Sending, posted = true)),
                    Queued("i1", Outgoing("m2", "Garden", "Plant seeds", 101, Delivery.Waiting)),
                ))))
            }
            val second = link()
            until { second.outbox("t1" to "i1").isNotEmpty() }
            assertEquals(listOf("Water the roses" to Delivery.Unconfirmed), second.outbox("t1" to "i1").map { it.text to it.state })
            assertEquals("Plant seeds", second.draft("t1"))

            // Pi starts a new conversation in the Terminal. The message cannot reach it, so it goes back in the composer.
            second.adopt("t1", "i2")
            assertEquals("Water the roses\n\nPlant seeds", second.draft("t1"))
            assertEquals(emptyList<Outgoing>(), second.outbox("t1" to "i1"))
        }
    }

    @Test fun adoptsAfterMergingSavedMessagesAndFreshEdits() = main {
        withContext(Dispatchers.IO) {
            DraftFiles(folder).save(mapOf("t1" to Draft("Saved", emptyList(), listOf(
                Queued("old", Outgoing("id", "Garden", "Previous", 100, Delivery.Sending, posted = true))
            ))))
        }
        val link = link()
        link.edit("t1", "Typed during startup")
        link.adopt("t1", "new")
        assertEquals("Previous\n\nSaved\n\nTyped during startup", link.draft("t1"))
        link.close()
    }

    // A draft of a session that the Machine no longer lists goes after 30 days. A listed session keeps its draft.
    @Test
    fun deletesTheOldDraftOfAClosedSession() {
        val files = DraftFiles(folder)
        files.save(mapOf("old" to Draft("Gone", emptyList(), emptyList()), "open" to Draft("Kept", emptyList(), emptyList())))
        val month = System.currentTimeMillis() - 31L * 24 * 3600 * 1000
        for (file in folder.listFiles()!!) assertTrue(file.setLastModified(month))
        assertEquals(mapOf("open" to "Kept"), DraftFiles(folder).load { it == "old" }.mapValues { it.value.text })
        assertEquals(1, folder.listFiles { f -> f.name.endsWith(".json") }!!.size)
    }
}
