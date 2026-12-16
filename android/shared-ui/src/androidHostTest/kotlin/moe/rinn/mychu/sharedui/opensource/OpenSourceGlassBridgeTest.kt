package moe.rinn.mychu.sharedui.opensource

import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * Verifies that `:shared-ui` compiled the expected `OpenSourceGlassBridge`
 * source set (`glassDisabledMain` vs `glassEnabledMain`) and matches whether
 * AdaptiveGlass classes are present on the classpath.
 */
class OpenSourceGlassBridgeTest {
    @Test
    fun compiledSourceSetAndClasspathMatchExpectedPilotFlag() {
        val rawExpected = requireNotNull(System.getProperty("mychu.expected.adaptiveGlassCompiledIn")) {
            "Gradle Test task must pass -Dmychu.expected.adaptiveGlassCompiledIn=true|false"
        }
        val expectedCompiledIn = rawExpected.toBooleanStrict()

        assertEquals(expectedCompiledIn, OpenSourceGlassBridge.isCompiledIn)

        val glassClassPresent = runCatching {
            Class.forName("moe.rinn.adaptiveglass.GlassHost")
        }.isSuccess
        assertEquals(expectedCompiledIn, glassClassPresent)
    }
}
