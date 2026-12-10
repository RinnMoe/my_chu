package moe.rinn.mychu

import android.content.Context
import android.os.Build
import com.hjq.device.compat.DeviceBrand
import com.hjq.device.compat.DeviceMarketName
import com.hjq.device.compat.DeviceOs

/**
 * Single source of the six device-profile fields and their cleansing rules.
 *
 * The legacy method channel and the typed Pigeon bridge both read the profile
 * through this object, so the two transports can never drift in field set,
 * per-field failure handling, or text normalization. The rules themselves are
 * unchanged from the original channel implementation: trim, replace ASCII
 * control characters with a space, cap at 128 characters, and treat a blank
 * result as absent.
 *
 * Dart remains the authoritative sanitizer: [AndroidDeviceProfile] applies the
 * same fail-closed normalization and additionally rejects URL- or
 * credential-shaped text, so a future change here cannot widen what Dart
 * accepts.
 */
internal object DeviceCompatProfileSource {
    /** The six legacy profile fields, before conversion to a transport shape. */
    data class Snapshot(
        val brandName: String?,
        val marketName: String?,
        val osName: String?,
        val osVersionName: String?,
        val osMajorVersion: Int?,
        val androidSdkInt: Int,
    ) {
        /** Field names and order of the legacy `getProfile` map payload. */
        fun toLegacyMap(): Map<String, Any?> = mapOf(
            "brandName" to brandName,
            "marketName" to marketName,
            "osName" to osName,
            "osVersionName" to osVersionName,
            "osMajorVersion" to osMajorVersion,
            "androidSdkInt" to androidSdkInt,
        )
    }

    /**
     * Reads the profile through `DeviceCompat`.
     *
     * Each field is read independently and a failing field degrades to absent
     * instead of failing the whole profile, so a partially readable vendor still
     * yields a usable result.
     */
    fun snapshot(
        context: Context,
        diagnosticTag: String = TAG,
        onError: (Throwable, String) -> Unit = NativeErrorLog::record,
    ): Snapshot = Snapshot(
        brandName = safeText(readOrNull(diagnosticTag, onError) { DeviceBrand.getBrandName() }),
        marketName = safeText(readOrNull(diagnosticTag, onError) { DeviceMarketName.getMarketName(context) }),
        osName = safeText(readOrNull(diagnosticTag, onError) { DeviceOs.getOsName() }),
        osVersionName = safeText(readOrNull(diagnosticTag, onError) { DeviceOs.getOsVersionName() }),
        osMajorVersion = safeOsMajorVersion(diagnosticTag, onError),
        androidSdkInt = Build.VERSION.SDK_INT,
    )

    /**
     * Assembles a snapshot from already-read values.
     *
     * Kept separate from [snapshot] so the field/cleansing contract is testable
     * on the JVM without an Android context.
     */
    fun assemble(
        brandName: String?,
        marketName: String?,
        osName: String?,
        osVersionName: String?,
        osMajorVersion: Int?,
        androidSdkInt: Int,
    ): Snapshot = Snapshot(
        brandName = safeText(brandName),
        marketName = safeText(marketName),
        osName = safeText(osName),
        osVersionName = safeText(osVersionName),
        osMajorVersion = osMajorVersion?.takeIf { it >= 0 },
        androidSdkInt = androidSdkInt,
    )

    /** Normalizes one profile field; blank or unreadable input becomes `null`. */
    fun safeText(value: String?): String? = value
        ?.trim()
        ?.replace(Regex("[\\u0000-\\u001F\\u007F]"), " ")
        ?.take(128)
        ?.takeIf { it.isNotBlank() }

    private fun safeOsMajorVersion(
        diagnosticTag: String,
        onError: (Throwable, String) -> Unit,
    ): Int? = readOrNull(diagnosticTag, onError) { DeviceOs.getOsBigVersionCode() }
        ?.takeIf { it >= 0 }

    private fun <T> readOrNull(
        diagnosticTag: String,
        onError: (Throwable, String) -> Unit,
        read: () -> T,
    ): T? = runCatching { read() }
        .onFailure { onError(it, diagnosticTag) }
        .getOrNull()

    private const val TAG = "AndroidDeviceCompatibilityChannel"
}
