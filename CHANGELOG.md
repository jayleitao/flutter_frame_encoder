## Unreleased

- `finish(loopAudio: true)`: a soundtrack shorter than the video starts again from the top until the video ends (iOS: the track inserted again in the composition; Android: the extractor seeks back to the start, with times shifted). Off by default.
- `finish(audioFadeOut:)`: the soundtrack fades to silence over its last part. Only the audio is re-encoded (iOS: AVAssetExportSession with a volume ramp; Android: MediaCodec decode, scale, AAC encode); the video stays untouched.
- Added `FrameReader` (`frame_reader.dart`): open a local video file and read decoded frames as `ui.Image`, one at a time (`frameAt`) or batched (`framesBetween`), with duration/dimension/rotation metadata read at `open`. Backed by `AVAssetImageGenerator` on iOS and `MediaMetadataRetriever` on Android. iOS/Android only, same as `FrameEncoder`. Every frame is returned at exactly the requested `width`×`height`, letterboxed rather than stretched or cropped when the clip's aspect ratio differs.

## 0.1.0

- First version: RGBA frames and ui.Image to H.264 MP4 on iOS (AVAssetWriter) and Android (MediaCodec), optional AAC soundtrack.
