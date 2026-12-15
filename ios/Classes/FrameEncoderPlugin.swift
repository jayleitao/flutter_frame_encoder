import Accelerate
import AVFoundation
import Flutter

public class FrameEncoderPlugin: NSObject, FlutterPlugin {
  private var sessions: [Int: EncoderSession] = [:]
  private var imageGenerators: [Int: FrameReaderSession] = [:]
  private var nextId = 1
  private let lock = NSLock()

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "io.github.jayleitao/flutter_frame_encoder",
      binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(FrameEncoderPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "start":
      guard let width = args["width"] as? Int,
        let height = args["height"] as? Int,
        let fps = args["fps"] as? Int,
        let bitrate = args["bitrate"] as? Int,
        let path = args["outputPath"] as? String
      else { return result(badArgs()) }
      do {
        let session = try EncoderSession(
          width: width, height: height, fps: fps, bitrate: bitrate,
          url: URL(fileURLWithPath: path))
        lock.lock()
        let id = nextId
        nextId += 1
        sessions[id] = session
        lock.unlock()
        result(id)
      } catch {
        result(FlutterError(code: "start", message: "\(error)", details: nil))
      }
    case "addFrame":
      guard let session = session(args),
        let data = args["rgba"] as? FlutterStandardTypedData
      else { return result(badArgs()) }
      let repeatCount = args["repeat"] as? Int ?? 1
      session.queue.async {
        do {
          try session.append(rgba: data.data, repeat: repeatCount)
          DispatchQueue.main.async { result(nil) }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "frame", message: "\(error)", details: nil))
          }
        }
      }
    case "finish":
      guard let session = session(args), let id = args["id"] as? Int else {
        return result(badArgs())
      }
      remove(id)
      let audio = (args["audioPath"] as? String).map { URL(fileURLWithPath: $0) }
      let fadeMs = args["audioFadeOutMs"] as? Int ?? 0
      let loop = args["loopAudio"] as? Bool ?? false
      session.finish(
        audioURL: audio, audioFadeOut: Double(fadeMs) / 1000, loopAudio: loop
      ) { outcome in
        DispatchQueue.main.async {
          switch outcome {
          case .success(let url): result(url.path)
          case .failure(let error):
            result(FlutterError(code: "finish", message: "\(error)", details: nil))
          }
        }
      }
    case "cancel":
      guard let session = session(args), let id = args["id"] as? Int else {
        return result(nil)
      }
      remove(id)
      session.cancel()
      result(nil)
    case "open":
      guard let path = args["path"] as? String,
        let width = args["width"] as? Int,
        let height = args["height"] as? Int
      else { return result(badArgs()) }
      do {
        let reader = try FrameReaderSession(path: path, width: width, height: height)
        lock.lock()
        let id = nextId
        nextId += 1
        imageGenerators[id] = reader
        lock.unlock()
        result([
          "id": id,
          "durationSeconds": reader.durationSeconds,
          "width": reader.width,
          "height": reader.height,
          "rotationDegrees": reader.rotationDegrees,
        ])
      } catch {
        result(readerError(error))
      }
    case "frameAt":
      guard let reader = imageGenerator(args),
        let seconds = args["seconds"] as? Double
      else { return result(badArgs()) }
      reader.queue.async {
        do {
          let data = try reader.frame(at: seconds)
          DispatchQueue.main.async { result(FlutterStandardTypedData(bytes: data)) }
        } catch {
          DispatchQueue.main.async { result(self.readerError(error)) }
        }
      }
    case "framesBetween":
      guard let reader = imageGenerator(args),
        let start = args["start"] as? Double,
        let end = args["end"] as? Double,
        let fps = args["fps"] as? Int
      else { return result(badArgs()) }
      reader.queue.async {
        do {
          let frames = try reader.frames(start: start, end: end, fps: fps)
          DispatchQueue.main.async { result(frames.map { FlutterStandardTypedData(bytes: $0) }) }
        } catch {
          DispatchQueue.main.async { result(self.readerError(error)) }
        }
      }
    case "closeReader":
      guard let id = args["id"] as? Int else { return result(nil) }
      removeImageGenerator(id)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func session(_ args: [String: Any]) -> EncoderSession? {
    guard let id = args["id"] as? Int else { return nil }
    lock.lock()
    defer { lock.unlock() }
    return sessions[id]
  }

  private func remove(_ id: Int) {
    lock.lock()
    sessions.removeValue(forKey: id)
    lock.unlock()
  }

  private func imageGenerator(_ args: [String: Any]) -> FrameReaderSession? {
    guard let id = args["id"] as? Int else { return nil }
    lock.lock()
    defer { lock.unlock() }
    return imageGenerators[id]
  }

  private func removeImageGenerator(_ id: Int) {
    lock.lock()
    imageGenerators.removeValue(forKey: id)
    lock.unlock()
  }

  private func badArgs() -> FlutterError {
    FlutterError(code: "args", message: "missing or invalid arguments", details: nil)
  }

  private func readerError(_ error: Error) -> FlutterError {
    switch error {
    case FrameReaderError.fileMissing:
      return FlutterError(code: "file_missing", message: "\(error)", details: nil)
    case FrameReaderError.unsupportedCodec(let message):
      return FlutterError(code: "unsupported_codec", message: message, details: nil)
    default:
      return FlutterError(code: "unsupported_codec", message: "\(error)", details: nil)
    }
  }
}

