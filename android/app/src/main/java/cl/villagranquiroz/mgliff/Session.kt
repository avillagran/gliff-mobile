package cl.villagranquiroz.mgliff

import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Surface
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlin.math.min
import uniffi.mgliff_core.ConnectOptions
import uniffi.mgliff_core.CursorImage
import uniffi.mgliff_core.EndReason
import uniffi.mgliff_core.GliffSession
import uniffi.mgliff_core.SessionListener
import uniffi.mgliff_core.SessionMode
import uniffi.mgliff_core.StreamInfo
import uniffi.mgliff_core.StreamStats
import uniffi.mgliff_core.VideoPacket

/** What the screen has to follow. Called on the main thread. */
interface ScreenListener {
    fun onStream(info: StreamInfo)
    fun onCursor(image: CursorImage?)
    fun onCursorMoved(position: Point, visible: Boolean)
}

/**
 * One connection to a computer. Lives on the main thread, and connects while
 * there is a surface to draw on: Android takes that away in the background.
 */
class Session(
    machine: Machine,
    val use: Use,
    private val store: MachineStore,
    private val key: DeviceKey,
    private val onClipboard: (String) -> Unit,
) {
    sealed interface State {
        data object Connecting : State
        data object Live : State

        /** The link broke; trying again by itself. */
        data object Reconnecting : State
        data class Ended(val reason: EndReason) : State
    }

    var machine by mutableStateOf(machine)
        private set
    var state by mutableStateOf<State>(State.Connecting)
        private set
    var stats by mutableStateOf(StreamStats(0.0, 0.0))
        private set
    var decodeMs by mutableDoubleStateOf(0.0)
        private set
    var info by mutableStateOf<StreamInfo?>(null)
        private set
    var screen: ScreenListener? = null

    val gliff: GliffSession? get() = connection?.takeIf { state == State.Live }?.gliff

    private val main = Handler(Looper.getMainLooper())
    private var connection: Connection? = null
    private var surface: Surface? = null
    private var password: String? = null
    private var retries = 0
    private var size: Triple<UInt, UInt, Float>? = null

    fun attach(surface: Surface?) {
        this.surface = surface
        if (surface == null) {
            disconnect()
            if (state == State.Live) state = State.Reconnecting
        } else if (state !is State.Ended) {
            retries = 0
            connect()
        }
    }

    fun connect(password: String? = null) {
        if (password != null) this.password = password
        disconnect()
        if (state is State.Ended) state = State.Connecting
        // It goes on once there is something to draw on.
        val surface = surface ?: return
        val address = Address.parse(machine.address)
        val key = try {
            checkNotNull(address) { "the address is not valid" }
            key.load()
        } catch (e: Exception) {
            state = State.Ended(EndReason.Failed(e.message ?: e.toString()))
            return
        }
        val options = ConnectOptions(
            host = address.host,
            port = address.port?.toUShort(),
            user = address.user,
            privateKey = key.privateKey,
            password = this.password,
            installPublicKey = key.publicKey.takeIf { this.password != null },
            knownHostKeys = machine.trustedKeys.map { it.core() },
            mode = when (use) {
                Use.CONTROL -> SessionMode.Control(null)
                Use.EXTRA_SCREEN -> SessionMode.ExtraScreen(machine.side)
            },
            // One stream goes from the decoder to the screen with no copy.
            fullColor = false,
            lengthPrefixed = false,
            serverCommand = null,
        )
        connection = Connection(surface).also { it.start(options) }
    }

    /** Accept the key the last attempt was shown, and go on. */
    fun trustHostKey() {
        val key = when (val reason = (state as? State.Ended)?.reason) {
            is EndReason.HostKeyUnknown -> TrustedKey(reason.port.toInt(), reason.key)
            is EndReason.HostKeyChanged -> TrustedKey(reason.port.toInt(), reason.key)
            else -> return
        }
        machine = machine.trusting(key)
        store.put(machine)
        connect()
    }

    fun disconnect() {
        main.removeCallbacksAndMessages(RETRY)
        connection?.close()
        connection = null
    }

    /** The size to draw at, in pixels. */
    fun resize(width: Int, height: Int, scale: Float) {
        if (width < 2 || height < 2) return
        val new = Triple(width.toUInt(), height.toUInt(), scale)
        if (new == size) return
        size = new
        sendSize()
    }

    private fun sendSize() {
        size?.let { (width, height, scale) -> gliff?.resize(width, height, scale) }
    }

    private fun ended(reason: EndReason) {
        connection = null
        // Only a link that worked is worth trying again on its own.
        val dropped = state == State.Live || state == State.Reconnecting
        val broken = reason is EndReason.Failed || reason is EndReason.Unreachable
        if (dropped && broken && retries < MAX_RETRIES) {
            state = State.Reconnecting
            val wait = min(8000L, 500L shl retries++)
            main.postAtTime({ connect() }, RETRY, SystemClock.uptimeMillis() + wait)
            return
        }
        password = null
        state = State.Ended(reason)
    }

    /** Carries a connection's calls, which come on its own thread. */
    private inner class Connection(surface: Surface) : SessionListener {
        @Volatile var gliff: GliffSession? = null
            private set
        private val player = VideoPlayer(
            surface,
            onDone = { gliff?.frameDecoded(it) },
            onLost = { gliff?.requestKeyframe() },
        )

        fun start(options: ConnectOptions) {
            gliff = GliffSession.connect(options, this)
        }

        fun close() {
            gliff?.disconnect()
            player.release()
        }

        private fun tell(what: () -> Unit) {
            main.post { if (connection === this) what() }
        }

        override fun onLoggedIn(port: UShort) {}

        override fun onStream(info: StreamInfo) {
            player.configure(info)
            tell {
                this@Session.info = info
                screen?.onStream(info)
                if (state != State.Live) {
                    state = State.Live
                    retries = 0
                    // It has done its work: from here on the key opens.
                    password = null
                    sendSize()
                }
            }
        }

        override fun onVideo(packet: VideoPacket) = player.decode(packet)

        override fun onCursor(image: CursorImage?) = tell { screen?.onCursor(image) }

        override fun onCursorMoved(x: Double, y: Double, visible: Boolean) =
            tell { screen?.onCursorMoved(Point(x, y), visible) }

        override fun onClipboardText(text: String) = tell { onClipboard(text) }

        override fun onStats(stats: StreamStats) = tell {
            this@Session.stats = stats
            this@Session.decodeMs = player.decodeMs
        }

        override fun onEnded(reason: EndReason) {
            player.release()
            tell { ended(reason) }
        }
    }

    private companion object {
        const val MAX_RETRIES = 6
        val RETRY = Any()
    }
}
