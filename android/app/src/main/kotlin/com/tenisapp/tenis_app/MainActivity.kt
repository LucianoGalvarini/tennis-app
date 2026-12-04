package com.tenisapp.tenis_app

import android.graphics.Bitmap
import android.graphics.Matrix
import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min

/** Decodes video frames by index for the Dart analysis pipeline (channel "tenis/frames"). */
class MainActivity : FlutterActivity() {
    private var path = ""
    private var retriever: MediaMetadataRetriever? = null
    private var seq: SeqDecoder? = null
    private var rotation = 0
    private var videoW = 0
    private var fps = 30.0
    private var byIndex = true
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "tenis/frames")
            .setMethodCallHandler { call, result ->
                worker.execute {
                    try {
                        val value: Any? = when (call.method) {
                            "open" -> open(call.argument<String>("path")!!)
                            "frames" -> frames(
                                call.argument<Int>("start")!!,
                                call.argument<Int>("count")!!,
                                call.argument<Int>("maxSide")!!,
                            )
                            "close" -> { close(); null }
                            else -> throw IllegalArgumentException("unknown method ${call.method}")
                        }
                        main.post { result.success(value) }
                    } catch (e: Exception) {
                        Log.e("tenis", "frames channel", e)
                        main.post { result.error("frames", e.message, null) }
                    }
                }
            }
    }

    private fun close() {
        retriever?.release()
        retriever = null
        seq?.release()
        seq = null
    }

    private fun open(p: String): Map<String, Any> {
        close()
        path = p
        val r = MediaMetadataRetriever()
        r.setDataSource(p)
        retriever = r
        fun meta(k: Int) = r.extractMetadata(k)?.toDoubleOrNull() ?: 0.0
        var count = meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_FRAME_COUNT).toInt()
        val durMs = meta(MediaMetadataRetriever.METADATA_KEY_DURATION)
        byIndex = count > 0
        if (byIndex) {
            fps = if (durMs > 0) count * 1000.0 / durMs else 30.0
        } else {
            // Fragmented MP4 (typical of downloads) has no frame count or duration
            // in its header: count the samples instead, without decoding.
            val (n, f) = countSamples(p)
            count = n
            fps = f
        }
        rotation = meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION).toInt()
        videoW = meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH).toInt()
        // Square video: can't tell rotated from unrotated by size, so skip the fix.
        if (videoW == meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT).toInt()) rotation = 0
        Log.i("tenis", "open: count=$count fps=$fps byIndex=$byIndex rotation=$rotation")
        return mapOf("count" to count, "fps" to fps)
    }

    private fun frames(start: Int, n: Int, maxSide: Int): List<ByteArray> {
        if (byIndex) {
            try {
                return retriever!!.getFramesAtIndex(start, n).map { jpeg(it, maxSide, false) }
            } catch (e: Exception) {
                Log.w("tenis", "getFramesAtIndex failed, switching to sequential decode", e)
                byIndex = false
            }
        }
        val d = seq ?: SeqDecoder(path).also { seq = it }
        d.skipTo(start)
        return (0 until n).mapNotNull { d.next(maxSide) }.map { jpeg(it, maxSide, true) }
    }

    private fun jpeg(src: Bitmap, maxSide: Int, unrotated: Boolean): ByteArray {
        var b = src
        // Index frames come rotated on most devices but not all; decoder frames never are.
        val needsRotation = (rotation == 90 || rotation == 270) && (unrotated || b.width == videoW)
        if (needsRotation || (unrotated && rotation == 180)) {
            b = Bitmap.createBitmap(b, 0, 0, b.width, b.height, Matrix().apply { postRotate(rotation.toFloat()) }, true)
        }
        val s = maxSide.toFloat() / maxOf(b.width, b.height)
        if (s < 1f) b = Bitmap.createScaledBitmap(b, (b.width * s).toInt(), (b.height * s).toInt(), true)
        val out = ByteArrayOutputStream()
        b.compress(Bitmap.CompressFormat.JPEG, 90, out)
        if (b !== src) b.recycle()
        src.recycle()
        return out.toByteArray()
    }
}

private fun videoTrack(ex: MediaExtractor): Int =
    (0 until ex.trackCount).first {
        ex.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true
    }

