package moe.rinn.mychu.cmp

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.core.view.WindowCompat
import moe.rinn.mychu.BuildConfig
import moe.rinn.mychu.MyChuApplication
import moe.rinn.mychu.sharedui.opensource.OpenSourceAction
import moe.rinn.mychu.sharedui.opensource.OpenSourceContent
import moe.rinn.mychu.sharedui.opensource.OpenSourceUiState
import moe.rinn.mychu.sharedui.theme.MyChuTheme
import moe.rinn.mychu.typed.CmpRouteId
import moe.rinn.mychu.typed.CmpRouteOutcome

/**
 * Non-exported Compose host Activity for `:shared-ui` routes (RIN-29 / T2).
 *
 * Strictly owns Android platform navigation concerns (Intent validation,
 * edge-to-edge system bar appearance, back handling, and Activity result
 * delivery) while delegating UI rendering to `:shared-ui` `commonMain`.
 * Never creates an extra `FlutterEngine` or `AppContainer`.
 */
class CmpHostActivity : ComponentActivity() {
    private var activePayload: CmpHostLaunchContract.LaunchPayload? = null
    private var resultDelivered: Boolean = false

    private val coordinator: CmpNavigationCoordinator
        get() = (application as MyChuApplication).appContainer.cmpNavigationCoordinator

    private val hostCloser = object : CmpNavigationCoordinator.HostCloser {
        override fun closeAsCancelled() {
            runOnUiThread {
                if (!isFinishing && !isDestroyed) {
                    finishWithOutcome(
                        outcome = CmpRouteOutcome.CANCELLED,
                        cancelledResult = true,
                    )
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val decoded = if (savedInstanceState != null) {
            CmpHostLaunchContract.decodeFromBundle(
                bundle = savedInstanceState,
                expectedProcessInstanceId = coordinator.processInstanceId,
            )
        } else {
            CmpHostLaunchContract.decodeFromIntent(
                intent = intent,
                expectedProcessInstanceId = coordinator.processInstanceId,
            )
        }

        val payload = (decoded as? CmpHostLaunchContract.DecodeLaunchResult.Valid)?.payload
        if (payload == null ||
            !coordinator.isActiveSession(
                candidateProcessId = payload.processInstanceId,
                sessionToken = payload.sessionToken,
                requestId = payload.requestId,
            ) ||
            !coordinator.attachHost(payload.sessionToken, hostCloser)
        ) {
            val rawIdentity = CmpHostLaunchContract.extractRawLaunchIdentity(
                intent = intent,
                bundle = savedInstanceState,
            )
            if (payload != null) {
                setResult(
                    Activity.RESULT_CANCELED,
                    CmpHostLaunchContract.writeResultToIntent(
                        intent = Intent(),
                        processInstanceId = payload.processInstanceId,
                        sessionToken = payload.sessionToken,
                        requestId = payload.requestId,
                        outcome = CmpRouteOutcome.DISMISSED,
                    ),
                )
            } else if (rawIdentity != null && !rawIdentity.processInstanceId.isNullOrBlank()) {
                setResult(
                    Activity.RESULT_CANCELED,
                    CmpHostLaunchContract.writeResultToIntent(
                        intent = Intent(),
                        processInstanceId = rawIdentity.processInstanceId,
                        sessionToken = rawIdentity.sessionToken,
                        requestId = rawIdentity.requestId,
                        outcome = CmpRouteOutcome.DISMISSED,
                    ),
                )
            } else {
                setResult(Activity.RESULT_CANCELED)
            }
            finish()
            return
        }
        activePayload = payload

        enableEdgeToEdge()
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        controller.isAppearanceLightStatusBars = !payload.isDark
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            controller.isAppearanceLightNavigationBars = !payload.isDark
        }

        onBackPressedDispatcher.addCallback(
            this,
            object : OnBackPressedCallback(true) {
                override fun handleOnBackPressed() {
                    finishWithOutcome(CmpRouteOutcome.DISMISSED)
                }
            },
        )

        val themeSnapshot = payload.toThemeSnapshot()
        setContent {
            MyChuTheme(snapshot = themeSnapshot) {
                when (payload.route) {
                    CmpRouteId.OPEN_SOURCE -> {
                        OpenSourceContent(
                            state = OpenSourceUiState.default(),
                            glassEnabled = isAdaptiveGlassRuntimeEnabled(
                                buildType = BuildConfig.BUILD_TYPE,
                                runtimeFlagEnabled = BuildConfig.MYCHU_CMP_ADAPTIVE_GLASS,
                                productionBuildEnabled = BuildConfig.MYCHU_CMP_ADAPTIVE_GLASS_PRODUCTION,
                            ),
                            onAction = { action ->
                                when (action) {
                                    OpenSourceAction.NavigateBack ->
                                        finishWithOutcome(CmpRouteOutcome.DISMISSED)
                                    is OpenSourceAction.OpenExternalUrl ->
                                        finishWithOutcome(CmpRouteOutcome.OPEN_EXTERNAL_URL, action.url)
                                    OpenSourceAction.OpenThirdPartyLicenses ->
                                        finishWithOutcome(CmpRouteOutcome.OPEN_THIRD_PARTY_LICENSES)
                                }
                            },
                        )
                    }
                }
            }
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        activePayload?.let { payload ->
            CmpHostLaunchContract.writeToBundle(outState, payload)
        }
    }

    override fun onDestroy() {
        val payload = activePayload
        if (payload != null) {
            coordinator.detachHost(payload.sessionToken, hostCloser)
            if (isFinishing) {
                coordinator.onHostActivityFinished(payload.sessionToken)
            }
        }
        super.onDestroy()
    }

    private fun finishWithOutcome(
        outcome: CmpRouteOutcome,
        url: String? = null,
        cancelledResult: Boolean = false,
    ) {
        if (resultDelivered) return
        resultDelivered = true
        val payload = activePayload
        if (payload != null) {
            val resultIntent = CmpHostLaunchContract.writeResultToIntent(
                intent = Intent(),
                processInstanceId = payload.processInstanceId,
                sessionToken = payload.sessionToken,
                requestId = payload.requestId,
                outcome = outcome,
                url = url,
            )
            setResult(
                if (cancelledResult) Activity.RESULT_CANCELED else Activity.RESULT_OK,
                resultIntent,
            )
        } else {
            setResult(Activity.RESULT_CANCELED)
        }
        finish()
    }

    internal companion object {
        fun isAdaptiveGlassPilotEnabled(buildType: String, flagEnabled: Boolean): Boolean =
            isAdaptiveGlassRuntimeEnabled(
                buildType = buildType,
                runtimeFlagEnabled = flagEnabled,
                productionBuildEnabled = false,
            )

        fun isAdaptiveGlassRuntimeEnabled(
            buildType: String,
            runtimeFlagEnabled: Boolean,
            productionBuildEnabled: Boolean,
        ): Boolean =
            runtimeFlagEnabled &&
                if (productionBuildEnabled) {
                    buildType == "release"
                } else {
                    buildType == "debug"
                }
    }
}
