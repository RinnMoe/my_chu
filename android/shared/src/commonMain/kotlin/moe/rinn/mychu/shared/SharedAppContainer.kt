package moe.rinn.mychu.shared

import kotlin.concurrent.atomics.AtomicBoolean
import kotlin.concurrent.atomics.AtomicReference
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import moe.rinn.mychu.shared.holidays.PublicHolidayService
import moe.rinn.mychu.shared.storage.CourseRecordPilotService
import moe.rinn.mychu.shared.weather.CampusWeatherService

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
    private val weatherFactory: (() -> CampusWeatherService)? = null,
) {
    val publicHolidays: PublicHolidayService? by lazy {
        if (isClosed) null else publicHolidayFactory?.invoke()
    }

    /** Debug-only isolated CourseRecordStore pilot; null in default builds. */
    val courseRecordPilot: CourseRecordPilotService? by lazy {
        if (isClosed) null else courseRecordPilotFactory?.invoke()
    }

    private val weatherService = AtomicReference<CampusWeatherService?>(null)
    private val weatherCreating = AtomicBoolean(false)

    /**
     * Debug-only weather pilot. Created at most once on first access, never
     * during close when this factory was not enabled or never materialized.
     * The container owns the single close call for a created service/client.
     * Another thread observing an in-progress creation gets null immediately;
     * neither access nor close waits or spins on a factory in another thread.
     */
    val weather: CampusWeatherService?
        get() {
            if (isClosed) return null
            weatherService.load()?.let { return if (isClosed) null else it }
            val factory = weatherFactory ?: return null
            if (!weatherCreating.compareAndSet(expectedValue = false, newValue = true)) return null
            return try {
                if (isClosed) return null
                weatherService.load()?.let { return if (isClosed) null else it }
                val created = factory()
                if (isClosed) {
                    created.close()
                    return null
                }
                weatherService.store(created)
                // Re-check close() race after publishing the reference, still under weatherCreating.
                if (isClosed) {
                    weatherService.exchange(null)?.close()
                    return null
                }
                created
            } finally {
                weatherCreating.store(false)
            }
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
     * Marks the container closed and releases a materialized weather-pilot
     * service once. Closing never invokes a weather factory that was not used.
     *
     * Atomically idempotent: even under concurrent callers, exactly one call
     * transitions the state and returns `true`; every subsequent call returns
     * `false`. In production, `AppContainer` is the single lifecycle owner.
     */
    fun close(): Boolean {
        if (!closedState.compareAndSet(expectedValue = false, newValue = true)) return false
        weatherService.exchange(null)?.close()
        return true
    }
}
