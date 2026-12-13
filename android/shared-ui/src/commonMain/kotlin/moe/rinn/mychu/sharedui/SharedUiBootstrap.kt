package moe.rinn.mychu.sharedui

import moe.rinn.mychu.shared.SharedBootstrap

/**
 * Bootstrap identity of the `:shared-ui` CMP module (RIN-29 / T1).
 *
 * Proves that `:shared-ui` consumes `:shared` in `commonMain` without adding
 * any reverse dependency or platform-specific UI imports.
 */
object SharedUiBootstrap {
    /** Stable module identifier for shared UI. */
    const val MODULE_ID: String = "mychu-shared-ui"

    /** Identifier re-exported from `:shared` to verify the one-way dependency. */
    fun coreModuleId(): String = SharedBootstrap.MODULE_ID

    /** Full bootstrap identity of the underlying `:shared` core module. */
    fun coreDescribe(): String = SharedBootstrap.describe()

    /** Deterministic runtime description of the `:shared-ui` module. */
    fun describe(): String = "$MODULE_ID@${SharedBootstrap.platformName()}"
}
