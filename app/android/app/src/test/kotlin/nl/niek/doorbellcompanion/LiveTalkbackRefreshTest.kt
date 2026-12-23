package nl.niek.doorbellcompanion

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveTalkbackRefreshTest {
    @Test fun liveViewChecksOnceRegardlessOfPrewarmOrder() {
        for (authenticated in listOf(false, true)) {
            for (supported in listOf(false, true, null)) {
                val refresh = LiveTalkbackRefresh()
                var requests = 0
                val results = mutableListOf<Boolean>()
                val send = { ++requests }
                if (authenticated) refresh.onAuthenticated(send)
                refresh.listen { results.add(it) }
                if (!authenticated) refresh.onAuthenticated(send)
                assertEquals(1, requests)
                assertFalse(refresh.handleResult(2) { error("Unrelated result") })
                assertTrue(refresh.handleResult(1) { supported })
                refresh.listen { error("Already resolved") }
                refresh.handleResult(1) { true }
                assertEquals(1, requests)
                assertEquals(listOfNotNull(supported), results)
            }
        }
    }

    @Test fun incomingCallsDoNotRequestCapabilities() {
        val refresh = LiveTalkbackRefresh()
        refresh.onAuthenticated { error("Unexpected request") }
        assertFalse(refresh.handleResult(1) { error("Unexpected result") })
    }
}
