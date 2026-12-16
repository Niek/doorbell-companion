package nl.niek.doorbellcompanion

import android.app.NotificationManager
import android.media.AudioManager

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

// Keep a transiently interrupted call's request so Android can return focus.
// An interrupted preview must never restart by itself.
internal class CallAudioFocus(
    private val request: (CallPlayback) -> Boolean,
    private val release: (CallPlayback) -> Unit,
) {
    var playback = CallPlayback.OFF
        private set
    var audible = false
        private set

    fun update(next: CallPlayback) {
        if (next == playback) return
        if (playback != CallPlayback.OFF) release(playback)
        audible = next != CallPlayback.OFF && request(next)
        playback = if (audible) next else CallPlayback.OFF
    }

    fun onChange(change: Int) {
        if (playback == CallPlayback.OFF) return
        if (change == AudioManager.AUDIOFOCUS_GAIN) {
            audible = true
        } else if (playback == CallPlayback.PREVIEW || change == AudioManager.AUDIOFOCUS_LOSS) {
            update(CallPlayback.OFF)
        } else {
            audible = false
        }
    }
}
