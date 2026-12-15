package io.github.jayleitao.flutter_frame_encoder

import android.graphics.Bitmap
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.view.Surface
import java.io.File
import java.nio.ByteBuffer

/**
 * Writes H.264 MP4 from RGBA frames with MediaCodec. Each frame is drawn on
 * the encoder's input Surface with a hardware Canvas. Surface timestamps
 * follow the wall clock, so the muxer is given exact presentation times
 * (frame index / fps) instead; MediaCodec's AVC encoders emit frames in
 * input order (no B-frames by default), which keeps that mapping correct.
 *
 * Not thread safe: use one thread per encoder.
 */
class SurfaceEncoder(
  private val width: Int,
  private val height: Int,
  private val fps: Int,
  bitrate: Int,
  private val outputPath: String,
) {
  private val codec: MediaCodec
  private val surface: Surface
  private val muxer: MediaMuxer
  private val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
  private val info = MediaCodec.BufferInfo()
  private var track = -1
  private var muxerStarted = false
  private var framesIn = 0L
  private var framesOut = 0L

  init {
    File(outputPath).delete()
    val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
      setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
      setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
      setInteger(MediaFormat.KEY_FRAME_RATE, fps)
      setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
    }
    codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
    codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
    surface = codec.createInputSurface()
    codec.start()
    muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
  }

  /** [rgba] is width * height * 4 bytes; Android's ARGB_8888 is RGBA in memory. */
  fun addFrame(rgba: ByteArray, repeat: Int) {
    require(rgba.size == width * height * 4) { "wrong frame size" }
    bitmap.copyPixelsFromBuffer(ByteBuffer.wrap(rgba))
    repeat(repeat) {
      val canvas = surface.lockHardwareCanvas()
      try {
        canvas.drawBitmap(bitmap, 0f, 0f, null)
      } finally {
        surface.unlockCanvasAndPost(canvas)
      }
      framesIn++
      drain(endOfStream = false)
    }
  }

  /** Returns the output path. */
  fun finish(audioPath: String?, audioFadeOutUs: Long = 0, loopAudio: Boolean = false): String {
    codec.signalEndOfInputStream()
    drain(endOfStream = true)
    release()
    if (audioPath == null) return outputPath
    val durationUs = framesIn * 1_000_000L / fps
    if (audioFadeOutUs <= 0) {
      AudioMuxer.mux(outputPath, audioPath, durationUs, loopAudio)
      return outputPath
    }
    val faded = File("$outputPath.fade.m4a")
    try {
      AudioFader.fade(audioPath, faded.path, durationUs, audioFadeOutUs, loopAudio)
      AudioMuxer.mux(outputPath, faded.path, durationUs)
    } finally {
      faded.delete()
    }
    return outputPath
  }

  fun cancel() {
    try {
      release()
    } catch (_: Exception) {
    }
    File(outputPath).delete()
  }

  private fun release() {
    try { codec.stop() } catch (_: Exception) {}
    codec.release()
    surface.release()
    if (muxerStarted) muxer.stop()
    muxer.release()
    bitmap.recycle()
  }

  private fun drain(endOfStream: Boolean) {
    var waits = 0
    while (true) {
      val index = codec.dequeueOutputBuffer(info, if (endOfStream) 10_000 else 0)
      when {
        index == MediaCodec.INFO_TRY_AGAIN_LATER -> {
          // Mid-stream, wait briefly for the encoder to catch up (so input
          // buffers do not run out), but never block: some encoders hold a
          // few frames of lookahead until more input arrives.
          if (!endOfStream) {
            if (framesOut >= framesIn - MAX_IN_FLIGHT || ++waits > 50) return
            Thread.sleep(2)
          }
        }
        index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
          check(!muxerStarted) { "format changed twice" }
          track = muxer.addTrack(codec.outputFormat)
          muxer.start()
          muxerStarted = true
        }
        index >= 0 -> {
          val buffer = codec.getOutputBuffer(index)!!
          if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) info.size = 0
          if (info.size > 0 && muxerStarted) {
            buffer.position(info.offset)
            buffer.limit(info.offset + info.size)
            info.presentationTimeUs = framesOut * 1_000_000L / fps
            muxer.writeSampleData(track, buffer, info)
            framesOut++
          }
          codec.releaseOutputBuffer(index, false)
          if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
        }
      }
    }
  }

  private companion object {
    const val MAX_IN_FLIGHT = 4
  }
}

