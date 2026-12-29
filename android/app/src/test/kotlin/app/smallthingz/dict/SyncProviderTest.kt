package app.smallthingz.dict

import com.smallthingz.mysync.client.Identity
import com.smallthingz.mysync.client.Result
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class SyncProviderTest {
    private val original = Identity("a".repeat(64), "b".repeat(64), "c".repeat(64))

    @Test fun retainedIdentityCapturesFreshPassEpoch() = runBlocking {
        val restarted = original.copy(epoch = "d".repeat(64))
        var inspections = 0
        assertEquals(original, learningIdentity(original.account, original.local) {
            inspections++
            original
        })
        assertEquals(restarted, learningIdentity(original.account, original.local) {
            inspections++
            restarted
        })
        assertEquals(2, inspections)
    }

    @Test fun completeBindingRejectsAccountOrLocalChange() = runBlocking {
        for (changed in listOf(original.copy(account = "d".repeat(64)), original.copy(local = "d".repeat(64)))) {
            try {
                learningIdentity(original.account, original.local) { changed }
                fail("another binding was adopted")
            } catch (_: SyncAccountChanged) { }
        }
    }

    @Test fun legacyAccountCapturesOnlyMatchingLocalIdentity() = runBlocking {
        assertEquals(original, learningIdentity(original.account, null) { original })
        assertEquals(original, learningIdentity(null, null) { original })
    }

    @Test fun anotherAccountCannotReplaceLegacyBinding() = runBlocking {
        try {
            learningIdentity("c".repeat(64), null) { original }
            fail("another account was adopted")
        } catch (_: SyncAccountChanged) { }
    }

    @Test fun partialOrInvalidRetainedIdentityDoesNotRecapture() = runBlocking {
        for ((account, local) in listOf(null to original.local, "invalid" to original.local)) {
            try {
                learningIdentity(account, local) { error("unexpected identity capture") }
                fail("invalid binding accepted")
            } catch (_: SyncAccountChanged) { }
        }
    }

    @Test fun absentEmptyAndBoundaryValuesRemainDistinct() {
        assertNull(Result.Absent.learningBytes())
        assertArrayEquals(ByteArray(0), Result.Ok(ByteArray(0)).learningBytes())
        val bytes = ByteArray(32768) { it.toByte() }
        assertArrayEquals(bytes, Result.Ok(bytes).learningBytes())
        assertThrows(SyncProviderFailure::class.java) { Result.Ok(ByteArray(32769)).learningBytes() }
    }

    @Test fun providerFailuresCannotBecomeValuesOrRebind() {
        assertThrows(SyncAccountChanged::class.java) { Result.AccountChanged.learningValue() }
        for (failure in listOf(Result.Rejected, Result.Unavailable, Result.Cancelled, Result.TimedOut, Result.Unknown)) {
            assertThrows(SyncProviderFailure::class.java) { failure.learningBytes() }
        }
        val owner = assertThrows(SyncProviderFailure::class.java) { Result.OwnerChanged.learningValue() }
        assertEquals("Sync provider changed", owner.status)
        val unknown = assertThrows(SyncProviderFailure::class.java) { Result.Unknown.learningValue() }
        assertEquals("Sync outcome unknown", unknown.status)
    }
}
