package moe.rinn.mychu.typed

import android.content.Context
import android.os.SystemClock
import android.util.Log
import io.flutter.FlutterInjector
import java.io.ByteArrayOutputStream
import java.io.FileNotFoundException
import java.io.IOException
import java.net.HttpURLConnection
import java.net.ProtocolException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.URL
import java.net.UnknownHostException
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import javax.net.ssl.SSLException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import moe.rinn.mychu.shared.core.SharedFailureReason
import moe.rinn.mychu.shared.core.classifyHttpFailure
import moe.rinn.mychu.shared.holidays.HolidayEndpoint
import moe.rinn.mychu.shared.holidays.PublicHolidayIo

/** The only Android I/O used by the Debug public-holiday service. */
class AndroidPublicHolidayIo internal constructor(private val context: Context) : PublicHolidayIo {
    private val preferences = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)

    private val authorization = HolidayNetworkAuthorization()
    private val cacheAccess = Mutex()

    internal fun setNetworkAllowed(allowed: Boolean, bindingIsCurrent: () -> Boolean) =
        authorization.setAllowed(allowed, bindingIsCurrent)

    override fun authorization(): Long? = authorization.current()

    override fun publishIfAuthorized(authorization: Long, publish: () -> Unit): Boolean =
        this.authorization.publishIfCurrent(authorization, publish)

    override suspend fun readAsset(year: Int): String? = withContext(Dispatchers.IO) {
        val asset = FlutterInjector.instance().flutterLoader()
            .getLookupKeyForAsset("assets/data/public_holidays/$year.json")
        try {
            context.assets.open(asset).use { decode(it.readBytes()) }
        } catch (_: FileNotFoundException) {
            null
        }
    }

    override suspend fun readCache(key: String): String? = withContext(Dispatchers.IO) {
        cacheAccess.withLock { preferences.getString("flutter.$key", null) }
    }

    override suspend fun writeCache(key: String, value: String, authorization: Long): Boolean =
        withContext(Dispatchers.IO) {
            cacheAccess.withLock {
                if (authorization() != authorization) return@withLock false
                val name = "flutter.$key"
                val previous = preferences.getString(name, null)
                if (preferences.edit().putString(name, value).commit() &&
                    authorization() == authorization
                ) {
                    return@withLock true
                }
                // SharedPreferences can update its in-memory map even when commit fails.
                // Restore that map before another offline query can read it.
                preferences.edit().putString(name, previous).commit()
                if (authorization() != authorization) return@withLock false
                error("Could not persist holiday cache")
            }
        }

    override suspend fun fetch(endpoint: HolidayEndpoint, year: Int, authorization: Long): String =
        withContext(Dispatchers.IO) {
            try {
                fetchText(endpoint, year, authorization)
            } catch (error: IOException) {
                val reason = when (error) {
                    is HolidayHttpException -> classifyHttpFailure(error.status) ?: SharedFailureReason.UNEXPECTED
                    is SocketTimeoutException -> SharedFailureReason.TIMEOUT
                    is SSLException -> SharedFailureReason.TLS
                    is SocketException, is UnknownHostException -> SharedFailureReason.CONNECTION
                    is CharacterCodingException -> SharedFailureReason.MALFORMED_RESPONSE
                    else -> SharedFailureReason.HTTP_TRANSPORT
                }
                throw HolidayTransportException(reason, error)
            }
        }

    override fun reportFailure(reason: String, cause: Exception?) {
        val classification = (cause as? HolidayTransportException)?.reason
            ?: SharedFailureReason.entries.firstOrNull { it.key == reason }
            ?: SharedFailureReason.UNEXPECTED
        Log.w("MyCHUPublicHoliday", "${classification.key}/${classification.kind}", cause)
    }

    private fun fetchText(endpoint: HolidayEndpoint, year: Int, authorization: Long): String {
        val connection = URL(endpoint.url(year)).openConnection() as HttpURLConnection
        val deadline = SystemClock.elapsedRealtime() + REQUEST_BUDGET_MS
        try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = REQUEST_BUDGET_MS
            connection.readTimeout = REQUEST_BUDGET_MS
            connection.setRequestProperty("Accept", "application/json")
            requireAuthorization(authorization)
            // Connect/headers and a blocking read may outlast the target budget.
            // The worker keeps its slot until I/O returns; over-budget results are discarded.
            val status = connection.responseCode
            remainingBudget(deadline)
            requireAuthorization(authorization)
            if (status !in 200..299) throw HolidayHttpException(status)
            val output = ByteArrayOutputStream()
            connection.inputStream.use { input ->
                val buffer = ByteArray(8192)
                while (true) {
                    requireAuthorization(authorization)
                    connection.readTimeout = remainingBudget(deadline)
                    val count = input.read(buffer)
                    remainingBudget(deadline)
                    requireAuthorization(authorization)
                    if (count == -1) break
                    if (output.size() + count > MAX_RESPONSE_BYTES) throw ProtocolException()
                    output.write(buffer, 0, count)
                }
            }
            val body = decode(output.toByteArray())
            remainingBudget(deadline)
            requireAuthorization(authorization)
            return body
        } finally {
            connection.disconnect()
        }
    }

    private fun remainingBudget(deadline: Long): Int {
        val remaining = deadline - SystemClock.elapsedRealtime()
        if (remaining <= 0) throw SocketTimeoutException()
        return remaining.toInt()
    }

    private fun requireAuthorization(expected: Long) {
        if (authorization() != expected) {
            throw HolidayTransportException(SharedFailureReason.CANCELLED)
        }
    }

    private fun decode(bytes: ByteArray): String =
        Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString()

    private class HolidayHttpException(val status: Int) : IOException()

    private class HolidayTransportException(val reason: SharedFailureReason, cause: Exception? = null) :
        Exception(reason.key, cause)

    private companion object {
        const val REQUEST_BUDGET_MS = 8_000
        const val MAX_RESPONSE_BYTES = 256 * 1024
    }
}

/** Only the current Engine's validated Dart grant can open this process gate. */
internal class HolidayNetworkAuthorization {
    private var generation = 0L
    private var grant: Long? = null

    private var bindingIsCurrent: (() -> Boolean)? = null

    @Synchronized fun current(): Long? = grant?.takeIf { bindingIsCurrent?.invoke() == true }

    @Synchronized fun setAllowed(allowed: Boolean, isCurrent: () -> Boolean) {
        if (!allowed) {
            grant = null
            bindingIsCurrent = null
        } else if (isCurrent()) {
            if (current() == null) grant = ++generation
            bindingIsCurrent = isCurrent
        }
    }

    @Synchronized fun publishIfCurrent(expected: Long, publish: () -> Unit): Boolean {
        if (current() != expected) return false
        publish()
        return true
    }
}
