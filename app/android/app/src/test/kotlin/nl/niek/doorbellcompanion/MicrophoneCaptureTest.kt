package nl.niek.doorbellcompanion

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MicrophoneCaptureTest {
    private val changes = mutableListOf<Boolean>()
    private val mic = MicrophoneCapture<String> { _, enabled -> changes.add(enabled) }

    @Test fun pickupDuringReconnectUsesCachedTalkbackAndPromptsOnlyOnce() {
        assertTrue(shouldRequestMicrophone(false, false, null) { true })
        assertFalse(shouldRequestMicrophone(false, false, null) { false })
        // The reply may still be pending or the user may have declined.
        assertFalse(shouldRequestMicrophone(false, true, true) { error("Already prompted") })
        assertFalse(shouldRequestMicrophone(true, false, null) { error("Already granted") })
    }

    @Test fun liveViewUsesTheNewOfferWhenTalkbackChanges() {
        assertFalse(shouldRequestMicrophone(false, false, false) { true })
        assertTrue(shouldRequestMicrophone(false, false, true) { false })
    }

    @Test fun ringingAndDeclineNeverStartCapture() {
        mic.update("front", answered = false, attached = false, muted = false)
        mic.update("front", answered = false, attached = true, muted = false)
        mic.update("front", answered = false, attached = false, muted = false)
        assertEquals(listOf(false), changes)
    }

    @Test fun pickupNeedsAnAttachedAndUnmutedTalkbackTrack() {
        mic.update("front", answered = true, attached = false, muted = false)
        mic.update("front", answered = true, attached = true, muted = true)
        assertEquals(listOf(false), changes)
        mic.update("front", answered = true, attached = true, muted = false)
        mic.update("front", answered = true, attached = true, muted = true)
        mic.update("front", answered = true, attached = true, muted = false)
        mic.update("front", answered = true, attached = false, muted = false)
        assertEquals(listOf(false, true, false, true, false), changes)
    }

    @Test fun prewarmingAnotherCameraDoesNotInterruptOrExtendRecording() {
        mic.update("front", answered = false, attached = false, muted = false)
        mic.update("front", answered = true, attached = true, muted = false)
        mic.update("back", answered = false, attached = false, muted = false)
        assertEquals(listOf(false, true), changes)
        mic.update("front", answered = true, attached = false, muted = false)
        assertEquals(listOf(false, true, false), changes)
    }
}
