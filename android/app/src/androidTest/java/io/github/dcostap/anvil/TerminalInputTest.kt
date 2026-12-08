package io.github.dcostap.anvil

import android.view.inputmethod.EditorInfo
import android.widget.EditText
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith

// Keyboards that delete through the input connection, not with KEYCODE_DEL. The hidden input is already empty, so
// each delete becomes Backspaces for the text that the terminal got. From t3code's TerminalInputConnectionTest (MIT).
@RunWith(AndroidJUnit4::class)
class TerminalInputTest {
    private fun withConnection(block: (type: (String) -> Unit, connection: TerminalInputConnection, sent: TerminalSentText, deletes: MutableList<Int>) -> Unit) {
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            val input = EditText(InstrumentationRegistry.getInstrumentation().targetContext)
            val sent = TerminalSentText()
            val deletes = mutableListOf<Int>()
            val connection = TerminalInputConnection(input.onCreateInputConnection(EditorInfo())!!, sent) { deletes += it }
            val type = { text: String ->
                connection.commitText(text, 1)
                sent.append(input.text)
                input.text.clear()
            }
            block(type, connection, sent, deletes)
        }
    }

    @Test
    fun imeDeletionReachesTheTerminalAfterTheInputClears() = withConnection { type, connection, _, deletes ->
        type("abc")
        connection.deleteSurroundingText(1, 0)
        connection.deleteSurroundingTextInCodePoints(2, 0)
        connection.deleteSurroundingText(Int.MAX_VALUE, 0)
        assertEquals(listOf(1, 2, 1024), deletes)
    }

    @Test
    fun utf16DeletionOfAnEmojiSendsOneDelete() = withConnection { type, connection, sent, deletes ->
        type("a😀")
        connection.deleteSurroundingText(2, 0)
        connection.deleteSurroundingText(1, 0)
        assertEquals(listOf(1, 1), deletes)

        deletes.clear()
        type("a😀")
        connection.deleteSurroundingText(1, 0)
        connection.deleteSurroundingText(1, 0)
        connection.deleteSurroundingText(1, 0)
        assertEquals(listOf(1, 0, 1), deletes)

        deletes.clear()
        type("a😀")
        connection.deleteSurroundingText(1, 0)
        connection.deleteSurroundingTextInCodePoints(1, 0)
        assertEquals(listOf(1, 1), deletes)

        deletes.clear()
        type("a😀")
        connection.deleteSurroundingText(1, 0)
        type("b")
        connection.deleteSurroundingText(1, 0)
        connection.deleteSurroundingText(1, 0)
        assertEquals(listOf(1, 1, 1), deletes)

        deletes.clear()
        type("x😀a")
        sent.removeCodePoints(1)
        connection.deleteSurroundingText(2, 0)
        connection.deleteSurroundingText(1, 0)
        assertEquals(listOf(1, 1), deletes)
    }
}
