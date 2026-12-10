package moe.rinn.mychu.shared

/**
 * Bootstrap identity of the shared KMP module.
 *
 * M0.1 only proves the module can be built, tested and called from `:app`.
 * Nothing here reads configuration, touches the filesystem or allocates state,
 * so every member is a pure function of compile-time constants.
 */
object SharedBootstrap {
    /** Stable module identifier, independent of build variant and platform. */
    const val MODULE_ID: String = "mychu-shared"

    /** Migration stage this module content was introduced with. */
    const val MIGRATION_STAGE: String = "M0.1"

    /**
     * Deterministic short description used by call sites and tests.
     * The platform suffix comes from the `expect`/`actual` declaration below.
     */
    fun describe(): String = "$MODULE_ID/$MIGRATION_STAGE@${sharedPlatformName()}"

    /** Name of the platform backing this build, e.g. `Android`. */
    fun platformName(): String = sharedPlatformName()
}

/**
 * Platform name of the current target.
 *
 * Declared per target so common code never inspects Android-specific APIs.
 */
expect fun sharedPlatformName(): String
