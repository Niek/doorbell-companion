package nl.niek.doorbellcompanion

/**
 * How Disconnect takes this phone out of Home Assistant.
 *
 * Standard users can't delete their Mobile App entry, and a session that Home Assistant has already
 * revoked can't delete anything. The registration webhook still accepts requests in both cases and
 * keeps delivering rings, so Disconnect clears its push target and doorbell subscriptions instead
 * ("retiring" it) and only reports success once Home Assistant confirms both changes.
 */
internal object RegistrationCleanup {
    enum class Plan { NOTHING, DELETE_ENTRY, RETIRE }

    /**
     * Picks the first cleanup step. [isAdmin] is the role saved at sign-in, or null for sessions saved
     * before the role was stored. A known standard user goes straight to retiring the registration:
     * trying the admin-only DELETE first makes Home Assistant log a failed login.
     */
    fun plan(isAdmin: Boolean?, hasWebhook: Boolean): Plan = when {
        isAdmin != false -> Plan.DELETE_ENTRY
        hasWebhook -> Plan.RETIRE
        else -> Plan.NOTHING
    }

    /** True when Home Assistant accepted the emptied subscription sensor (`register_sensor` replies `success`). */
    fun sensorCleared(status: Int, success: Boolean): Boolean = status in 200..299 && success

    /**
     * True when `update_registration` came back from this app's registration without push settings.
     * Only the Home Assistant instance that holds the webhook replies with its registration, so this
     * also confirms the request reached the right server.
     */
    fun registrationRetired(status: Int, appId: String?, appData: Map<String, Any?>?, expectedAppId: String): Boolean =
        status in 200..299 && appId == expectedAppId && appData != null && appData.keys.none { it.startsWith("push_") }

    /**
     * Retires the registration on the first endpoint that confirms it. A connection error or an
     * unconfirmed reply moves on to the next endpoint.
     */
    fun retireOnAny(endpoints: List<String>, retire: (String) -> Boolean): Boolean =
        endpoints.any { endpoint -> runCatching { retire(endpoint) }.getOrDefault(false) }

    /**
     * What the user should be told after signing out. It is saved with a pending revocation, so a
     * Disconnect that has to be retried still warns when the phone may keep getting rings.
     */
    enum class Outcome(val saved: String) {
        NONE("none"),
        REMOVABLE("removable"),
        STILL_REGISTERED("still_registered");

        companion object {
            /** [retired] is null when nothing was retired, true when the cleanup was confirmed. */
            fun of(retired: Boolean?): Outcome = when (retired) {
                null -> NONE
                true -> REMOVABLE
                false -> STILL_REGISTERED
            }

            /** A retry from an older version without a saved outcome stays silent, as before. */
            fun fromSaved(value: String?): Outcome = entries.firstOrNull { it.saved == value } ?: NONE
        }
    }
}