/** Number of video samples and frame rate from their timestamps. */
private fun countSamples(path: String): Pair<Int, Double> {
    val ex = MediaExtractor()
    try {
        ex.setDataSource(path)
        ex.selectTrack(videoTrack(ex))
        var n = 0
        var first = -1L
        var last = 0L
        while (ex.sampleTime >= 0) {
            if (first < 0) first = ex.sampleTime
            last = max(last, ex.sampleTime)
            n++
            ex.advance()
        }
        val fps = if (n > 1 && last > first) (n - 1) * 1e6 / (last - first) else 30.0
        return n to fps
    } finally {
        ex.release()
    }
}

/** Decodes frames in order with MediaCodec; works on files without a frame index. */
private class SeqDecoder(private val path: String) {
    private lateinit var ex: MediaExtractor
    private lateinit var codec: MediaCodec
    private val info = MediaCodec.BufferInfo()
    private var inputDone = false
    private var outputDone = false
    private var nextIndex = 0

    init {
        start()
    }

    private fun start() {
        ex = MediaExtractor().apply { setDataSource(path) }
        val track = videoTrack(ex)
        ex.selectTrack(track)
        val format = ex.getTrackFormat(track)
        format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
        codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
        codec.configure(format, null, null, 0)
        codec.start()
        inputDone = false
        outputDone = false
        nextIndex = 0
    }

    fun release() {
        codec.stop()
        codec.release()
        ex.release()
    }

    /** Positions the decoder so the next frame returned is [index]. */
    fun skipTo(index: Int) {
        if (index < nextIndex) {
            release()
            start()
        }
        while (nextIndex < index && decode(null, 0) != null) Unit
    }

    fun next(maxSide: Int): Bitmap? = decode(this, maxSide)

    /** Decodes one frame; converts it to a bitmap only when [convert] is non-null. */
    private fun decode(convert: SeqDecoder?, maxSide: Int): Bitmap? {
        while (!outputDone) {
            if (!inputDone) {
                val i = codec.dequeueInputBuffer(10_000)
                if (i >= 0) {
                    val n = ex.readSampleData(codec.getInputBuffer(i)!!, 0)
                    if (n < 0) {
                        codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        inputDone = true
                    } else {
                        codec.queueInputBuffer(i, 0, n, ex.sampleTime, 0)
                        ex.advance()
                    }
                }
            }
            val o = codec.dequeueOutputBuffer(info, 10_000)
            if (o < 0) continue
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) outputDone = true
            if (info.size <= 0) {
                codec.releaseOutputBuffer(o, false)
                continue
            }
            val bmp = if (convert != null) codec.getOutputImage(o)?.let { img -> toBitmap(img, maxSide).also { img.close() } } else null
            codec.releaseOutputBuffer(o, false)
            nextIndex++
            return bmp ?: if (convert == null) EMPTY else null
        }
        return null
    }

    companion object {
        /** Marker for a skipped (not converted) frame. */
        private val EMPTY: Bitmap = Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888)
    }
}

/** YUV_420_888 to ARGB, downscaled to [maxSide] by nearest neighbour while converting. */
private fun toBitmap(img: Image, maxSide: Int): Bitmap {
    val crop = img.cropRect
    val cw = crop.width()
    val ch = crop.height()
    val s = min(1.0, maxSide.toDouble() / max(cw, ch))
    val ow = max(1, (cw * s).toInt())
    val oh = max(1, (ch * s).toInt())
    val (y, u, v) = img.planes
    val yb = y.buffer
    val ub = u.buffer
    val vb = v.buffer
    val px = IntArray(ow * oh)
    for (oy in 0 until oh) {
        val sy = min(ch - 1, (oy / s).toInt()) + crop.top
        val yRow = sy * y.rowStride
        val uRow = (sy / 2) * u.rowStride
        val vRow = (sy / 2) * v.rowStride
        for (ox in 0 until ow) {
            val sx = min(cw - 1, (ox / s).toInt()) + crop.left
            val yy = yb.get(yRow + sx * y.pixelStride).toInt() and 0xff
            val uu = (ub.get(uRow + (sx / 2) * u.pixelStride).toInt() and 0xff) - 128
            val vv = (vb.get(vRow + (sx / 2) * v.pixelStride).toInt() and 0xff) - 128
            val r = (yy + 1.402f * vv).toInt().coerceIn(0, 255)
            val g = (yy - 0.344f * uu - 0.714f * vv).toInt().coerceIn(0, 255)
            val b = (yy + 1.772f * uu).toInt().coerceIn(0, 255)
            px[oy * ow + ox] = (0xff shl 24) or (r shl 16) or (g shl 8) or b
        }
    }
    return Bitmap.createBitmap(px, ow, oh, Bitmap.Config.ARGB_8888)
}
