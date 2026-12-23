package nl.niek.doorbellcompanion

/** The household's `script.doorbell_companion_call`, as installed from `assets/doorbell_call_script.json`. */
internal object CallScript {
    const val ID = "doorbell_companion_call"
    /** Bumped with every change phones depend on. Matches the asset's `doorbell_companion_script` marker. */
    const val VERSION = 2
    /** The variable in the script config that marks it as installed by the app, with its version. */
    const val MARKER = "doorbell_companion_script"

    enum class Install { WRITE, KEEP_OURS, LEAVE_ALONE }

    /**
     * What an administrator's phone does with the script already saved under [ID]. A script without
     * the marker belongs to someone else, and a newer one to a newer app: both stay untouched.
     */
    fun install(existingMarker: Int?, exists: Boolean): Install = when {
        !exists -> Install.WRITE
        existingMarker == null -> Install.LEAVE_ALONE
        existingMarker < VERSION -> Install.WRITE
        else -> Install.KEEP_OURS
    }

    /** Whether a reply to the side-effect-free `op: version` request comes from a compatible script. */
    fun compatible(status: String?, version: Number?): Boolean = status == "ok" && (version?.toInt() ?: 0) >= VERSION
}

/**
 * Tracks the script requests of one call on the current WebSocket. Requests are recorded before they
 * are sent, so a reply can't arrive first, and every reply decides what happens next in one place.
 */
internal class ScriptReplies(private val maxTimeouts: Int = 5) {
    enum class Next {
        /** Apply the call state in the reply. */
        RESOLVE,
        /** HA had no news: ask again, unless a request is still outstanding. */
        RESEND,
        /** No compatible script: only an administrator can fall back to the automation's events. */
        FALLBACK,
        /** Rejected, malformed or repeatedly unanswered: stop signalling. */
        STOP,
        /** A reply to a request this call no longer waits for. */
        IGNORE,
    }

    private val pending = HashMap<Int, String>()
    private val abandoned = HashSet<Int>()
    private var timeouts = 0

    val isEmpty: Boolean get() = pending.isEmpty()

    fun isPending(action: String) = action in pending.values

    fun reserve(id: Int, action: String) {
        pending[id] = action
    }

    /** The WebSocket changed: replies to earlier requests can't arrive on the new one. */
    fun reset() {
        pending.clear()
        abandoned.clear()
    }

    /** Returns null for messages that aren't replies to this call's script requests. */
    fun reply(id: Int, success: Boolean, errorCode: String?, status: String?): Next? {
        if (abandoned.remove(id)) return Next.IGNORE
        pending.remove(id) ?: return null
        if (!success) {
            if (errorCode != "not_found") return Next.STOP
            // Overlapping requests each get not_found; only the first one decides.
            abandoned.addAll(pending.keys)
            pending.clear()
            return Next.FALLBACK
        }
        return when (status) {
            "ok" -> {
                timeouts = 0
                Next.RESOLVE
            }
            "timeout" -> if (++timeouts > maxTimeouts) Next.STOP else Next.RESEND
            else -> Next.STOP
        }
    }
}
