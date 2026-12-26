package nl.niek.doorbellcompanion

import nl.niek.doorbellcompanion.HomeAssistantRemote.Status
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CameraStatusTest {
    @Test fun liveAudioPreservesFirstFrameLabelUntilPickup() {
        for (status in listOf(Status.ONE_WAY_AUDIO, Status.MIC_OFF, Status.TWO_WAY_AUDIO, Status.LIVE_AUDIO)) {
            assertTrue(status.connected)
            assertTrue(status.shouldDisplay(firstFrameRendered = false, answered = false))
            assertFalse(status.shouldDisplay(firstFrameRendered = true, answered = false))
            assertTrue(status.shouldDisplay(firstFrameRendered = true, answered = true))
        }
    }

    @Test fun setupAndConnectionMessagesRemainVisibleAfterTheFirstFrame() {
        for (status in listOf(Status.CONNECTING, Status.NEEDS_SETUP, Status.CONNECTING_CAMERA)) {
            assertFalse(status.connected)
            assertTrue(status.shouldDisplay(firstFrameRendered = true, answered = false))
            assertTrue(status.shouldDisplay(firstFrameRendered = true, answered = true))
        }
    }
}
