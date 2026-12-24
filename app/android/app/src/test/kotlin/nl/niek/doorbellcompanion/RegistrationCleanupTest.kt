package nl.niek.doorbellcompanion

import java.io.IOException
import nl.niek.doorbellcompanion.RegistrationCleanup.Plan
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RegistrationCleanupTest {
    private val appId = "nl.niek.doorbellcompanion"

    @Test fun knownStandardUserRetiresWithoutTryingTheAdminDelete() {
        assertEquals(Plan.RETIRE, RegistrationCleanup.plan(isAdmin = false, hasWebhook = true))
        assertEquals(Plan.NOTHING, RegistrationCleanup.plan(isAdmin = false, hasWebhook = false))
    }

    @Test fun adminsAndSessionsWithoutASavedRoleTryTheDeleteFirst() {
        assertEquals(Plan.DELETE_ENTRY, RegistrationCleanup.plan(isAdmin = true, hasWebhook = true))
        assertEquals(Plan.DELETE_ENTRY, RegistrationCleanup.plan(isAdmin = null, hasWebhook = true))
        assertEquals(Plan.DELETE_ENTRY, RegistrationCleanup.plan(isAdmin = null, hasWebhook = false))
    }

    @Test fun sensorCleanupNeedsASuccessReply() {
        assertTrue(RegistrationCleanup.sensorCleared(201, success = true))
        assertFalse(RegistrationCleanup.sensorCleared(201, success = false))
        // Home Assistant answers an unknown webhook with an empty 200.
        assertFalse(RegistrationCleanup.sensorCleared(200, success = false))
        assertFalse(RegistrationCleanup.sensorCleared(410, success = true))
    }

    @Test fun registrationIsRetiredOnlyWithoutPushSettings() {
        assertTrue(RegistrationCleanup.registrationRetired(200, appId, emptyMap(), appId))
        assertTrue(RegistrationCleanup.registrationRetired(200, appId, mapOf("other" to 1), appId))
        assertFalse(RegistrationCleanup.registrationRetired(200, appId, mapOf("push_url" to "https://relay"), appId))
        assertFalse(RegistrationCleanup.registrationRetired(200, appId, mapOf("push_token" to "token"), appId))
    }

    @Test fun registrationReplyMustComeFromThisApp() {
        assertFalse(RegistrationCleanup.registrationRetired(200, "io.homeassistant.companion.android", emptyMap(), appId))
        assertFalse(RegistrationCleanup.registrationRetired(200, null, null, appId))
        assertFalse(RegistrationCleanup.registrationRetired(500, appId, emptyMap(), appId))
    }

    @Test fun signingOutAfterRevocationRetiresOnTheFirstEndpointThatConfirms() {
        // Home Assistant already rejected the session, so only the webhook can still stop the rings.
        val tried = mutableListOf<String>()
        val retired = RegistrationCleanup.retireOnAny(listOf("http://local", "https://remote", "https://other")) {
            tried += it
            when (it) {
                "http://local" -> throw IOException("unreachable")
                "https://remote" -> true
                else -> error("should stop after the first confirmation")
            }
        }
        assertTrue(retired)
        assertEquals(listOf("http://local", "https://remote"), tried)
    }

    @Test fun signingOutAfterRevocationReportsWhenNoEndpointConfirms() {
        val tried = mutableListOf<String>()
        val retired = RegistrationCleanup.retireOnAny(listOf("http://local", "https://remote")) {
            tried += it
            if (it == "http://local") throw IOException("unreachable") else false
        }
        assertFalse(retired)
        assertEquals(listOf("http://local", "https://remote"), tried)
        assertFalse(RegistrationCleanup.retireOnAny(emptyList()) { true })
    }

    @Test fun aRetriedDisconnectKeepsTheCleanupWarning() {
        // The first Disconnect could not confirm the cleanup, then revoking the session failed.
        val saved = RegistrationCleanup.Outcome.of(false).saved
        // The retry skips the cleanup, so it must show the warning saved with the pending revocation.
        assertEquals(RegistrationCleanup.Outcome.STILL_REGISTERED, RegistrationCleanup.Outcome.fromSaved(saved))
        assertEquals(
            RegistrationCleanup.Outcome.REMOVABLE,
            RegistrationCleanup.Outcome.fromSaved(RegistrationCleanup.Outcome.of(true).saved),
        )
        assertEquals(
            RegistrationCleanup.Outcome.NONE,
            RegistrationCleanup.Outcome.fromSaved(RegistrationCleanup.Outcome.of(null).saved),
        )
        assertEquals(RegistrationCleanup.Outcome.NONE, RegistrationCleanup.Outcome.fromSaved(null))
    }
}