enum EncoderError: Error {
  case writer(String)
}

/// One AVAssetWriter writing H.264 from RGBA frames.
final class EncoderSession {
  let queue = DispatchQueue(label: "flutter_frame_encoder.session")
  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let adaptor: AVAssetWriterInputPixelBufferAdaptor
  private let width: Int
  private let height: Int
  private let fps: Int32
  private let url: URL
  private var frameIndex: Int64 = 0

  init(width: Int, height: Int, fps: Int, bitrate: Int, url: URL) throws {
    self.width = width
    self.height = height
    self.fps = Int32(fps)
    self.url = url
    try? FileManager.default.removeItem(at: url)
    writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    input = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: bitrate,
          AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
          AVVideoExpectedSourceFrameRateKey: fps,
          AVVideoMaxKeyFrameIntervalKey: fps * 2,
        ],
      ])
    input.expectsMediaDataInRealTime = false
    adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: input,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
      ])
    guard writer.canAdd(input) else { throw EncoderError.writer("cannot add video input") }
    writer.add(input)
    guard writer.startWriting() else {
      throw EncoderError.writer(writer.error?.localizedDescription ?? "startWriting failed")
    }
    writer.startSession(atSourceTime: .zero)
  }

  /// Runs on [queue].
  func append(rgba: Data, repeat repeatCount: Int) throws {
    guard let pool = adaptor.pixelBufferPool else {
      throw EncoderError.writer(writer.error?.localizedDescription ?? "no pixel buffer pool")
    }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
    guard let pixelBuffer = buffer else { throw EncoderError.writer("no pixel buffer") }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    rgba.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
      var source = vImage_Buffer(
        data: UnsafeMutableRawPointer(mutating: src.baseAddress!),
        height: vImagePixelCount(height), width: vImagePixelCount(width),
        rowBytes: width * 4)
      var dest = vImage_Buffer(
        data: CVPixelBufferGetBaseAddress(pixelBuffer),
        height: vImagePixelCount(height), width: vImagePixelCount(width),
        rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer))
      // RGBA -> BGRA
      let map: [UInt8] = [2, 1, 0, 3]
      vImagePermuteChannels_ARGB8888(&source, &dest, map, vImage_Flags(kvImageNoFlags))
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

    for _ in 0..<repeatCount {
      while !input.isReadyForMoreMediaData {
        if writer.status == .failed {
          throw EncoderError.writer(writer.error?.localizedDescription ?? "writer failed")
        }
        Thread.sleep(forTimeInterval: 0.002)
      }
      let time = CMTime(value: frameIndex, timescale: fps)
      guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
        throw EncoderError.writer(writer.error?.localizedDescription ?? "append failed")
      }
      frameIndex += 1
    }
  }

  func finish(
    audioURL: URL?, audioFadeOut: Double = 0, loopAudio: Bool = false,
    completion: @escaping (Result<URL, Error>) -> Void
  ) {
    queue.async {
      self.input.markAsFinished()
      self.writer.endSession(atSourceTime: CMTime(value: self.frameIndex, timescale: self.fps))
      self.writer.finishWriting {
        if self.writer.status != .completed {
          completion(.failure(EncoderError.writer(
            self.writer.error?.localizedDescription ?? "finishWriting failed")))
          return
        }
        guard let audioURL = audioURL else { return completion(.success(self.url)) }
        guard audioFadeOut > 0 else {
          return AudioMuxer.mux(
            video: self.url, audio: audioURL, loop: loopAudio, completion: completion)
        }
        let length = CMTime(value: self.frameIndex, timescale: self.fps)
        AudioFader.fade(
          audio: audioURL, length: length, fadeOut: audioFadeOut, loop: loopAudio
        ) { faded in
          switch faded {
          case .failure(let error): completion(.failure(error))
          case .success(let fadedURL):
            AudioMuxer.mux(video: self.url, audio: fadedURL) { outcome in
              try? FileManager.default.removeItem(at: fadedURL)
              completion(outcome)
            }
          }
        }
      }
    }
  }

  func cancel() {
    queue.async {
      self.writer.cancelWriting()
      try? FileManager.default.removeItem(at: self.url)
    }
  }
}

