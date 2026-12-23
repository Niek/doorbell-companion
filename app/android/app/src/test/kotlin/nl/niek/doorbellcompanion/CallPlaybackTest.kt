package nl.niek.doorbellcompanion

import android.app.NotificationManager
import android.media.AudioManager
import org.junit.Assert.assertEquals
import org.junit.Test

class CallPlaybackTest {
    private fun playback(
        answered: Boolean = false,
        visible: Boolean = true,
        hasAudio: Boolean = true,
        ringer: Int = AudioManager.RINGER_MODE_NORMAL,
        ringtone: Boolean = true,
        filter: Int = NotificationManager.INTERRUPTION_FILTER_ALL,
        throughDnd: Boolean = false,
        mode: Int = AudioManager.MODE_NORMAL,
        music: Boolean = false,
    ) = CallPlayback.requested(answered, visible, hasAudio) {
        CallPlayback.previewAllowed(ringer, ringtone, filter, throughDnd, mode, music)
    }

    @Test fun liveViewEndsOnHomeEvenThoughItStartsAnswered() {
        assertEquals(CallBackgroundAction.END_SESSION, CallBackgroundAction.forSession(true, 0L, join = false))
    }

    @Test fun incomingRingStaysSilentInBackgroundUntilAnswered() {
        assertEquals(CallBackgroundAction.SILENCE_PREVIEW, CallBackgroundAction.forSession(false, 42L, join = false))
        assertEquals(CallBackgroundAction.KEEP_PLAYING, CallBackgroundAction.forSession(true, 42L, join = false))
    }

    @Test fun homeCancelsAPendingJoinButKeepsAnAcceptedJoinPlaying() {
        assertEquals(CallBackgroundAction.END_SESSION, CallBackgroundAction.forSession(false, 0L, join = true))
        assertEquals(CallBackgroundAction.KEEP_PLAYING, CallBackgroundAction.forSession(true, 0L, join = true))
    }

    @Test fun onlyPreviewVisibleCallsWithVisitorAudio() {
        assertEquals(CallPlayback.PREVIEW, playback())
        assertEquals(CallPlayback.OFF, playback(visible = false))
        assertEquals(CallPlayback.OFF, playback(hasAudio = false))
    }

    @Test fun silentVibrateAndNoRingtoneOnlySuppressPreview() {
        for (ringer in listOf(AudioManager.RINGER_MODE_SILENT, AudioManager.RINGER_MODE_VIBRATE)) {
            assertEquals(CallPlayback.OFF, playback(ringer = ringer))
            assertEquals(CallPlayback.ANSWERED, playback(ringer = ringer, answered = true))
        }
        assertEquals(CallPlayback.OFF, playback(ringtone = false))
        assertEquals(CallPlayback.ANSWERED, playback(ringtone = false, answered = true))
    }

    @Test fun priorityOverrideStillRespectsVibrateAndTotalSilence() {
        val priority = NotificationManager.INTERRUPTION_FILTER_PRIORITY
        assertEquals(CallPlayback.OFF, playback(filter = priority))
        assertEquals(CallPlayback.PREVIEW, playback(filter = priority, throughDnd = true))
        assertEquals(CallPlayback.OFF, playback(filter = priority, throughDnd = true, ringer = AudioManager.RINGER_MODE_VIBRATE))
        for (filter in listOf(NotificationManager.INTERRUPTION_FILTER_NONE, NotificationManager.INTERRUPTION_FILTER_ALARMS)) {
            assertEquals(CallPlayback.OFF, playback(filter = filter, throughDnd = true))
            assertEquals(CallPlayback.ANSWERED, playback(filter = filter, answered = true))
        }
    }

    @Test fun previewLeavesOtherCallsAndMusicAlone() {
        for (mode in listOf(AudioManager.MODE_IN_CALL, AudioManager.MODE_IN_COMMUNICATION, AudioManager.MODE_RINGTONE)) {
            assertEquals(CallPlayback.OFF, playback(mode = mode))
        }
        assertEquals(CallPlayback.OFF, playback(music = true))
    }

    @Test fun pickupAndReconnectDoNotConsultPreviewSettings() {
        val result = CallPlayback.requested(answered = true, visible = false, hasAudio = false) {
            error("Ringer settings must never gate an answered call")
        }
        assertEquals(CallPlayback.ANSWERED, result)
    }

    @Test fun deniedPreviewDoesNotOwnAudioAndPickupRequestsFocusAgain() {
        val requests = mutableListOf<CallPlayback>()
        val releases = mutableListOf<CallPlayback>()
        val focus = CallAudioFocus(
            request = {
                requests.add(it)
                if (it == CallPlayback.ANSWERED) AudioManager.AUDIOFOCUS_REQUEST_GRANTED
                else AudioManager.AUDIOFOCUS_REQUEST_FAILED
            },
            release = { releases.add(it) },
            route = { _, _ -> },
        )
        focus.refresh(CallPlayback.PREVIEW)
        assertEquals(false, focus.audible)
        assertEquals(CallPlayback.OFF, focus.playback)
        focus.answerOrRetry()
        assertEquals(true, focus.audible)
        focus.answerOrRetry()
        focus.stop()
        assertEquals(listOf(CallPlayback.PREVIEW, CallPlayback.ANSWERED), requests)
        assertEquals(listOf(CallPlayback.ANSWERED), releases)
    }

