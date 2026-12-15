package nl.niek.doorbellcompanion

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PendingActionsTest {
    @Test
    fun secondTapOnSameActionIsRejectedWhileInFlight() {
        val pending = PendingActions()
        assertTrue(pending.tryStart("lock.gate"))
        assertFalse(pending.tryStart("lock.gate"))
    }

    @Test
    fun pendingStateSurvivesRebuildingTheButtons() {
        // The call screen keeps one tracker for the process, so a reconnect that recreates
        // the buttons still sees the request that is in flight.
        val pending = PendingActions()
        pending.tryStart("script.open_gate")
        assertTrue(pending.isPending("script.open_gate"))
        assertFalse(pending.tryStart("script.open_gate"))
    }

    @Test
    fun otherActionsAreNotBlocked() {
        val pending = PendingActions()
        pending.tryStart("lock.gate")
        assertTrue(pending.tryStart("light.porch"))
    }

    @Test
    fun actionCanRunAgainAfterItFinishes() {
        val pending = PendingActions()
        pending.tryStart("lock.gate")
        pending.finish("lock.gate")
        assertFalse(pending.isPending("lock.gate"))
        assertTrue(pending.tryStart("lock.gate"))
    }
}