enum FrameReaderError: Error {
  case fileMissing
  case unsupportedCodec(String)
}

/// One `AVAssetImageGenerator` reading frames from a local video file.
///
/// Every frame is rendered letterboxed into an exact `width` x `height`
/// RGBA buffer (not just fit-within-scaled), so the byte count always
/// matches what the Dart-side decode call expects regardless of how the
/// requested box's aspect ratio compares to the clip's own.
final class FrameReaderSession {
  let queue = DispatchQueue(label: "flutter_frame_encoder.reader")
  private let generator: AVAssetImageGenerator
  private let renderWidth: Int
  private let renderHeight: Int

  let durationSeconds: Double
  let width: Int
  let height: Int
  let rotationDegrees: Int

  init(path: String, width: Int, height: Int) throws {
    let asset = AVAsset(url: URL(fileURLWithPath: path))
    guard let track = asset.tracks(withMediaType: .video).first else {
      throw FrameReaderError.fileMissing
    }
    let naturalSize = track.naturalSize
    self.width = Int(naturalSize.width)
    self.height = Int(naturalSize.height)
    rotationDegrees = FrameReaderSession.rotationDegrees(for: track.preferredTransform)
    durationSeconds = CMTimeGetSeconds(asset.duration)
    renderWidth = width
    renderHeight = height

    let generator = AVAssetImageGenerator(asset: asset)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: width, height: height)
    self.generator = generator
  }

  /// Runs on [queue].
  func frame(at seconds: Double) throws -> Data {
    let cgImage = try copyFrame(at: seconds)
    return try Self.render(cgImage, width: renderWidth, height: renderHeight)
  }

  /// Runs on [queue]. Samples `start + k/fps` while `< end` (half-open).
  func frames(start: Double, end: Double, fps: Int) throws -> [Data] {
    guard fps > 0 else { throw FrameReaderError.unsupportedCodec("fps must be positive") }
    var frames: [Data] = []
    let step = 1.0 / Double(fps)
    var k = 0
    var time = start
    while time < end {
      let cgImage = try copyFrame(at: time)
      frames.append(try Self.render(cgImage, width: renderWidth, height: renderHeight))
      k += 1
      time = start + Double(k) * step
    }
    return frames
  }

  private func copyFrame(at seconds: Double) throws -> CGImage {
    do {
      return try generator.copyCGImage(
        at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil)
    } catch {
      throw FrameReaderError.unsupportedCodec("\(error)")
    }
  }

  private static func rotationDegrees(for transform: CGAffineTransform) -> Int {
    let degrees = Int(atan2(transform.b, transform.a) * 180 / .pi)
    switch degrees {
    case 90, -270: return 90
    case 180, -180: return 180
    case 270, -90: return 270
    default: return 0
    }
  }

  /// Renders [image] letterboxed (aspect-fit, centered, black padding) into
  /// an exact [width] x [height] RGBA buffer.
  private static func render(_ image: CGImage, width: Int, height: Int) throws -> Data {
    let bytesPerRow = width * 4
    let byteCount = bytesPerRow * height
    let buffer = UnsafeMutableRawPointer.allocate(
      byteCount: byteCount, alignment: MemoryLayout<UInt8>.alignment)
    defer { buffer.deallocate() }
    buffer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: buffer, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: bytesPerRow, space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else {
      throw FrameReaderError.unsupportedCodec("could not create render context")
    }

    let imageWidth = CGFloat(image.width)
    let imageHeight = CGFloat(image.height)
    let scale = min(CGFloat(width) / imageWidth, CGFloat(height) / imageHeight)
    let drawWidth = imageWidth * scale
    let drawHeight = imageHeight * scale
    let originX = (CGFloat(width) - drawWidth) / 2
    let originY = (CGFloat(height) - drawHeight) / 2
    context.draw(image, in: CGRect(x: originX, y: originY, width: drawWidth, height: drawHeight))

    return Data(bytes: buffer, count: byteCount)
  }
}

