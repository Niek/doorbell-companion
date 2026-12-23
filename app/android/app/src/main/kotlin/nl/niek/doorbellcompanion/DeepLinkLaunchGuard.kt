package nl.niek.doorbellcompanion

/**
 * Tracks a camera deep-link launch across MainActivity instances until
 * CallActivity takes over or the launch fails, so a second link arriving
 * before CallActivity.onCreate() (or after MainActivity.onResume()) cannot
 * start a second WebRTC session or interrupt an active call.
 */
internal class DeepLinkLaunchGuard {
    private var launchInFlight = false
    private var activeCall = false

    @Synchronized
    fun isBusy(): Boolean = launchInFlight || activeCall

    @Synchronized
    fun tryBeginLaunch(hasActiveRing: Boolean): Boolean {
        if (hasActiveRing || launchInFlight || activeCall) return false
        launchInFlight = true
        return true
    }

    @Synchronized
    fun onLaunchFailed() {
        launchInFlight = false
    }

    @Synchronized
    fun onCallCreated() {
        launchInFlight = false
        activeCall = true
    }

    @Synchronized
    fun onCallDestroyed() {
        activeCall = false
    }
}
