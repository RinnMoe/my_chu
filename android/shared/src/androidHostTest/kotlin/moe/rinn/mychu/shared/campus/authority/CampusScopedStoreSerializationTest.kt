package moe.rinn.mychu.shared.campus.authority

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking

private class BlockingScopedStorePort : CampusScopedStorePort {
    val entries = mutableMapOf<String, String>()
    val entered = CountDownLatch(1)
    val release = CountDownLatch(1)

    override fun read(storageKey: String): String? = entries[storageKey]

    override fun write(storageKey: String, value: String): Boolean {
        entered.countDown()
        release.await(5, TimeUnit.SECONDS)
        entries[storageKey] = value
        return true
    }

    override fun delete(storageKey: String): Boolean = entries.remove(storageKey) != null
}

class CampusScopedStoreSerializationTest {
    @Test
    fun scopedPutHoldsTheAuthorityMailboxAcrossValidationAndStoreWrite() = runBlocking {
        val blockingPort = BlockingScopedStorePort()
        val fixture = AuthorityFixture(scopedStoreOverride = blockingPort)
        val authority = fixture.admittedKmp()
        val guard = assertNotNull(authority.captureFence("svc").fence).guard

        val put = async(Dispatchers.Default) {
            authority.scopedStore.putAsTrustedHost(guard, "cache-key", "value")
        }
        assertTrue(blockingPort.entered.await(5, TimeUnit.SECONDS))
        val lifecycleChange = async(Dispatchers.Default) {
            authority.advanceCacheGeneration()
        }
        // The lifecycle transition must wait for the validated scoped write;
        // it cannot interleave between guard validation and persistence.
        delay(100)
        assertFalse(lifecycleChange.isCompleted)
        blockingPort.release.countDown()
        assertEquals(CampusAuthorityCode.OK, put.await().code)
        assertEquals(CampusAuthorityCode.OK, lifecycleChange.await().code)
        assertEquals(
            CampusAuthorityCode.STALE_GUARD,
            authority.scopedStore.putAsTrustedHost(guard, "cache-key", "late").code,
        )
        assertEquals("value", blockingPort.entries.values.single())
    }
}
