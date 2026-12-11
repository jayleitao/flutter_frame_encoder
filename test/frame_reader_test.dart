import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_frame_encoder/flutter_frame_encoder.dart';
import 'package:flutter_frame_encoder/frame_reader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('io.github.jayleitao/flutter_frame_encoder');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    FrameReader.isSupportedPlatform = () => true;
  });

  void mockHandler(Future<Object?> Function(MethodCall call) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return handler(call);
    });
  }

  test('open returns metadata from the platform response', () async {
    mockHandler((call) async {
      switch (call.method) {
        case 'open':
          return {
            'id': 3,
            'durationSeconds': 12.5,
            'width': 640,
            'height': 480,
            'rotationDegrees': 90,
          };
        default:
          return null;
      }
    });

    final reader = await FrameReader.open('/tmp/clip.mp4',
        width: 100, height: 50);

    expect(reader.durationSeconds, 12.5);
    expect(reader.nativeWidth, 640);
    expect(reader.nativeHeight, 480);
    expect(reader.rotationDegrees, 90);
    expect(calls.single.method, 'open');
  });

  test('frameAt decodes at the requested size, not the native size',
      () async {
    const requestedWidth = 100;
    const requestedHeight = 50;
    mockHandler((call) async {
      switch (call.method) {
        case 'open':
          return {
            'id': 1,
            'durationSeconds': 5.0,
            'width': 640,
            'height': 480,
            'rotationDegrees': 0,
          };
        case 'frameAt':
          return Uint8List(requestedWidth * requestedHeight * 4);
        default:
          return null;
      }
    });

    final reader = await FrameReader.open('/tmp/clip.mp4',
        width: requestedWidth, height: requestedHeight);
    final image = await reader.frameAt(1.5);

    final frameAtCall = calls.firstWhere((c) => c.method == 'frameAt');
    expect(frameAtCall.arguments, {'id': 1, 'seconds': 1.5});
    expect(image.width, requestedWidth);
    expect(image.height, requestedHeight);
  });

  test(
      'frameAt still decodes at the requested size when the aspect ratio '
      'does not match the clip', () async {
    const requestedWidth = 9;
    const requestedHeight = 16;
    mockHandler((call) async {
      switch (call.method) {
        case 'open':
          return {
            'id': 2,
            'durationSeconds': 5.0,
            'width': 1920,
            'height': 1080,
            'rotationDegrees': 0,
          };
        case 'frameAt':
          return Uint8List(requestedWidth * requestedHeight * 4);
        default:
          return null;
      }
    });

    final reader = await FrameReader.open('/tmp/clip.mp4',
        width: requestedWidth, height: requestedHeight);
    final image = await reader.frameAt(0);

    expect(image.width, requestedWidth);
    expect(image.height, requestedHeight);
  });

  test('framesBetween is a single channel call returning every frame',
      () async {
    const requestedWidth = 20;
    const requestedHeight = 10;
    const frameCount = 4;
    mockHandler((call) async {
      switch (call.method) {
        case 'open':
          return {
            'id': 5,
            'durationSeconds': 5.0,
            'width': 640,
            'height': 480,
            'rotationDegrees': 0,
          };
        case 'framesBetween':
          return List.generate(
              frameCount, (_) => Uint8List(requestedWidth * requestedHeight * 4));
        default:
          return null;
      }
    });

    final reader = await FrameReader.open('/tmp/clip.mp4',
        width: requestedWidth, height: requestedHeight);
    final images = await reader.framesBetween(0, 2, fps: 2);

    expect(calls.where((c) => c.method == 'framesBetween').length, 1);
    expect(images.length, frameCount);
    for (final image in images) {
      expect(image.width, requestedWidth);
      expect(image.height, requestedHeight);
    }
  });

  test('open maps a file_missing platform error to FrameEncoderException',
      () async {
    mockHandler((call) async {
      if (call.method == 'open') {
        throw PlatformException(code: 'file_missing');
      }
      return null;
    });

    expect(
        () => FrameReader.open('/tmp/missing.mp4', width: 10, height: 10),
        throwsA(isA<FrameEncoderException>()
            .having((e) => e.code, 'code', 'file_missing')));
  });

  test('open throws UnsupportedError on an unsupported platform without '
      'calling the channel', () async {
    FrameReader.isSupportedPlatform = () => false;
    mockHandler((call) async => null);

    await expectLater(
        () => FrameReader.open('/tmp/clip.mp4', width: 10, height: 10),
        throwsA(isA<UnsupportedError>()));
    expect(calls, isEmpty);
  });

  test('frameAt and framesBetween throw after close without reaching '
      'the channel', () async {
    mockHandler((call) async {
      switch (call.method) {
        case 'open':
          return {
            'id': 9,
            'durationSeconds': 5.0,
            'width': 640,
            'height': 480,
            'rotationDegrees': 0,
          };
        case 'frameAt':
          return Uint8List(10 * 10 * 4);
        case 'framesBetween':
          return [Uint8List(10 * 10 * 4)];
        default:
          return null;
      }
    });

    final reader =
        await FrameReader.open('/tmp/clip.mp4', width: 10, height: 10);
    await reader.close();
    final callsAfterClose = calls.length;

    await expectLater(() => reader.frameAt(0),
        throwsA(isA<FrameEncoderException>().having((e) => e.code, 'code', 'closed')));
    await expectLater(() => reader.framesBetween(0, 1, fps: 1),
        throwsA(isA<FrameEncoderException>().having((e) => e.code, 'code', 'closed')));
    expect(calls.length, callsAfterClose);
  });
}
