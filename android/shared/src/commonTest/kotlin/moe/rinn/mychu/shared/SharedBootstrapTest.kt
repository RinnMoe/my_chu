package moe.rinn.mychu.shared

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class SharedBootstrapTest {
    @Test
    fun moduleIdentityIsStable() {
        assertEquals("mychu-shared", SharedBootstrap.MODULE_ID)
        assertEquals("M0.1", SharedBootstrap.MIGRATION_STAGE)
    }

    @Test
    fun describeComposesIdentityAndPlatform() {
        assertEquals("mychu-shared/M0.1@Android", SharedBootstrap.describe())
        assertEquals(SharedBootstrap.describe(), SharedBootstrap.describe())
    }

    @Test
    fun platformImplementationIsResolvedForThisTarget() {
        val platformName = SharedBootstrap.platformName()
        assertEquals(sharedPlatformName(), platformName)
        assertTrue(platformName.isNotBlank())
        // M0.1 ships the Android target only, so the expect/actual pair resolves here.
        assertEquals("Android", platformName)
    }

    @Test
    fun describeNeverLeaksTheExpectDeclarationName() {
        assertFalse(SharedBootstrap.describe().contains("expect"))
        assertTrue(SharedBootstrap.describe().endsWith("@Android"))
    }
}
