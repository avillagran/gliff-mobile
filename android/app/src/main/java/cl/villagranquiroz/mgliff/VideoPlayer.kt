package cl.villagranquiroz.mgliff

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.view.Surface
import uniffi.mgliff_core.StreamInfo
import uniffi.mgliff_core.VideoPacket

/**
 * Decodes a session's video straight onto a surface. The session's thread
 * feeds it; the codec answers on a thread of its own, where everything runs.
 */
class VideoPlayer(
    private val surface: Surface,
    /** A frame is done with, shown or not. */
    private val onDone: (ULong) -> Unit,
    /** The stream cannot go on without a keyframe. */
    private val onLost: () -> Unit,
) {
    private val thread = HandlerThread("video", android.os.Process.THREAD_PRIORITY_DISPLAY).apply { start() }
    private val handler = Handler(thread.looper)
    private var codec: MediaCodec? = null
    private var info: StreamInfo? = null
    private var waitingForKeyframe = true
    private val inputs = ArrayDeque<Int>()
    private val packets = ArrayDeque<VideoPacket>()

    /** Frames inside the codec: the frame, and when it went in. */
    private val inside = LinkedHashMap<Long, Pair<ULong, Long>>()

    @Volatile var decodeMs = 0.0
        private set

    fun configure(info: StreamInfo) = post {
        if (this.info?.let { it.width == info.width && it.height == info.height } != true) stop()
        this.info = info
    }

    fun decode(packet: VideoPacket) = post {
        if (waitingForKeyframe && !packet.keyframe) {
            // The server paces itself by the frames it hears back about.
            onDone(packet.frameId)
            return@post
        }
        waitingForKeyframe = false
        try {
            if (codec == null) start()
            packets += packet
            feed()
        } catch (e: IllegalStateException) {
            lost(e)
        }
    }

    fun release() {
        post { stop() }
        thread.quitSafely()
    }

    private fun post(work: () -> Unit) {
        handler.post(work)
    }

    private fun start() {
        val info = info ?: return
        val format = MediaFormat.createVideoFormat(TYPE, info.width.toInt(), info.height.toInt()).apply {
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, (info.width * info.height).toInt())
        }
        val codec = MediaCodec.createDecoderByType(TYPE)
        if (Build.VERSION.SDK_INT >= 30) {
            val capabilities = codec.codecInfo.getCapabilitiesForType(TYPE)
            if (capabilities.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
        }
        codec.setCallback(callback, handler)
        codec.configure(format, surface, null, 0)
        codec.start()
        this.codec = codec
    }

    private fun stop() {
        codec?.release()
        codec = null
        inputs.clear()
        // Every frame has to be answered for.
        (inside.values.map { it.first } + packets.map { it.frameId }).forEach(onDone)
        inside.clear()
        packets.clear()
        waitingForKeyframe = true
    }

    private fun lost(e: Exception) {
        android.util.Log.w("mGliff", "the decoder failed", e)
        stop()
        onLost()
    }

    private fun feed() {
        val codec = codec ?: return
        while (inputs.isNotEmpty() && packets.isNotEmpty()) {
            val packet = packets.removeFirst()
            val index = inputs.removeFirst()
            val buffer = codec.getInputBuffer(index) ?: continue
            if (packet.main.size > buffer.capacity()) {
                onDone(packet.frameId)
                lost(IllegalStateException("a frame of ${packet.main.size} bytes"))
                return
            }
            buffer.clear()
            buffer.put(packet.main)
            val time = packet.ptsUs.toLong()
            inside[time] = packet.frameId to SystemClock.elapsedRealtimeNanos()
            codec.queueInputBuffer(index, 0, packet.main.size, time, 0)
        }
    }

    private val callback = object : MediaCodec.Callback() {
        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {
            if (codec !== this@VideoPlayer.codec) return
            inputs += index
            feed()
        }

        override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            if (codec !== this@VideoPlayer.codec) return
            codec.releaseOutputBuffer(index, true)
            val (frame, started) = inside.remove(info.presentationTimeUs) ?: return
            val ms = (SystemClock.elapsedRealtimeNanos() - started) / 1e6
            decodeMs = if (decodeMs == 0.0) ms else decodeMs * 0.9 + ms * 0.1
            onDone(frame)
        }

        override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
            if (codec === this@VideoPlayer.codec) lost(e)
        }

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {}
    }

    private companion object {
        const val TYPE = MediaFormat.MIMETYPE_VIDEO_AVC
    }
}
