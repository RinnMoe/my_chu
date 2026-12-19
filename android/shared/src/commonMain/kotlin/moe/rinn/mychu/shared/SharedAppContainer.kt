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

    private sealed interface WeatherLifecycle {
        data object Uninitialized : WeatherLifecycle
        data object Creating : WeatherLifecycle
        data object Closed : WeatherLifecycle
        data class Ready(val service: CampusWeatherService) : WeatherLifecycle
    }

    private val weatherLifecycle = AtomicReference<WeatherLifecycle>(WeatherLifecycle.Uninitialized)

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
            while (true) {
                when (val state = weatherLifecycle.load()) {
                    WeatherLifecycle.Closed -> return null
                    is WeatherLifecycle.Ready -> return if (isClosed) null else state.service
                    // A different caller owns the single in-progress creation.
                    // Never spin here; concurrent close can transition Creating
                    // directly to Closed without waiting for the factory.
                    WeatherLifecycle.Creating -> return null
                    WeatherLifecycle.Uninitialized -> {
                        val factory = weatherFactory ?: return null
                        if (!weatherLifecycle.compareAndSet(
                                WeatherLifecycle.Uninitialized,
                                WeatherLifecycle.Creating,
                            )
                        ) {
                            continue
                        }
                        val created = try {
                            factory()
                        } catch (error: Throwable) {
                            weatherLifecycle.compareAndSet(
                                WeatherLifecycle.Creating,
                                WeatherLifecycle.Uninitialized,
                            )
                            throw error
                        }
                        val ready = WeatherLifecycle.Ready(created)
                        if (weatherLifecycle.compareAndSet(WeatherLifecycle.Creating, ready)) {
                            if (isClosed) {
                                if (weatherLifecycle.compareAndSet(ready, WeatherLifecycle.Closed)) {
                                    created.close()
                                }
                                return null
                            }
                            return created
                        }
                        // close() won the Creating -> Closed race; release the created client.
                        created.close()
                        return null
                    }
                }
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
        val first = closedState.compareAndSet(expectedValue = false, newValue = true)
        if (!first) return false
        while (true) {
            when (val state = weatherLifecycle.load()) {
                WeatherLifecycle.Uninitialized -> {
                    if (weatherLifecycle.compareAndSet(state, WeatherLifecycle.Closed)) {
                        return true
                    }
                }

                WeatherLifecycle.Creating -> {
                    if (weatherLifecycle.compareAndSet(state, WeatherLifecycle.Closed)) {
                        return true
                    }
                }

                is WeatherLifecycle.Ready -> {
                    if (weatherLifecycle.compareAndSet(state, WeatherLifecycle.Closed)) {
                        state.service.close()
                        return true
                    }
                }

                WeatherLifecycle.Closed -> return true
            }
        }
    }
}
