package io.github.dcostap.anvil

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

// A Followed Session tells each new outcome once, after it held for the grace time.
class SettleTest {
    private val done = Outcome("done", 100)

    @Test
    fun tellsAnOutcomeOnceAfterItHeld() {
        val settle = Settle(null, grace = 10)
        assertNull(settle.update(0, done))
        assertEquals(10L, settle.due)
        assertNull(settle.update(9, done))
        assertEquals(done, settle.update(10, done))
        assertNull(settle.due)
        assertNull(settle.update(30, done))
    }

    // Pi looks done for a moment between two runs, such as during a session move. Only the last result counts.
    @Test
    fun forgetsAnOutcomeThatANewRunEnds() {
        val settle = Settle(null, grace = 10)
        assertNull(settle.update(0, done))
        assertNull(settle.update(5, null))
        assertNull(settle.due)
        val later = Outcome("done", 130)
        assertNull(settle.update(30, later))
        assertNull(settle.update(39, later))
        assertEquals(later, settle.update(40, later))
    }

    // A new time is a new turn, also when the phone did not see the run between them.
    @Test
    fun tellsANewTurnWithTheSameState() {
        val settle = Settle(done, grace = 10)
        assertNull(settle.update(0, done))
        assertNull(settle.due)
        val next = Outcome("done", 200)
        assertNull(settle.update(1, next))
        assertEquals(next, settle.update(11, next))
    }

    @Test
    fun keepsWhatTheUserSaw() {
        val settle = Settle(null, grace = 10)
        assertNull(settle.update(0, done))
        settle.seen(done)
        assertEquals(done, settle.told)
        assertNull(settle.due)
        assertNull(settle.update(20, done))
    }

    // A question that the user answers, then a result: each one tells.
    @Test
    fun tellsAQuestionThenTheResult() {
        val settle = Settle(null, grace = 0)
        val asks = Outcome("blocked", 100)
        assertEquals(asks, settle.update(0, asks))
        assertNull(settle.update(1, null))
        assertEquals(Outcome("done", 150), settle.update(2, Outcome("done", 150)))
    }
}
