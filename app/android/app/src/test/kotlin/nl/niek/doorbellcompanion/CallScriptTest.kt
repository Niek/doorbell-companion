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
    fun onlyAVersionReplyFromACompatibleScriptCounts() {
        assertTrue(CallScript.compatible("ok", 2))
        assertTrue(CallScript.compatible("ok", 3))
        assertFalse(CallScript.compatible("ok", 1))
        // The first version of the script has no version request and calls it invalid.
        assertFalse(CallScript.compatible("invalid", null))
        assertFalse(CallScript.compatible(null, null))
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
        assertEquals(ScriptReplies.Next.RESOLVE, replies.reply(1, true, null, "ok"))
        assertEquals(CallClaim.Result.LEAVE, claim.resolve("r1", "me", listOf("me"), emptyList()))
        send()
        if (replies.isEmpty) send() // The reply handler asks again only when nothing is outstanding.
        assertEquals(listOf("answer", "leave"), sent)
    }

    @Test
    fun invalidAndMalformedRepliesStop() {
        val replies = ScriptReplies()
        replies.reserve(1, "check")
        assertEquals(ScriptReplies.Next.STOP, replies.reply(1, true, null, "invalid"))
        replies.reserve(2, "check")
        assertEquals(ScriptReplies.Next.STOP, replies.reply(2, true, null, null))
        replies.reserve(3, "check")
        assertEquals(ScriptReplies.Next.STOP, replies.reply(3, false, "unauthorized", null))
    }

    @Test
    fun timeoutsAreRetriedAFewTimesThenStop() {
        val replies = ScriptReplies(maxTimeouts = 3)
        val outcomes = (1..4).map { id ->
            replies.reserve(id, "check")
            replies.reply(id, true, null, "timeout")
        }
        assertEquals(List(3) { ScriptReplies.Next.RESEND } + ScriptReplies.Next.STOP, outcomes)

        // An answer in between starts the count again.
        val fresh = ScriptReplies(maxTimeouts = 1)
        fresh.reserve(1, "check")
        assertEquals(ScriptReplies.Next.RESEND, fresh.reply(1, true, null, "timeout"))
        fresh.reserve(2, "check")
        assertEquals(ScriptReplies.Next.RESOLVE, fresh.reply(2, true, null, "ok"))
        fresh.reserve(3, "check")
        assertEquals(ScriptReplies.Next.RESEND, fresh.reply(3, true, null, "timeout"))
    }

    @Test
    fun overlappingNotFoundRepliesOnlyFallBackOnce() {
        val replies = ScriptReplies()
        replies.reserve(1, "check")
        replies.reserve(2, "answer")
        assertEquals(ScriptReplies.Next.FALLBACK, replies.reply(1, false, "not_found", null))
        // The second not_found must not close the fallback before the answer goes out.
        assertEquals(ScriptReplies.Next.IGNORE, replies.reply(2, false, "not_found", null))
        assertTrue(replies.isEmpty)
    }

    @Test
    fun repliesFromAnEarlierSocketAreNotOurs() {
        val replies = ScriptReplies()
        replies.reserve(7, "check")
        replies.reset()
        assertNull(replies.reply(7, true, null, "ok"))
        assertFalse(replies.isPending("check"))
    }
}