    @Test fun interruptedPreviewReleasesRouteAndIgnoresLateGain() {
        val releases = mutableListOf<CallPlayback>()
        val focus = CallAudioFocus({ AudioManager.AUDIOFOCUS_REQUEST_GRANTED }, { releases.add(it) }) { _, _ -> }
        focus.refresh(CallPlayback.PREVIEW)
        assertEquals(true, focus.audible)
        focus.onChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK)
        focus.onChange(AudioManager.AUDIOFOCUS_GAIN)
        assertEquals(false, focus.audible)
        assertEquals(listOf(CallPlayback.PREVIEW), releases)
    }

    @Test fun pickupReplacesPreviewAndResumesAfterTransientInterruption() {
        val releases = mutableListOf<CallPlayback>()
        val focus = CallAudioFocus({ AudioManager.AUDIOFOCUS_REQUEST_GRANTED }, { releases.add(it) }) { _, _ -> }
        focus.refresh(CallPlayback.PREVIEW)
        focus.answerOrRetry()
        focus.onChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT)
        assertEquals(false, focus.audible)
        assertEquals(listOf(CallPlayback.PREVIEW), releases)
        focus.onChange(AudioManager.AUDIOFOCUS_GAIN)
        assertEquals(true, focus.audible)
        focus.onChange(AudioManager.AUDIOFOCUS_LOSS)
        focus.stop()
        assertEquals(false, focus.audible)
        assertEquals(listOf(CallPlayback.PREVIEW, CallPlayback.ANSWERED), releases)
    }

    @Test fun delayedPickupWaitsForGainAndDoesNotInterruptAnotherCall() {
        val routes = mutableListOf<Boolean>()
        var requests = 0
        val focus = CallAudioFocus({ requests++; AudioManager.AUDIOFOCUS_REQUEST_DELAYED }, {}) { _, on -> routes.add(on) }
        focus.answerOrRetry()
        focus.answerOrRetry()
        assertEquals(1, requests)
        assertEquals(false, focus.audible)
        assertEquals(true, routes.isEmpty())
        focus.onChange(AudioManager.AUDIOFOCUS_GAIN)
        assertEquals(true, focus.audible)
        focus.onChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK)
        assertEquals(true, focus.audible)
        focus.onChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT)
        focus.onChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK)
        assertEquals(false, focus.audible)
        focus.onChange(AudioManager.AUDIOFOCUS_GAIN)
        focus.stop()
        assertEquals(listOf(true, false, true, false), routes)
    }

    @Test fun hangupWhileWaitingAbandonsRequestAndIgnoresLateGain() {
        val releases = mutableListOf<CallPlayback>()
        val focus = CallAudioFocus({ AudioManager.AUDIOFOCUS_REQUEST_DELAYED }, { releases.add(it) }) { _, _ ->
            error("A waiting call must never change routing")
        }
        focus.answerOrRetry()
        focus.stop()
        focus.onChange(AudioManager.AUDIOFOCUS_GAIN)
        assertEquals(false, focus.audible)
        assertEquals(listOf(CallPlayback.ANSWERED), releases)
    }

    @Test fun deniedOrPermanentlyInterruptedCallCanRetryAudio() {
        var result = AudioManager.AUDIOFOCUS_REQUEST_FAILED
        var requests = 0
        val focus = CallAudioFocus({ requests++; result }, {}) { _, _ -> }
        focus.answerOrRetry()
        assertEquals(CallPlayback.OFF, focus.playback)
        result = AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        focus.refresh(playback(answered = true))
        assertEquals(1, requests)
        focus.answerOrRetry()
        assertEquals(true, focus.audible)
        focus.onChange(AudioManager.AUDIOFOCUS_LOSS)
        assertEquals(CallPlayback.OFF, focus.playback)
        // Even a reconnect in the background must not steal focus or restart capture.
        focus.refresh(playback(answered = true, visible = false))
        focus.refresh(playback(answered = true, visible = true))
        assertEquals(2, requests)
        assertEquals(false, focus.audible)
        focus.answerOrRetry()
        assertEquals(true, focus.audible)
    }

    @Test fun answeringAnotherRingReusesFocusOrRequestsItAfterLoss() {
        var requests = 0
        val focus = CallAudioFocus({ requests++; AudioManager.AUDIOFOCUS_REQUEST_GRANTED }, {}) { _, _ -> }
        focus.answerOrRetry()
        focus.answerOrRetry()
        assertEquals(1, requests)
        focus.onChange(AudioManager.AUDIOFOCUS_LOSS)
        focus.answerOrRetry()
        assertEquals(2, requests)
        assertEquals(true, focus.audible)
    }
}
