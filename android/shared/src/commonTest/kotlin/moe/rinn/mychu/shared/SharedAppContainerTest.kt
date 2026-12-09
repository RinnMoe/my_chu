package moe.rinn.mychu.shared

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * M1.1 acceptance for the shared container: it must keep the M0.1 bootstrap
 * contract, expose deterministic identity and close exactly once.
 */
class SharedAppContainerTest {
    @Test
    fun defaultContainerMirrorsTheBootstrapContract() {
        val container = SharedAppContainer()
        assertEquals(SharedBootstrap.MODULE_ID, container.moduleId)
        assertEquals(SharedBootstrap.MIGRATION_STAGE, container.migrationStage)
        assertEquals(SharedBootstrap.describe(), container.bootstrapIdentity)
        assertEquals(SharedBootstrap.describe(), container.describe())
        assertEquals(sharedPlatformName(), container.platformName)
    }

    @Test
    fun describeIsDeterministicAndHonoursTheInjectedPlatform() {
        val container = SharedAppContainer(platformName = "JvmHost")
        assertEquals("mychu-shared/M0.1@JvmHost", container.describe())
        assertEquals(container.describe(), container.describe())
        assertTrue(container.describe().endsWith("@JvmHost"))
        // Injecting a platform never rewrites the M0.1 bootstrap identity.
        assertEquals(SharedBootstrap.describe(), container.bootstrapIdentity)
    }

    @Test
    fun closeIsIdempotent() {
        val container = SharedAppContainer()
        assertFalse(container.isClosed)

        assertTrue(container.close())
        assertTrue(container.isClosed)

        assertFalse(container.close())
        assertFalse(container.close())
        assertTrue(container.isClosed)

        // Closing never changes the identity the container reports.
        assertEquals(SharedBootstrap.describe(), container.describe())
    }

    @Test
    fun containersDoNotShareLifecycleState() {
        val first = SharedAppContainer()
        val second = SharedAppContainer()
        assertTrue(first !== second)

        assertTrue(first.close())
        assertFalse(second.isClosed)
        assertTrue(second.close())
    }
}
