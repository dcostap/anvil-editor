package io.github.dcostap.anvil

import org.junit.Assert.assertEquals
import org.junit.Test

// A draft that an earlier app run saved: nothing that the user wrote is lost, and nothing goes to Pi twice.
class DraftsTest {
    @Test fun keepsIndentationBeforeTheFirstWord() {
        assertEquals("\n    ", Draft("\n    ", emptyList(), emptyList()).restore().text)
    }
    private fun file(name: String) = Attachment(name, name, "text/plain", name.toByteArray())
    private fun message(text: String, state: Delivery, posted: Boolean = false, vararg files: Attachment) =
        Outgoing(text, "Garden", text, 100, state, error = "Pi is busy".takeIf { state == Delivery.Failed },
            attachments = files.toList(), posted = posted)

    @Test
    fun putsMessagesThatNeverReachedPiBackBeforeTheDraft() {
        val restored = Draft("And the tulips", listOf(file("b.txt")), listOf(
            Queued("i1", message("Water the roses", Delivery.Waiting, false, file("a.txt"))),
            Queued("", message("Plant seeds", Delivery.Sending)),
            Queued("i1", message("Cut the grass", Delivery.Failed, posted = true)),
        )).restore()
        assertEquals("Water the roses\n\nPlant seeds\n\nCut the grass\n\nAnd the tulips", restored.text)
        assertEquals(listOf("a.txt", "b.txt"), restored.attachments.map { it.name })
        assertEquals(emptyList<Queued>(), restored.unconfirmed)
    }

    // Pi can have a message whose send started. It waits for the transcript, not in the draft, and does not go again.
    @Test
    fun keepsAMessageThatPiCanHaveAsUnconfirmed() {
        val restored = Draft("", emptyList(), listOf(
            Queued("i1", message("Water the roses", Delivery.Sending, posted = true)),
            Queued("i1", message("Plant seeds", Delivery.Waiting, posted = true)),
            Queued("i1", message("Done already", Delivery.Sent, posted = true)),
        )).restore()
        assertEquals("", restored.text)
        assertEquals(listOf("Water the roses" to Delivery.Unconfirmed, "Plant seeds" to Delivery.Unconfirmed),
            restored.unconfirmed.map { it.message.text to it.message.state })
        assertEquals(listOf("i1", "i1"), restored.unconfirmed.map { it.instance })
    }
}
