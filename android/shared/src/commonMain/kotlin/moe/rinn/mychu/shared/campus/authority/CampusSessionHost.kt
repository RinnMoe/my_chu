package moe.rinn.mychu.shared.campus.authority

/**
 * Isolated S1 process-host skeleton around one [CampusSessionAuthority].
 *
 * This host is intentionally NOT created or registered by
 * SharedAppContainer/AppContainer, MainActivity, or any Flutter/Pigeon
 * bridge. The S1 instance is constructed only by isolated tests or an
 * explicit S4 candidate composition root. That later composition root owns
 * the process-wide singleton so Activity/FlutterEngine rebuilds cannot
 * create a second authority.
 *
 * The host exposes only lifecycle snapshots and the authority-owned scoped
 * store. It never exposes the credential vault, transport, or raw secrets.
 */
class CampusSessionHost(
    private val authorityCore: CampusSessionAuthority,
) {
    val scopedStore: CampusScopedStore get() = authorityCore.scopedStore

    suspend fun open(): CampusAuthorityOpenResult = authorityCore.open()

    suspend fun recover(): CampusAuthorityCommandResult = authorityCore.recover()

    suspend fun snapshot(): CampusAuthoritySnapshot = authorityCore.snapshot()

    /**
     * Host-composition access for S1 tests and future in-module authority
     * wiring. It is internal to the shared module, not a business API.
     */
    internal val core: CampusSessionAuthority get() = authorityCore
}
