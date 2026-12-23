package nl.niek.doorbellcompanion

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DeepLinkLaunchGuardTest {
    @Test fun secondLinkBeforeCallCreateIsBlocked() {
        val guard = DeepLinkLaunchGuard()

        assertTrue(guard.tryBeginLaunch(hasActiveRing = false))
        assertTrue(guard.isBusy())
        // Simulates a second link arriving before CallActivity.onCreate(),
        // even if Android recreates MainActivity or invokes onResume().
        assertFalse(guard.tryBeginLaunch(hasActiveRing = false))

        guard.onCallCreated()
        assertTrue(guard.isBusy())
        assertFalse(guard.tryBeginLaunch(hasActiveRing = false))

        guard.onCallDestroyed()
        assertFalse(guard.isBusy())
        assertTrue(guard.tryBeginLaunch(hasActiveRing = false))
    }

    @Test fun launchFailureReleasesGuard() {
        val guard = DeepLinkLaunchGuard()

        assertTrue(guard.tryBeginLaunch(hasActiveRing = false))
        assertFalse(guard.tryBeginLaunch(hasActiveRing = false))

        guard.onLaunchFailed()
        assertFalse(guard.isBusy())
        assertTrue(guard.tryBeginLaunch(hasActiveRing = false))
    }

    @Test fun activeRingBlocksLaunch() {
        val guard = DeepLinkLaunchGuard()

        assertFalse(guard.tryBeginLaunch(hasActiveRing = true))
        assertFalse(guard.isBusy())
    }
}