/** Adds an audio track to a finished MP4, trimmed to the video length, without re-encoding. */
internal object AudioMuxer {
  fun mux(videoPath: String, audioPath: String, durationUs: Long, loop: Boolean = false) {
    val temp = File("$videoPath.tmp.mp4")
    val muxer = MediaMuxer(temp.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
    val video = MediaExtractor().apply { setDataSource(videoPath) }
    val audio = MediaExtractor().apply { setDataSource(audioPath) }
    try {
      val vIndex = firstTrack(video, "video/") ?: error("no video track")
      val aIndex = firstTrack(audio, "audio/") ?: error("no audio track in $audioPath")
      video.selectTrack(vIndex)
      audio.selectTrack(aIndex)
      val vTrack = muxer.addTrack(video.getTrackFormat(vIndex))
      val aTrack = muxer.addTrack(audio.getTrackFormat(aIndex))
      muxer.start()
      val buffer = ByteBuffer.allocate(4 * 1024 * 1024)
      copy(video, muxer, vTrack, buffer, Long.MAX_VALUE)
      copy(audio, muxer, aTrack, buffer, durationUs, loop)
      muxer.stop()
    } finally {
      muxer.release()
      video.release()
      audio.release()
    }
    check(temp.renameTo(File(videoPath))) { "could not replace $videoPath" }
  }

  private fun firstTrack(extractor: MediaExtractor, prefix: String): Int? =
    (0 until extractor.trackCount).firstOrNull {
      extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith(prefix) == true
    }

  private fun copy(
    extractor: MediaExtractor,
    muxer: MediaMuxer,
    track: Int,
    buffer: ByteBuffer,
    untilUs: Long,
    loop: Boolean = false,
  ) {
    val info = MediaCodec.BufferInfo()
    // With [loop], the samples start again from the top (shifted by how far
    // the last pass reached) until [untilUs].
    var offsetUs = 0L
    var endUs = 0L
    while (true) {
      buffer.clear()
      val size = extractor.readSampleData(buffer, 0)
      if (size < 0) {
        if (!loop || endUs <= offsetUs || endUs >= untilUs) return
        offsetUs = endUs
        extractor.seekTo(0, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
        continue
      }
      val time = extractor.sampleTime + offsetUs
      if (time >= untilUs) return
      info.set(0, size, time, extractor.sampleFlags)
      muxer.writeSampleData(track, buffer, info)
      endUs = maxOf(endUs, time + FRAME_US)
      extractor.advance()
    }
  }

  /** About one AAC frame (1024 samples at 44.1 kHz): the gap between passes. */
  private const val FRAME_US = 23_220L
}

/**
 * Writes the first [durationUs] of an audio file to a new AAC .m4a whose
 * volume falls linearly to silence over its last [fadeUs]: decoded to 16-bit
 * PCM with MediaCodec, scaled, and encoded again.
 */
internal object AudioFader {
  private const val TIMEOUT_US = 10_000L

  fun fade(
    inputPath: String,
    outputPath: String,
    durationUs: Long,
    fadeUs: Long,
    loop: Boolean = false,
  ) {
    val extractor = MediaExtractor().apply { setDataSource(inputPath) }
    var decoder: MediaCodec? = null
    var encoder: MediaCodec? = null
    var muxer: MediaMuxer? = null
    var muxerStarted = false
    try {
      val index = (0 until extractor.trackCount).firstOrNull {
        extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
      } ?: error("no audio track in $inputPath")
      extractor.selectTrack(index)
      val inFormat = extractor.getTrackFormat(index)
      var sampleRate = inFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
      var channels = inFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)

      decoder = MediaCodec.createDecoderByType(inFormat.getString(MediaFormat.KEY_MIME)!!)
      decoder.configure(inFormat, null, null, 0)
      decoder.start()

      val outFormat = MediaFormat.createAudioFormat(
        MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, channels,
      ).apply {
        setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
        setInteger(MediaFormat.KEY_BIT_RATE, 192_000)
        setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 64 * 1024)
      }
      encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
      encoder.configure(outFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
      encoder.start()
      muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
      var muxTrack = -1

      // Faded PCM waiting for the encoder: bytes and the time of their first sample.
      val pending = ArrayDeque<Pair<ByteArray, Long>>()
      val fadeStartUs = durationUs - fadeUs
      val info = MediaCodec.BufferInfo()
      var inputDone = false
      var decoderDone = false
      var encoderEosSent = false
      var encoderDone = false
      // With [loop], the input starts again from the top, shifted by how far
      // the last pass reached, until [durationUs].
      var offsetUs = 0L
      var endUs = 0L

      while (!encoderDone) {
        if (!inputDone) {
          val i = decoder.dequeueInputBuffer(TIMEOUT_US)
          if (i >= 0) {
            val buffer = decoder.getInputBuffer(i)!!
            var size = extractor.readSampleData(buffer, 0)
            if (size < 0 && loop && endUs > offsetUs && endUs < durationUs) {
              offsetUs = endUs
              extractor.seekTo(0, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
              size = extractor.readSampleData(buffer, 0)
            }
            val time = extractor.sampleTime + offsetUs
            if (size < 0 || time >= durationUs) {
              decoder.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
              inputDone = true
            } else {
              decoder.queueInputBuffer(i, 0, size, time, 0)
              endUs = maxOf(endUs, time + 23_220L)
              extractor.advance()
            }
          }
        }

        if (!decoderDone) {
          val o = decoder.dequeueOutputBuffer(info, TIMEOUT_US)
          if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
            sampleRate = decoder.outputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            channels = decoder.outputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
          } else if (o >= 0) {
            if (info.size > 0 && info.presentationTimeUs < durationUs) {
              val out = decoder.getOutputBuffer(o)!!
              out.position(info.offset)
              out.limit(info.offset + info.size)
              val bytes = ByteArray(info.size)
              out.get(bytes)
              applyFade(bytes, info.presentationTimeUs, sampleRate, channels, fadeStartUs, durationUs)
              pending.addLast(bytes to info.presentationTimeUs)
            }
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) decoderDone = true
            decoder.releaseOutputBuffer(o, false)
          }
        }

        while (pending.isNotEmpty()) {
          val i = encoder.dequeueInputBuffer(0)
          if (i < 0) break
          val buffer = encoder.getInputBuffer(i)!!
          val (bytes, time) = pending.removeFirst()
          val n = minOf(bytes.size, buffer.capacity())
          buffer.clear()
          buffer.put(bytes, 0, n)
          encoder.queueInputBuffer(i, 0, n, time, 0)
          if (n < bytes.size) {
            val frameBytes = 2 * channels
            val rest = bytes.copyOfRange(n, bytes.size)
            pending.addFirst(rest to time + (n / frameBytes) * 1_000_000L / sampleRate)
          }
        }
        if (decoderDone && pending.isEmpty() && !encoderEosSent) {
          val i = encoder.dequeueInputBuffer(TIMEOUT_US)
          if (i >= 0) {
            encoder.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            encoderEosSent = true
          }
        }

        while (true) {
          val o = encoder.dequeueOutputBuffer(info, if (encoderEosSent) TIMEOUT_US else 0)
          if (o == MediaCodec.INFO_TRY_AGAIN_LATER) break
          if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
            muxTrack = muxer.addTrack(encoder.outputFormat)
            muxer.start()
            muxerStarted = true
            continue
          }
          if (o < 0) continue
          val isConfig = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
          if (info.size > 0 && !isConfig && muxerStarted) {
            muxer.writeSampleData(muxTrack, encoder.getOutputBuffer(o)!!, info)
          }
          encoder.releaseOutputBuffer(o, false)
          if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
            encoderDone = true
            break
          }
        }
      }
    } finally {
      try { decoder?.stop() } catch (_: Exception) {}
      decoder?.release()
      try { encoder?.stop() } catch (_: Exception) {}
      encoder?.release()
      try { if (muxerStarted) muxer?.stop() } catch (_: Exception) {}
      muxer?.release()
      extractor.release()
    }
  }

  /** Scales 16-bit little-endian PCM samples that fall inside the fade. */
  internal fun applyFade(
    pcm: ByteArray,
    startUs: Long,
    sampleRate: Int,
    channels: Int,
    fadeStartUs: Long,
    endUs: Long,
  ) {
    val frameBytes = 2 * channels
    val frames = pcm.size / frameBytes
    val lastUs = startUs + frames * 1_000_000L / sampleRate
    if (lastUs < fadeStartUs) return
    val fadeUs = (endUs - fadeStartUs).coerceAtLeast(1)
    for (f in 0 until frames) {
      val t = startUs + f * 1_000_000L / sampleRate
      if (t < fadeStartUs) continue
      val gain = ((endUs - t).toDouble() / fadeUs).coerceIn(0.0, 1.0)
      for (c in 0 until channels) {
        val at = f * frameBytes + c * 2
        val sample = (pcm[at].toInt() and 0xFF) or (pcm[at + 1].toInt() shl 8)
        val scaled = (sample.toShort() * gain).toInt()
        pcm[at] = (scaled and 0xFF).toByte()
        pcm[at + 1] = ((scaled shr 8) and 0xFF).toByte()
      }
    }
  }
}