/// Adds an audio track to a finished video, trimmed to the video's length,
/// without re-encoding either track.
enum AudioMuxer {
  static func mux(
    video: URL, audio: URL, loop: Bool = false,
    completion: @escaping (Result<URL, Error>) -> Void
  ) {
    let videoAsset = AVURLAsset(url: video)
    let audioAsset = AVURLAsset(url: audio)
    let composition = AVMutableComposition()
    do {
      guard let videoTrack = videoAsset.tracks(withMediaType: .video).first,
        let audioTrack = audioAsset.tracks(withMediaType: .audio).first,
        let compVideo = composition.addMutableTrack(
          withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
        let compAudio = composition.addMutableTrack(
          withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
      else { throw EncoderError.writer("missing video or audio track") }
      let length = videoAsset.duration
      try compVideo.insertTimeRange(
        CMTimeRange(start: .zero, duration: length), of: videoTrack, at: .zero)
      try AudioLoop.insert(
        audioTrack, duration: audioAsset.duration, into: compAudio, length: length, loop: loop)
    } catch {
      return completion(.failure(error))
    }
    let temp = video.deletingLastPathComponent()
      .appendingPathComponent("flutter_frame_encoder_\(UUID().uuidString).mp4")
    guard let export = AVAssetExportSession(
      asset: composition, presetName: AVAssetExportPresetPassthrough)
    else { return completion(.failure(EncoderError.writer("no export session"))) }
    export.outputURL = temp
    export.outputFileType = .mp4
    export.exportAsynchronously {
      guard export.status == .completed else {
        return completion(.failure(EncoderError.writer(
          export.error?.localizedDescription ?? "export failed")))
      }
      do {
        _ = try FileManager.default.replaceItemAt(video, withItemAt: temp)
        completion(.success(video))
      } catch {
        completion(.failure(error))
      }
    }
  }
}

/// Puts an audio track into a composition track: its first `length`, or,
/// with `loop`, the track again and again until `length` is filled.
enum AudioLoop {
  static func insert(
    _ track: AVAssetTrack, duration: CMTime, into comp: AVMutableCompositionTrack,
    length: CMTime, loop: Bool
  ) throws {
    var at = CMTime.zero
    repeat {
      let piece = CMTimeMinimum(duration, CMTimeSubtract(length, at))
      guard piece > .zero else { break }
      try comp.insertTimeRange(CMTimeRange(start: .zero, duration: piece), of: track, at: at)
      at = CMTimeAdd(at, piece)
    } while loop && at < length
  }
}

/// Writes the first `length` of an audio file to a new AAC .m4a whose volume
/// falls to silence over its last `fadeOut` seconds. Only the audio is
/// re-encoded (AVAssetExportPresetAppleM4A with a volume ramp).
enum AudioFader {
  static func fade(
    audio: URL, length: CMTime, fadeOut: Double, loop: Bool = false,
    completion: @escaping (Result<URL, Error>) -> Void
  ) {
    let asset = AVURLAsset(url: audio)
    let composition = AVMutableComposition()
    guard let track = asset.tracks(withMediaType: .audio).first,
      let compTrack = composition.addMutableTrack(
        withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { return completion(.failure(EncoderError.writer("missing audio track"))) }
    let duration = loop ? length : CMTimeMinimum(length, asset.duration)
    do {
      try AudioLoop.insert(
        track, duration: asset.duration, into: compTrack, length: length, loop: loop)
    } catch {
      return completion(.failure(error))
    }
    let fade = CMTime(seconds: min(fadeOut, duration.seconds), preferredTimescale: 600)
    let params = AVMutableAudioMixInputParameters(track: compTrack)
    params.setVolumeRamp(
      fromStartVolume: 1, toEndVolume: 0,
      timeRange: CMTimeRange(start: CMTimeSubtract(duration, fade), duration: fade))
    let mix = AVMutableAudioMix()
    mix.inputParameters = [params]
    let out = FileManager.default.temporaryDirectory
      .appendingPathComponent("flutter_frame_encoder_fade_\(UUID().uuidString).m4a")
    guard let export = AVAssetExportSession(
      asset: composition, presetName: AVAssetExportPresetAppleM4A)
    else { return completion(.failure(EncoderError.writer("no audio export session"))) }
    export.outputURL = out
    export.outputFileType = .m4a
    export.audioMix = mix
    export.exportAsynchronously {
      guard export.status == .completed else {
        return completion(.failure(EncoderError.writer(
          export.error?.localizedDescription ?? "audio fade failed")))
      }
      completion(.success(out))
    }
  }
}
