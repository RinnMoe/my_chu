package moe.rinn.mychu

import io.flutter.plugin.common.BinaryMessenger
import java.nio.ByteBuffer

/**
 * Records channel traffic so Pigeon transport routing can be asserted on the JVM.
 *
 * [registrations] captures every handler install and de-install, which is what
 * proves the **real generated** `TemporalBridgeHostApi.setUp` registered and later
 * cleared its handler. [handler] returns the installed handler so a test can drive
 * a genuine Pigeon-encoded request through it instead of calling the adapter
 * directly.
 */
class FakeBinaryMessenger : BinaryMessenger {
    private val handlers = LinkedHashMap<String, BinaryMessenger.BinaryMessageHandler?>()

    /** Ordered registration log: channel name to installed (`true`) or cleared. */
    val registrations = mutableListOf<Pair<String, Boolean>>()

    /** Outbound sends in order: channel name, and the encoded payload. */
    val sentChannels = mutableListOf<String>()
    val sentPayloads = mutableListOf<ByteBuffer?>()

    /**
     * Reply for every outbound send.
     *
     * `null` decodes to `null`, which Pigeon turns into a connection error, so a
     * test can make a typed send fail through the real generated code path.
     */
    var sendReply: ByteBuffer? = null

    override fun send(channel: String, message: ByteBuffer?) {
        send(channel, message, null)
    }

    override fun send(
        channel: String,
        message: ByteBuffer?,
        callback: BinaryMessenger.BinaryReply?,
    ) {
        sentChannels.add(channel)
        sentPayloads.add(asWire(message))
        // The receive side of a real channel decodes from position 0.
        callback?.reply(asWire(sendReply))
    }

    override fun setMessageHandler(
        channel: String,
        handler: BinaryMessenger.BinaryMessageHandler?,
    ) {
        handlers[channel] = handler
        registrations.add(channel to (handler != null))
    }

    /** The handler currently installed on [channel], if any. */
    fun handler(channel: String): BinaryMessenger.BinaryMessageHandler? = handlers[channel]

    fun isRegistered(channel: String): Boolean = handlers[channel] != null

    fun sendCount(channel: String): Int = sentChannels.count { it == channel }

    fun clearTraffic() {
        sentChannels.clear()
        sentPayloads.clear()
    }

    companion object {
        /**
         * A wire copy that a decoder can read from position 0.
         *
         * Pigeon's codec hands an outbound buffer whose position sits at the end,
         * so a fake channel must re-expose the same bytes from the start before the
         * real generated handler or the codec reads them.
         */
        fun asWire(buffer: ByteBuffer?): ByteBuffer? {
            if (buffer == null) return null
            val copy = buffer.duplicate()
            if (copy.remaining() == 0) copy.rewind()
            val bytes = ByteArray(copy.remaining())
            copy.get(bytes)
            return ByteBuffer.wrap(bytes)
        }
    }
}
