import SwiftUI

struct VideoEncodingSettingsView: View {
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        Form {
            bitrateSection
            encoderSection
            adaptiveSection
        }
        .navigationTitle("Video Encoding")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Bitrate

    private var bitrateSection: some View {
        Section {
            Toggle("Match Resolution", isOn: $settingsStore.settings.video.matchResolutionBitrate)
            if !settingsStore.settings.video.matchResolutionBitrate {
                HStack {
                    Text("Bitrate")
                    Spacer()
                    TextField("kbps", text: customBitrateText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                    Text("kbps")
                        .foregroundStyle(.secondary)
                }
                Slider(value: customBitrateSlider, in: 250...20_000, step: 250)
            }
        } header: {
            Text("Bitrate")
        } footer: {
            Text("Recommended for current camera settings: \(recommendedKbps) kbps")
        }
    }

    /// Text-field binding that mirrors customBitrateKbps as digits.
    private var customBitrateText: Binding<String> {
        Binding(
            get: { String(settingsStore.settings.video.customBitrateKbps) },
            set: { text in
                let digits = text.filter(\.isNumber)
                guard let value = Int(digits), value > 0 else { return }
                settingsStore.settings.video.customBitrateKbps = min(value, 100_000)
            })
    }

    /// Slider binding; the displayed position is clamped to the slider range
    /// but manual out-of-range typed values are preserved until dragged.
    private var customBitrateSlider: Binding<Double> {
        Binding(
            get: { Double(min(max(settingsStore.settings.video.customBitrateKbps, 250), 20_000)) },
            set: { settingsStore.settings.video.customBitrateKbps = Int($0) })
    }

    private var recommendedKbps: Int {
        let settings = settingsStore.settings
        return VideoEncodingSettings.recommendedBitrate(
            resolution: settings.camera.resolution,
            fps: settings.camera.frameRate.rawValue,
            codec: settings.video.codec) / 1000
    }

    // MARK: - Encoder

    private var encoderSection: some View {
        Section {
            Stepper(value: $settingsStore.settings.video.keyframeIntervalSeconds, in: 1...10, step: 1) {
                Text("Keyframe every \(Int(settingsStore.settings.video.keyframeIntervalSeconds))s")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Bitrate Mode")
                Picker("Bitrate Mode", selection: $settingsStore.settings.video.bitrateMode) {
                    ForEach(BitrateMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Format")
                Picker("Format", selection: $settingsStore.settings.video.codec) {
                    ForEach(VideoCodecSetting.allCases) { codec in
                        Text(codec.label).tag(codec)
                    }
                }
                .pickerStyle(.segmented)
            }
            Toggle("HDR Video", isOn: $settingsStore.settings.video.hdrVideo)
        } header: {
            Text("Encoder")
        } footer: {
            Text("HDR: 10-bit HLG, HEVC only — forces HEVC Main10 when supported.")
        }
    }

    // MARK: - Adaptive bitrate

    private var adaptiveSection: some View {
        Section {
            Picker("Adaptive Bitrate", selection: $settingsStore.settings.video.adaptiveBitrate) {
                ForEach(AdaptiveBitrateMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.menu)
        } header: {
            Text("Adaptive Bitrate")
        } footer: {
            Text(adaptiveFooter)
        }
    }

    private var adaptiveFooter: String {
        switch settingsStore.settings.video.adaptiveBitrate {
        case .off:
            return "Bitrate stays fixed."
        case .logarithmicDescend:
            return "Cuts bitrate quickly on congestion, recovers slowly."
        case .ladderAscend:
            return "Starts at half bitrate and climbs step-by-step to maximum."
        case .hybrid:
            return "Descends fast on congestion, climbs back when the network recovers."
        }
    }
}
