package nl.niek.doorbellcompanion

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveTalkbackRefreshTest {
    @Test fun liveViewChecksOnceRegardlessOfPrewarmOrder() {
        assertFalse(shouldRequestCapabilities(authenticated = false, hasListener = true, requestId = null))
        assertFalse(shouldRequestCapabilities(authenticated = true, hasListener = false, requestId = null))
        assertTrue(shouldRequestCapabilities(authenticated = true, hasListener = true, requestId = null))
        assertFalse(shouldRequestCapabilities(authenticated = true, hasListener = true, requestId = 3))
    }

    @Test fun incomingCallsDoNotRequestCapabilities() {
        for (authenticated in listOf(false, true)) {
            assertFalse(shouldRequestCapabilities(authenticated, hasListener = false, requestId = null))
        }
    }
}
