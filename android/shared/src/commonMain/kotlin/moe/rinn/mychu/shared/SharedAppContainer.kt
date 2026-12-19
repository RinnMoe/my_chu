package moe.rinn.mychu.shared

import kotlin.concurrent.atomics.AtomicBoolean
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import moe.rinn.mychu.shared.holidays.PublicHolidayService
import moe.rinn.mychu.shared.storage.CourseRecordPilotService

/**
 * Minimal process-wide container owned by the shared KMP module (RIN-25 / M1.1).
 *
 * The host supplies any platform I/O through service ports. This container
 * does not depend on Android or Flutter types.
 *
 * The host `:app` module (`AppContainer`) is the single lifecycle owner of this
 * instance per process. That instance is never recreated when an Activity or a
 * FlutterEngine is rebuilt.
 */
@OptIn(ExperimentalAtomicApi::class)
class SharedAppContainer(
    /** Platform backing this build. Injectable so host tests stay deterministic. */
    val platformName: String = sharedPlatformName(),
    publicHolidayFactory: (() -> PublicHolidayService)? = null,
    courseRecordPilotFactory: (() -> CourseRecordPilotService)? = null,
) {
    val publicHolidays: PublicHolidayService? by lazy {
        if (isClosed) null else publicHolidayFactory?.invoke()
    }

    /** Debug-only isolated CourseRecordStore pilot; null in default builds. */
    val courseRecordPilot: CourseRecordPilotService? by lazy {
        if (isClosed) null else courseRecordPilotFactory?.invoke()
    }

    /** Stable module identifier, re-exported so callers need not reach for [SharedBootstrap]. */
    val moduleId: String = SharedBootstrap.MODULE_ID

    /** Migration stage that introduced this container. */
    val migrationStage: String = SharedBootstrap.MIGRATION_STAGE

    /**
     * Bootstrap identity produced by [SharedBootstrap.describe].
     *
     * Captured once at construction so a container always reports the M0.1
     * contract it was built against, whatever lifecycle state it reaches later.
     */
    val bootstrapIdentity: String = SharedBootstrap.describe()

    private val closedState = AtomicBoolean(false)

    /** True once [close] completed. */
    val isClosed: Boolean get() = closedState.load()

    /**
     * Deterministic runtime description: module, stage and platform.
     *
     * Equal to [bootstrapIdentity] for the default constructor and a pure
     * function of the injected [platformName] otherwise, so a host test can pin
     * the value without depending on the current target.
     */
    fun describe(): String = "$moduleId/$migrationStage@$platformName"

    /**
     * Releases everything this container holds.
     *
     * Atomically idempotent: even under concurrent callers, exactly one call
     * transitions the state and returns `true`; every subsequent call returns
     * `false`. In production, `AppContainer` is the single lifecycle owner.
     */
    fun close(): Boolean = closedState.compareAndSet(expectedValue = false, newValue = true)
}
