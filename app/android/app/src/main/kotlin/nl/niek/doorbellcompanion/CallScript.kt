package nl.niek.doorbellcompanion

/** The household's `script.doorbell_companion_call`, as installed from `assets/doorbell_call_script.json`. */
internal object CallScript {
    const val ID = "doorbell_companion_call"
    /** Bumped with every change phones depend on. Matches the marker in the asset's description. */
    const val VERSION = 3
    /**
     * Marks the script as installed by the app, with its version, as `doorbell_companion_script: 3`
     * in its description. Any user can read it with `get_services`, so checking it runs nothing.
     */
    const val MARKER = "doorbell_companion_script"
    private val markerPattern = Regex("""\b$MARKER:\s*(\d+)""")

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

    /** The version in a script's description, or null when it has no marker. */
    fun version(description: String?): Int? =
        description?.let { markerPattern.find(it)?.groupValues?.get(1)?.toIntOrNull() }

    /** Whether the script Home Assistant lists under [ID] is one phones can call. */
    fun compatible(version: Int?): Boolean = version != null && version >= VERSION

    /**
     * Whether a call uses the script, or null when [check] failed and the call should retry it. Only
     * Home Assistant confirming a missing or incompatible script returns false.
     */
    fun useScript(cached: Boolean, isAdmin: Boolean, check: () -> Boolean): Boolean? = when {
        cached -> true
        isAdmin -> false
        else -> runCatching(check).getOrNull()
    }

    /**
     * Whether a script reply carries a call state for [ring]: the automation always sends the owner's
     * call ID with the participant and left lists. Anything else is malformed.
     */
    fun validState(ring: String, replyRing: Any?, owner: Any?, participants: List<Any?>?, left: List<Any?>?): Boolean =
        replyRing == ring && owner is String && owner.isNotBlank() &&
            participants != null && participants.all { it is String } &&
            left != null && left.all { it is String }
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

    /**
     * Returns null for messages that aren't replies to this call's script requests. [validState] says
     * whether an `ok` reply carries a well-formed call state for this ring (see [CallScript.validState]).
     */
    fun reply(id: Int, success: Boolean, errorCode: String?, status: String?, validState: Boolean): Next? {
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
                if (!validState) return Next.STOP
                timeouts = 0
                Next.RESOLVE
            }
            "timeout" -> if (++timeouts > maxTimeouts) Next.STOP else Next.RESEND
            else -> Next.STOP
        }
    }
}
