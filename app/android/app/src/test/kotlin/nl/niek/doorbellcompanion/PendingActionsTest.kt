package nl.niek.doorbellcompanion

import org.junit.Assert.assertEquals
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

    @Test
    fun aScreenOpenedWhileInFlightIsToldWhenItFinishes() {
        // The first call screen starts the request and is closed; a new one opens while it is still in flight.
        val pending = PendingActions()
        val first = mutableListOf<Pair<String, String?>>()
        val firstListener = PendingActions.Listener { id, error -> first.add(id to error) }
        pending.addListener(firstListener)
        pending.tryStart("lock.gate")
        pending.removeListener(firstListener)

        val second = mutableListOf<Pair<String, String?>>()
        pending.addListener { id, error -> second.add(id to error) }
        assertTrue(pending.isPending("lock.gate"))

        pending.finish("lock.gate", "Timed out")
        assertEquals(emptyList<Pair<String, String?>>(), first)
        assertEquals(listOf("lock.gate" to "Timed out"), second)
        assertFalse(pending.isPending("lock.gate"))
    }

    @Test
    fun finishingAnActionThatIsNotPendingNotifiesNobody() {
        val pending = PendingActions()
        var calls = 0
        pending.addListener { _, _ -> calls++ }
        pending.finish("lock.gate")
        assertEquals(0, calls)
    }
}
