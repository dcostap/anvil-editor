package io.github.dcostap.anvil

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith

// The native Terminal client before any host record arrives.
@RunWith(AndroidJUnit4::class)
class TerminalNativeTest {
    @Test
    fun aNewClientWaitsForItsSnapshot() {
        val handle = TerminalNative.create()
        assertNotEquals(0L, handle)
        try {
            TerminalNative.reset(handle, 40, 10, 9, 18)
            assertNull(TerminalNative.frame(handle))
            // Input before the snapshot has nowhere to go.
            assertEquals(false, TerminalNative.input(handle, "ls\r".toByteArray()))
            assertEquals(0, TerminalNative.outgoing(handle)?.size)
            // A record cut in its header is invalid.
            assertEquals(TerminalNative.INVALID, TerminalNative.feed(handle, byteArrayOf(1, 2, 3)) and TerminalNative.INVALID)
        } finally {
            TerminalNative.destroy(handle)
        }
    }
}
