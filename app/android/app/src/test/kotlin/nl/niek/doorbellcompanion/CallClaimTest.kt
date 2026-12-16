package nl.niek.doorbellcompanion

import nl.niek.doorbellcompanion.CallClaim.Result
import org.junit.Assert.assertEquals
import org.junit.Test

class CallClaimTest {
    private val claim = CallClaim("ring", "phone")

    @Test fun onlyConfirmedOwnerEndsOnce() {
        claim.answer()
        assertEquals(Result.IGNORE, claim.resolve("old", "other"))
        assertEquals(Result.OWNED, claim.resolve("ring", "phone"))
        assertEquals(Result.IGNORE, claim.resolve("ring", "other"))
        assertEquals(Result.ENDED, claim.finish())
        assertEquals(Result.IGNORE, claim.finish())
    }

    @Test fun quickHangupWaitsForWinner() {
        claim.answer()
        assertEquals(Result.IGNORE, claim.finish())
        assertEquals(Result.ENDED, claim.resolve("ring", "phone"))
        assertEquals(Result.IGNORE, claim.resolve("ring", "phone"))
    }

    @Test fun simultaneousLoserDoesNotHangUpOrDecline() {
        claim.answer()
        assertEquals(Result.ELSEWHERE, claim.resolve("ring", "other"))
        assertEquals(Result.IGNORE, claim.finish())
    }

    @Test fun lateInviteAndExplicitDeclineAreDifferent() {
        assertEquals(Result.ELSEWHERE, claim.resolve("ring", "other"))
        assertEquals(Result.IGNORE, claim.finish())
        val another = CallClaim("new", "phone")
        assertEquals(Result.DECLINED, another.finish())
        assertEquals(Result.IGNORE, another.finish())
    }
}
