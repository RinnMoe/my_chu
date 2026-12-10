package moe.rinn.mychu

import moe.rinn.mychu.shared.SharedBootstrap
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * M0.1 acceptance: `:app` resolves `:shared` on both the compile and the runtime classpath.
 *
 * The probe calls the shared module directly and through the app's own entry point,
 * so a missing dependency or a broken `expect`/`actual` pair fails here.
 */
class SharedBootstrapIntegrationTest {
    @Test
    fun appResolvesSharedModuleAtCompileAndRuntime() {
        assertEquals("mychu-shared", SharedBootstrap.MODULE_ID)
        assertEquals("Android", SharedBootstrap.platformName())
        assertTrue(SharedBootstrap.describe().startsWith("mychu-shared/M0.1@"))
    }

    @Test
    fun applicationProbeDelegatesToSharedModule() {
        assertEquals(SharedBootstrap.describe(), MyChuApplication.sharedBootstrapIdentity())
    }
}
