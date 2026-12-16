package nl.niek.doorbellcompanion

import nl.niek.doorbellcompanion.CallClaim.Result
import org.junit.Assert.assertEquals
import org.junit.Test

class CallClaimTest {
    private val claim = CallClaim("ring", "phone")
    private val join = CallClaim("ring", "guest", joining = true)
    private val members = listOf("phone", "guest")

    @Test fun pickupAndLeaveRequireMatchingConfirmation() {
        claim.answer()
        assertEquals(Result.IGNORE, claim.resolve("old", "other", members, emptyList()))
        assertEquals(Result.CONNECTED, claim.resolve("ring", "phone", members, emptyList()))
        assertEquals(Result.LEAVE, claim.finish())
        assertEquals("leave", claim.request)
        assertEquals(Result.IGNORE, claim.resolve("ring", "phone", members, emptyList()))
        assertEquals(Result.LEFT, claim.resolve("ring", "phone", listOf("guest"), listOf("phone")))
        assertEquals(Result.IGNORE, claim.finish())
    }

    @Test fun quickHangupWaitsForPickup() {
        claim.answer()
        assertEquals(Result.IGNORE, claim.finish())
        assertEquals(Result.LEAVE, claim.resolve("ring", "phone", members, emptyList()))
    }

    @Test fun simultaneousLoserDoesNotHangUpOrDecline() {
        claim.answer()
        assertEquals(Result.ELSEWHERE, claim.resolve("ring", "other", listOf("other"), emptyList()))
        assertEquals(Result.IGNORE, claim.finish())
    }

    @Test fun lateInviteAndExplicitDeclineAreDifferent() {
        assertEquals(Result.ELSEWHERE, claim.resolve("ring", "other", listOf("other"), emptyList()))
        assertEquals(Result.IGNORE, claim.finish())
        val another = CallClaim("new", "phone")
        assertEquals(Result.DECLINED, another.finish())
        assertEquals(Result.IGNORE, another.finish())
    }

    @Test fun joinWaitsForOwnMembershipAndLeavesIndependently() {
        assertEquals("join", join.request)
        assertEquals(Result.IGNORE, join.resolve("ring", "phone", listOf("phone"), emptyList()))
        assertEquals(Result.JOINED, join.resolve("ring", "phone", members, emptyList()))
        assertEquals(Result.LEAVE, join.finish())
        assertEquals(Result.LEFT, join.resolve("ring", "phone", emptyList(), members))
    }

    @Test fun cancelledJoinDoesNotOpenMediaOrDecline() {
        assertEquals(Result.LEAVE, join.finish())
        assertEquals(Result.IGNORE, join.resolve("ring", "phone", members, emptyList()))
        assertEquals(Result.LEFT, join.resolve("ring", "phone", listOf("phone"), listOf("guest")))
    }

    @Test fun staleJoinIsRejected() {
        assertEquals(Result.EXPIRED, join.resolve("ring", "phone", emptyList(), listOf("phone")))
        assertEquals(Result.IGNORE, join.finish())
    }
}
