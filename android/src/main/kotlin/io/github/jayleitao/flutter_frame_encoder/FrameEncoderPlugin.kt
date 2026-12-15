package io.github.jayleitao.flutter_frame_encoder

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Matrix
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

class FrameEncoderPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
  private lateinit var channel: MethodChannel
  private val sessions = ConcurrentHashMap<Int, Session>()
  private val readers = ConcurrentHashMap<Int, ReaderSession>()
  private val nextId = AtomicInteger(1)
  private val main = Handler(Looper.getMainLooper())

  /** Each session has its own thread, so frames stay in order. */
  private class Session(val encoder: SurfaceEncoder, val executor: ExecutorService)

  /**
   * Each reader has its own thread: [MediaMetadataRetriever] is not thread-safe for
   * concurrent calls on one instance. [boxWidth]/[boxHeight] are the caller-requested
   * output size; [rotationDegrees] is the clip's rotation, applied to every frame.
   */
  private class ReaderSession(
    val retriever: MediaMetadataRetriever,
    val executor: ExecutorService,
    val boxWidth: Int,
    val boxHeight: Int,
    val rotationDegrees: Int,
  )

  override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    channel = MethodChannel(binding.binaryMessenger, "io.github.jayleitao/flutter_frame_encoder")
    channel.setMethodCallHandler(this)
  }

  override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    channel.setMethodCallHandler(null)
    for ((_, s) in sessions) {
      s.executor.execute { s.encoder.cancel() }
      s.executor.shutdown()
    }
    sessions.clear()
    for ((_, r) in readers) {
      r.executor.execute { r.retriever.release() }
      r.executor.shutdown()
    }
    readers.clear()
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "start" -> {
        val width = call.argument<Int>("width")
        val height = call.argument<Int>("height")
        val fps = call.argument<Int>("fps")
        val bitrate = call.argument<Int>("bitrate")
        val path = call.argument<String>("outputPath")
        if (width == null || height == null || fps == null || bitrate == null || path == null) {
          return result.error("args", "missing or invalid arguments", null)
        }
        val executor = Executors.newSingleThreadExecutor()
        executor.execute {
          try {
            val encoder = SurfaceEncoder(width, height, fps, bitrate, path)
            val id = nextId.getAndIncrement()
            sessions[id] = Session(encoder, executor)
            main.post { result.success(id) }
          } catch (e: Exception) {
            executor.shutdown()
            main.post { result.error("start", e.toString(), null) }
          }
        }
      }
      "addFrame" -> {
        val session = session(call) ?: return result.error("args", "unknown session", null)
        val rgba = call.argument<ByteArray>("rgba")
          ?: return result.error("args", "missing rgba", null)
        val repeat = call.argument<Int>("repeat") ?: 1
        run(session, result, "frame") { session.encoder.addFrame(rgba, repeat); null }
      }
      "finish" -> {
        val id = call.argument<Int>("id")
        val session = id?.let { sessions.remove(it) }
          ?: return result.error("args", "unknown session", null)
        val audio = call.argument<String>("audioPath")
        val fadeMs = call.argument<Int>("audioFadeOutMs") ?: 0
        val loop = call.argument<Boolean>("loopAudio") ?: false
        run(session, result, "finish") { session.encoder.finish(audio, fadeMs * 1000L, loop) }
        session.executor.shutdown()
      }
      "cancel" -> {
        val id = call.argument<Int>("id")
        val session = id?.let { sessions.remove(it) } ?: return result.success(null)
        session.executor.execute { session.encoder.cancel() }
        session.executor.shutdown()
        result.success(null)
      }
      "open" -> {
        val path = call.argument<String>("path")
        val width = call.argument<Int>("width")
        val height = call.argument<Int>("height")
        if (path == null || width == null || height == null || width <= 0 || height <= 0) {
          return result.error("args", "missing or invalid arguments", null)
        }
        val executor = Executors.newSingleThreadExecutor()
        executor.execute {
          val retriever = MediaMetadataRetriever()
          try {
            retriever.setDataSource(path)
          } catch (e: IOException) {
            retriever.release()
            executor.shutdown()
            return@execute main.post { result.error("file_missing", e.toString(), null) }
          } catch (e: Exception) {
            retriever.release()
            executor.shutdown()
            return@execute main.post { result.error("unsupported_codec", e.toString(), null) }
          }
          try {
            val durationMs = retriever
              .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
            val rawWidth = retriever
              .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull()
            val rawHeight = retriever
              .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull()
            val rotation = retriever
              .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
              ?.toIntOrNull() ?: 0
            if (durationMs == null || rawWidth == null || rawHeight == null) {
              retriever.release()
              executor.shutdown()
              return@execute main.post {
                result.error("unsupported_codec", "no video track", null)
              }
            }
            // Rotation 90/270 swaps what a viewer sees vs. the stored frame.
            val swapped = rotation == 90 || rotation == 270
            val id = nextId.getAndIncrement()
            readers[id] = ReaderSession(retriever, executor, width, height, rotation)
            val metadata = mapOf(
              "id" to id,
              "durationSeconds" to durationMs / 1000.0,
              "width" to if (swapped) rawHeight else rawWidth,
              "height" to if (swapped) rawWidth else rawHeight,
              "rotationDegrees" to rotation,
            )
            main.post { result.success(metadata) }
          } catch (e: Exception) {
            retriever.release()
            executor.shutdown()
            main.post { result.error("unsupported_codec", e.toString(), null) }
          }
        }
      }
      "frameAt" -> {
        val reader = readerSession(call) ?: return result.error("args", "unknown reader", null)
        val seconds = call.argument<Double>("seconds")
          ?: return result.error("args", "missing seconds", null)
        runReader(reader, result, "unsupported_codec") { readFrame(reader, seconds) }
      }
      "framesBetween" -> {
        val reader = readerSession(call) ?: return result.error("args", "unknown reader", null)
        val start = call.argument<Double>("start")
        val end = call.argument<Double>("end")
        val fps = call.argument<Int>("fps")
        if (start == null || end == null || fps == null || fps <= 0) {
          return result.error("args", "missing or invalid arguments", null)
        }
        runReader(reader, result, "unsupported_codec") {
          val frames = mutableListOf<ByteArray>()
          var t = start
          while (t < end) {
            frames.add(readFrame(reader, t))
            t += 1.0 / fps
          }
          frames
        }
      }
      "closeReader" -> {
        val id = call.argument<Int>("id")
        val reader = id?.let { readers.remove(it) } ?: return result.success(null)
        reader.executor.execute { reader.retriever.release() }
        reader.executor.shutdown()
        result.success(null)
      }
      else -> result.notImplemented()
    }
  }

  private fun session(call: MethodCall): Session? =
    call.argument<Int>("id")?.let { sessions[it] }

  private fun readerSession(call: MethodCall): ReaderSession? =
    call.argument<Int>("id")?.let { readers[it] }

  private fun run(
    session: Session,
    result: MethodChannel.Result,
    code: String,
    work: () -> Any?,
  ) {
    session.executor.execute {
      try {
        val value = work()
        main.post { result.success(value) }
      } catch (e: Exception) {
        main.post { result.error(code, e.toString(), null) }
      }
    }
  }

  private fun runReader(
    reader: ReaderSession,
    result: MethodChannel.Result,
    code: String,
    work: () -> Any?,
  ) {
    reader.executor.execute {
      try {
        val value = work()
        main.post { result.success(value) }
      } catch (e: Exception) {
        main.post { result.error(code, e.toString(), null) }
      }
    }
  }

  /**
   * Runs on [ReaderSession.executor]. Returns a frame scaled to fit within the
   * caller-requested box, rotated upright, then letterboxed to exactly that box, as
   * tightly-packed RGBA (`boxWidth * boxHeight * 4` bytes).
   */
  private fun readFrame(reader: ReaderSession, seconds: Double): ByteArray {
    val timeUs = (seconds * 1_000_000).toLong()
    // The retriever scales against the clip's stored (pre-rotation) frame, so the fit-within
    // box passed to it must be rotation-swapped to match; the later Matrix rotation swaps the
    // frame's axes back to the caller's box orientation.
    val swapped = reader.rotationDegrees == 90 || reader.rotationDegrees == 270
    val dstWidth = if (swapped) reader.boxHeight else reader.boxWidth
    val dstHeight = if (swapped) reader.boxWidth else reader.boxHeight

    var frame: Bitmap = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
      reader.retriever.getScaledFrameAtTime(
        timeUs, MediaMetadataRetriever.OPTION_CLOSEST, dstWidth, dstHeight)
        ?: throw IllegalStateException("no frame at $seconds seconds")
    } else {
      val raw = reader.retriever.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST)
        ?: throw IllegalStateException("no frame at $seconds seconds")
      val scale = minOf(dstWidth.toFloat() / raw.width, dstHeight.toFloat() / raw.height)
      val scaled = Bitmap.createScaledBitmap(
        raw, maxOf(1, (raw.width * scale).toInt()), maxOf(1, (raw.height * scale).toInt()), true)
      if (scaled !== raw) raw.recycle()
      scaled
    }

    if (reader.rotationDegrees != 0) {
      val matrix = Matrix().apply { postRotate(reader.rotationDegrees.toFloat()) }
      val rotated = Bitmap.createBitmap(frame, 0, 0, frame.width, frame.height, matrix, true)
      if (rotated !== frame) frame.recycle()
      frame = rotated
    }

    val output = Bitmap.createBitmap(reader.boxWidth, reader.boxHeight, Bitmap.Config.ARGB_8888)
    Canvas(output).drawBitmap(
      frame, (reader.boxWidth - frame.width) / 2f, (reader.boxHeight - frame.height) / 2f, null)
    frame.recycle()

    val buffer = ByteBuffer.allocate(reader.boxWidth * reader.boxHeight * 4)
    output.copyPixelsToBuffer(buffer)
    output.recycle()
    return buffer.array()
  }
}
