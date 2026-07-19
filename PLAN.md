# Nami — implementation plan & architecture

iOS live-streaming app. Zero external dependencies.
Everything (RTMP, RTSP/RTP, encoders) implemented from scratch.

## Environment facts
- Xcode 26.6, project format: objectVersion 77 with PBXFileSystemSynchronizedRootGroup —
  **new source files are picked up automatically, never edit project.pbxproj to add files.**
- Booted simulator: iPhone 17 Pro (iOS 26.5), UDID DCDAFA37-261E-4324-B158-20C740A2240C.
- MediaMTX running locally: RTSP :8554, RTMP :1935, WHIP :8889, HLS :8888. API (:9997) disabled.
- ffmpeg/ffprobe available at /opt/homebrew/bin for stream verification.
- Simulator has NO camera → SyntheticCaptureSource (test pattern) + real mic via AVCaptureSession.
- Build: `xcodebuild -project Nami.xcodeproj -scheme Nami -destination 'platform=iOS Simulator,id=DCDAFA37-261E-4324-B158-20C740A2240C' build`
- Bundle id: me.stageguard.Nami. iOS 17 deployment target, Swift 5 mode.

## Module map
```
Nami/
  App/NamiApp.swift        entry, DI, debug launch options       [core]
  App/LaunchOptions.swift           -autoURL/-autoStart/-uiScreen parsing [core]
  Core/Models/…                     settings models, connections, store   [done]
  Core/Pipeline/MediaTypes.swift    encoded frame + transport contracts   [done]
  Core/Pipeline/EncoderContracts.swift  VideoEncoding/AudioEncoding       [core]
  Core/Pipeline/PreviewFeed.swift   raw sample buffer fan-out to preview  [core]
  Core/Pipeline/VideoToolboxEncoder.swift  H.264/HEVC VTCompression      [agent 1]
  Core/Pipeline/AACEncoder.swift    AAC via AVAudioConverter              [agent 1]
  Core/Capture/CaptureContracts.swift  CaptureService/CameraControlling   [core]
  Core/Capture/CameraCaptureService.swift  device camera (+multicam)      [agent 4]
  Core/Capture/SyntheticCaptureSource.swift  simulator test pattern       [agent 4]
  Core/Capture/AudioSessionManager.swift  input/data source selection     [agent 4]
  Core/Capture/CaptureServiceFactory.swift  sim/device switch             [agent 4]
  Core/Streaming/TransportFactory.swift  URL scheme → transport           [core]
  Core/Streaming/RTMP/…             RTMP+AMF0+FLV over NWConnection       [agent 2]
  Core/Streaming/RTSP/…             RTSP ANNOUNCE/RECORD + RTP/TCP        [agent 3]
  Core/Streaming/SRT/…              MPEG-TS muxer + libsrt caller         [phase 2]
  Core/Streaming/WHIP/…             WebRTC-WHIP via libwebrtc (raw media) [phase 2]
  Core/BroadcastController.swift    the spine: capture→encode→transports, [core]
                                    stats, ABR, VU meter, reconnect
  UI/Main/…                         preview, overlays, main buttons       [agent 5]
  UI/Options/…                      4-tab options popup                   [agent 6]
  UI/Settings/…                     settings + subscreens + canvas        [agent 7]
```

## Key design decisions
- Timestamps: capture uses host clock (CACurrentMediaTime). Controller rebases all
  encoded frames to epoch = CACurrentMediaTime() at startStreaming; transports get
  seconds-from-zero. B-frames disabled ⇒ dts == pts.
- EncodedVideoFrame.data is AVCC (4-byte BE length-prefixed NALUs, no start codes).
  RTMP uses it as-is; RTSP splits to NALUs and re-packetizes.
- Audio mute = zero PCM in place (track stays, A/V mux stable). Digital input gain
  applied the same way. VU level = RMS computed in the same pass.
- Transports are fire-and-forget: created only after both video parameter sets and
  audio config are known (2s timeout → video-only), silently drop frames unless
  .streaming. Controller requests a keyframe whenever a transport reaches .streaming.
- ABR modes: logarithmicDescend ×0.6 on congestion, slow recovery;
  ladderAscend starts 50% and climbs 15%/5s; hybrid = both. Congestion signal =
  transport queuedBytes > ~1s worth of bitrate.
- Reconnect: controller recreates failed transports with 2s backoff while streaming.
- UI test hooks (DEBUG): -autoURL <url> (inject connection), -autoStart 1,
  -uiScreen options-camera|options-display|options-audio|options-stats|settings|
  settings-connections|settings-camera|settings-video|settings-audio.

## Verification plan
1. Build green → install+launch on booted sim, grant camera/mic via `simctl privacy`.
2. Screenshot every screen via -uiScreen (`simctl io booted screenshot`).
3. Launch with -autoURL rtsp://127.0.0.1:8554/test -autoStart 1 → ffprobe verifies
   h264+aac, correct resolution/fps; repeat for rtmp://127.0.0.1:1935/test, HEVC
   over RTSP, and 2 simultaneous connections.
4. ffmpeg pulls a frame image from the RTSP stream to confirm the test pattern.
