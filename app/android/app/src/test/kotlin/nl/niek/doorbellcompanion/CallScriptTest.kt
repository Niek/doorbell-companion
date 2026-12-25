package nl.niek.doorbellcompanion

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CallScriptTest {
    @Test
    fun adminPhonesOnlyWriteMissingOrOlderScriptsOfTheirOwn() {
        assertEquals(CallScript.Install.WRITE, CallScript.install(existingMarker = null, exists = false))
        assertEquals(CallScript.Install.WRITE, CallScript.install(existingMarker = 1, exists = true))
        assertEquals(CallScript.Install.KEEP_OURS, CallScript.install(existingMarker = CallScript.VERSION, exists = true))
        assertEquals(CallScript.Install.KEEP_OURS, CallScript.install(existingMarker = CallScript.VERSION + 1, exists = true))
        // A script someone else saved under the same ID.
        assertEquals(CallScript.Install.LEAVE_ALONE, CallScript.install(existingMarker = null, exists = true))
    }

    @Test
    fun theVersionComesFromTheServiceDescriptionMarker() {
        assertEquals(3, CallScript.version("Lets phones signal calls. doorbell_companion_script: 3"))
        assertEquals(12, CallScript.version("doorbell_companion_script:12 and more text"))
        // Someone else's script under the same ID has no marker, so phones never call it.
        assertNull(CallScript.version("Turns on the porch light"))
        assertNull(CallScript.version(""))
        assertNull(CallScript.version(null))
        assertNull(CallScript.version("my_doorbell_companion_script: 3"))

        assertTrue(CallScript.compatible(CallScript.VERSION))
        assertTrue(CallScript.compatible(CallScript.VERSION + 1))
        assertFalse(CallScript.compatible(2))
        assertFalse(CallScript.compatible(null))
    }

    @Test
    fun aFailedScriptCheckRetriesInsteadOfStoppingTheCall() {
        var checks = 0
        // A timeout from /api/services: retry, don't give up on the ring.
        assertNull(CallScript.useScript(cached = false, isAdmin = false) { checks++; throw java.io.IOException("timeout") })
        // Home Assistant confirmed the script is missing or incompatible.
        assertEquals(false, CallScript.useScript(cached = false, isAdmin = false) { checks++; false })
        assertEquals(true, CallScript.useScript(cached = false, isAdmin = false) { checks++; true })
        assertEquals(3, checks)
        // A cached marker, or an admin's event fallback, needs no check.
        assertEquals(true, CallScript.useScript(cached = true, isAdmin = false) { error("not checked") })
        assertEquals(false, CallScript.useScript(cached = false, isAdmin = true) { error("not checked") })
    }

    @Test
    fun onlyARepliedStateForThisRingIsValid() {
        assertTrue(CallScript.validState("r1", "r1", "a", listOf("a"), emptyList()))
        assertTrue(CallScript.validState("r1", "r1", "a", emptyList(), listOf("a")))
        // Only {"status": "ok"}, another ring, no owner or lists with other values.
        assertFalse(CallScript.validState("r1", null, null, null, null))
        assertFalse(CallScript.validState("r1", "r2", "a", listOf("a"), emptyList()))
        assertFalse(CallScript.validState("r1", "r1", "", listOf("a"), emptyList()))
        assertFalse(CallScript.validState("r1", "r1", 5, listOf("a"), emptyList()))
        assertFalse(CallScript.validState("r1", "r1", "a", listOf("a", 1), emptyList()))
        assertFalse(CallScript.validState("r1", "r1", "a", listOf("a"), null))
    }

    @Test
    fun aQuickHangUpSendsAnswerThenOneLeave() {
        val replies = ScriptReplies()
        val sent = mutableListOf<String>()
        var nextId = 0
        val claim = CallClaim("r1", "me")
        fun send() {
            val action = claim.request ?: return
            if (replies.isPending(action)) return
            replies.reserve(++nextId, action)
            sent += action
        }

        claim.answer()
        send()
        // Hung up before HA confirmed the pickup: wait for the confirmation.
        assertEquals(CallClaim.Result.IGNORE, claim.finish())
        // The reply can come back before the send call returns; the ID is already recorded.
        assertEquals(ScriptReplies.Next.RESOLVE, replies.reply(1, true, null, "ok", true))
        assertEquals(CallClaim.Result.LEAVE, claim.resolve("r1", "me", listOf("me"), emptyList()))
        send()
        if (replies.isEmpty) send() // The reply handler asks again only when nothing is outstanding.
        assertEquals(listOf("answer", "leave"), sent)
    }

    @Test
    fun invalidAndMalformedRepliesStop() {
        val replies = ScriptReplies()
        replies.reserve(1, "check")
        assertEquals(ScriptReplies.Next.STOP, replies.reply(1, true, null, "invalid", false))
        replies.reserve(2, "check")
        assertEquals(ScriptReplies.Next.STOP, replies.reply(2, true, null, null, false))
        replies.reserve(3, "check")
        assertEquals(ScriptReplies.Next.STOP, replies.reply(3, false, "unauthorized", null, false))
    }

    @Test
    fun okRepliesWithoutACallStateStopWithoutResettingTimeouts() {
        val replies = ScriptReplies(maxTimeouts = 1)
        replies.reserve(1, "check")
        assertEquals(ScriptReplies.Next.RESEND, replies.reply(1, true, null, "timeout", false))
        // Five {"status": "ok"} replies used to reset the count and send a check each time.
        replies.reserve(2, "check")
        assertEquals(ScriptReplies.Next.STOP, replies.reply(2, true, null, "ok", false))
        replies.reserve(3, "check")
        assertEquals(ScriptReplies.Next.STOP, replies.reply(3, true, null, "timeout", false))
    }

    @Test
    fun timeoutsAreRetriedAFewTimesThenStop() {
        val replies = ScriptReplies(maxTimeouts = 3)
        val outcomes = (1..4).map { id ->
            replies.reserve(id, "check")
            replies.reply(id, true, null, "timeout", false)
        }
        assertEquals(List(3) { ScriptReplies.Next.RESEND } + ScriptReplies.Next.STOP, outcomes)

        // An answer in between starts the count again.
        val fresh = ScriptReplies(maxTimeouts = 1)
        fresh.reserve(1, "check")
        assertEquals(ScriptReplies.Next.RESEND, fresh.reply(1, true, null, "timeout", false))
        fresh.reserve(2, "check")
        assertEquals(ScriptReplies.Next.RESOLVE, fresh.reply(2, true, null, "ok", true))
        fresh.reserve(3, "check")
        assertEquals(ScriptReplies.Next.RESEND, fresh.reply(3, true, null, "timeout", false))
    }

    @Test
    fun overlappingNotFoundRepliesOnlyFallBackOnce() {
        val replies = ScriptReplies()
        replies.reserve(1, "check")
        replies.reserve(2, "answer")
        assertEquals(ScriptReplies.Next.FALLBACK, replies.reply(1, false, "not_found", null, false))
        // The second not_found must not close the fallback before the answer goes out.
        assertEquals(ScriptReplies.Next.IGNORE, replies.reply(2, false, "not_found", null, false))
        assertTrue(replies.isEmpty)
    }

    @Test
    fun repliesFromAnEarlierSocketAreNotOurs() {
        val replies = ScriptReplies()
        replies.reserve(7, "check")
        replies.reset()
        assertNull(replies.reply(7, true, null, "ok", true))
        assertFalse(replies.isPending("check"))
    }
}
