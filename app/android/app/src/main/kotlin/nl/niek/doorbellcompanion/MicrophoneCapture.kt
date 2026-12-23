package nl.niek.doorbellcompanion

// Pickup can happen between a failed prewarm and the next connection.
// Prefer the actual offer whenever a connection is present.
internal inline fun shouldRequestMicrophone(
    granted: Boolean,
    alreadyRequested: Boolean,
    talkback: Boolean?,
    cachedTalkback: () -> Boolean,
): Boolean = !granted && !alreadyRequested && (talkback ?: cachedTalkback())

// setAudioRecording controls the entire WebRTC factory. A prewarmed peer
// must neither start recording nor interrupt another call's microphone.
internal class MicrophoneCapture<T>(private val setRecording: (T, Boolean) -> Unit) {
    private val recordingPeers = mutableSetOf<T>()
    private var recording: Boolean? = null

    @Synchronized
    fun update(peer: T, answered: Boolean, attached: Boolean, muted: Boolean) {
        if (answered && attached && !muted) recordingPeers.add(peer) else recordingPeers.remove(peer)
        val needed = recordingPeers.isNotEmpty()
        if (recording != needed) {
            setRecording(peer, needed)
            recording = needed
        }
    }
}
