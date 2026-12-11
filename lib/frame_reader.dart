/// Reads individual frames out of a local video file, decoded by the
/// platform's own decoder (`AVAssetImageGenerator` on iOS,
/// `MediaMetadataRetriever` on Android).
///
/// ```dart
/// final reader = await FrameReader.open('/tmp/clip.mp4', width: 1080, height: 1080);
/// final frame = await reader.frameAt(1.5);
/// final frames = await reader.framesBetween(0, 2, fps: 30);
/// await reader.close();
/// ```
///
/// Not supported on web or desktop; [open] throws [UnsupportedError] there
/// without making a platform channel call.
library frame_reader;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

import 'flutter_frame_encoder.dart';

/// One open video file being read frame by frame.
class FrameReader {
  FrameReader._(
    this._id,
    this.durationSeconds,
    this.nativeWidth,
    this.nativeHeight,
    this.rotationDegrees,
    this._width,
    this._height,
  );

  static const MethodChannel _channel =
      MethodChannel('io.github.jayleitao/flutter_frame_encoder');

  /// Whether `FrameReader` is supported on the current platform. Overridable
  /// so tests can force the unsupported branch without a real web/desktop
  /// build.
  static bool Function() isSupportedPlatform = _defaultIsSupportedPlatform;

  static bool _defaultIsSupportedPlatform() =>
      !kIsWeb && (Platform.isIOS || Platform.isAndroid);

  final int _id;

  /// Length of the clip, from its own metadata.
  final double durationSeconds;

  /// The clip's native width in pixels (post-rotation), for information.
  final int nativeWidth;

  /// The clip's native height in pixels (post-rotation), for information.
  final int nativeHeight;

  /// Rotation metadata on the clip's video track: 0, 90, 180 or 270.
  final int rotationDegrees;

  /// The width every frame from this reader is decoded at: the value
  /// requested in [open], not [nativeWidth]. The platform side always
  /// renders frames at exactly this size (letterboxed), so decode calls must
  /// use it, not the clip's own dimensions.
  final int _width;

  /// The height every frame from this reader is decoded at; see [_width].
  final int _height;

  bool _closed = false;

  /// Opens the video at [path] for reading. Every frame returned by
  /// [frameAt]/[framesBetween] is sized to exactly [width] x [height]
  /// (letterboxed to the clip's own aspect ratio), regardless of the clip's
  /// native dimensions.
  static Future<FrameReader> open(
    String path, {
    required int width,
    required int height,
  }) async {
    if (!isSupportedPlatform()) {
      throw UnsupportedError('FrameReader is not supported on this platform');
    }
    final map = await _invoke<Map<Object?, Object?>>('open', {
      'path': path,
      'width': width,
      'height': height,
    });
    return FrameReader._(
      map!['id'] as int,
      (map['durationSeconds'] as num).toDouble(),
      map['width'] as int,
      map['height'] as int,
      map['rotationDegrees'] as int,
      width,
      height,
    );
  }

  /// Returns the frame at [seconds], already rotated upright and sized to
  /// the `width`/`height` passed to [open].
  Future<ui.Image> frameAt(double seconds) async {
    _checkOpen();
    final bytes =
        await _invoke<Uint8List>('frameAt', {'id': _id, 'seconds': seconds});
    return _decode(bytes!);
  }

  /// Returns the frames sampled at [fps] between [start] (inclusive) and
  /// [end] (exclusive), in one platform channel call regardless of how many
  /// frames that is.
  Future<List<ui.Image>> framesBetween(
    double start,
    double end, {
    required int fps,
  }) async {
    _checkOpen();
    final buffers = await _invoke<List<Object?>>('framesBetween', {
      'id': _id,
      'start': start,
      'end': end,
      'fps': fps,
    });
    return Future.wait(buffers!.cast<Uint8List>().map(_decode));
  }

  /// Closes this reader. Safe to call more than once. After this,
  /// [frameAt] and [framesBetween] throw without reaching the channel.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _invoke<void>('closeReader', {'id': _id});
  }

  void _checkOpen() {
    if (_closed) {
      throw FrameEncoderException('closed', 'this reader is closed');
    }
  }

  Future<ui.Image> _decode(Uint8List rgba) {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      rgba, _width, _height, ui.PixelFormat.rgba8888, completer.complete);
    return completer.future;
  }

  static Future<T?> _invoke<T>(String method, Map<String, Object?> args) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw FrameEncoderException(e.code, e.message);
    }
  }
}
