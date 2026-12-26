package nl.niek.doorbellcompanion

import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

class DoorbellErrorTest {
    @Test fun neverForwardsRawExceptionMessages() {
        val invalidReply = IllegalArgumentException("Unexpected response with private data")
            .userError(R.string.nativeSetupFailed)
        assertEquals(R.string.nativeSetupFailed, invalidReply.label)
        assertNull(invalidReply.argument)
        val network = IOException("https://server.example/api/webhook/private")
            .userError(R.string.nativeRegistrationFailed)
        assertEquals(R.string.nativeReachFailed, network.label)
        assertNull(network.argument)
    }

    @Test fun preservesRecoveryInstructionsAndHttpStatusUntilDisplay() {
        val pending = DoorbellError(R.string.nativeFinishSignOut)
        assertSame(pending, pending.userError(R.string.nativeSetupFailed))
        val response = DoorbellError(R.string.nativeHttpError, 409)
            .userError(R.string.nativeDisconnectFailed)
        assertEquals(R.string.nativeHttpError, response.label)
        assertEquals(409, response.argument)
    }
}
