import Foundation

/// Debug/test launch arguments (DEBUG builds only):
///   -autoURL <url[,url2...]> inject enabled "AutoTest-N" connections (replacing others)
///   -autoStart 1             start streaming ~2s after the preview is up
///   -videoCodec h264|hevc    override the configured video codec
///   -uiScreen <name>         auto-open a screen for screenshot verification:
///       options-camera | options-display | options-audio | options-stats |
///       settings | settings-connections | settings-camera | settings-video |
///       settings-audio
struct LaunchOptions {
    var autoConnectURLs: [String] = []
    var autoStart = false
    var videoCodecOverride: VideoCodecSetting?
    var orientationOverride: StreamOrientation?
    var uiScreen: String?

    static func parse(_ args: [String] = ProcessInfo.processInfo.arguments) -> LaunchOptions {
        var options = LaunchOptions()
        #if DEBUG
        var iterator = args.makeIterator()
        while let arg = iterator.next() {
            switch arg {
            case "-autoURL":
                options.autoConnectURLs = (iterator.next() ?? "")
                    .split(separator: ",").map(String.init).filter { !$0.isEmpty }
            case "-autoStart": options.autoStart = iterator.next() == "1"
            case "-videoCodec":
                options.videoCodecOverride = VideoCodecSetting(rawValue: iterator.next() ?? "")
            case "-orientation":
                options.orientationOverride = StreamOrientation(rawValue: iterator.next() ?? "")
            case "-uiScreen": options.uiScreen = iterator.next()
            default: break
            }
        }
        #endif
        return options
    }
}
