package nl.niek.doorbellcompanion

import android.app.NotificationManager
import android.media.AudioManager

internal enum class CallBackgroundAction {
    SILENCE_PREVIEW, END_SESSION, KEEP_PLAYING;

    companion object {
        // View live uses answered audio too. A pending join must be cancelled before it can
        // start a new camera and audio session while the activity is in the background.
        fun forSession(answered: Boolean, ringId: Long, join: Boolean): CallBackgroundAction = when {
            answered && (ringId != 0L || join) -> KEEP_PLAYING
            !answered && ringId != 0L -> SILENCE_PREVIEW
            else -> END_SESSION
        }
    }
}

internal enum class CallPlayback {
    OFF, PREVIEW, ANSWERED;

    companion object {
        fun requested(answered: Boolean, visible: Boolean, hasAudio: Boolean, previewAllowed: () -> Boolean): CallPlayback =
            when {
                answered -> ANSWERED
                visible && hasAudio && previewAllowed() -> PREVIEW
                else -> OFF
            }

        fun previewAllowed(
            ringerMode: Int,
            hasRingtone: Boolean,
            filter: Int,
            throughDnd: Boolean,
            audioMode: Int,
            musicActive: Boolean,
        ): Boolean {
            val interruptionsAllowed = filter == NotificationManager.INTERRUPTION_FILTER_ALL ||
                (filter == NotificationManager.INTERRUPTION_FILTER_PRIORITY && throughDnd)
            return interruptionsAllowed && ringerMode == AudioManager.RINGER_MODE_NORMAL && hasRingtone &&
                audioMode == AudioManager.MODE_NORMAL && !musicActive
        }
    }
}

// Only an answered call may wait for focus. Keep the route off while waiting.
internal class CallAudioFocus(
    private val request: (CallPlayback) -> Int,
    private val release: (CallPlayback) -> Unit,
    private val route: (CallPlayback, Boolean) -> Unit,
) {
    var playback = CallPlayback.OFF
        private set
    var audible = false
        private set(value) {
            if (value != field) route(playback, value)
            field = value
        }

    // Lifecycle and reconnect callbacks must not reclaim a lost call or
    // reopen the microphone. Only Answer and Retry audio can request it.
    fun refresh(next: CallPlayback) {
        if (next != CallPlayback.ANSWERED) update(next)
    }

    fun answerOrRetry() = update(CallPlayback.ANSWERED)

    fun stop() = update(CallPlayback.OFF)

    private fun update(next: CallPlayback) {
        if (next == playback) return
        audible = false
        if (playback != CallPlayback.OFF) release(playback)
        playback = CallPlayback.OFF
        if (next == CallPlayback.OFF) return
        when (request(next)) {
            AudioManager.AUDIOFOCUS_REQUEST_GRANTED -> {
                playback = next
                audible = true
            }
            AudioManager.AUDIOFOCUS_REQUEST_DELAYED -> {
                if (next == CallPlayback.ANSWERED) playback = next else release(next)
            }
        }
    }

    fun onChange(change: Int) {
        if (playback == CallPlayback.OFF) return
        when {
            change == AudioManager.AUDIOFOCUS_GAIN -> audible = true
            playback == CallPlayback.PREVIEW || change == AudioManager.AUDIOFOCUS_LOSS -> update(CallPlayback.OFF)
            // A duckable notification must not restart the call's microphone.
            change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> audible = false
        }
    }
}
