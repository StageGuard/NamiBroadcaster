import SwiftUI

struct AudioSettingsView: View {
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        Form {
            inputSection
            formatSection
            gainSection
        }
        .navigationTitle("Audio")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Input

    private var inputSection: some View {
        Section {
            Picker("Audio Input", selection: $settingsStore.settings.audio.inputKind) {
                ForEach(AudioInputKind.allCases) { kind in
                    Text(kind.label).tag(kind)
                }
            }
            if settingsStore.settings.audio.inputKind == .builtIn {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Mic Position")
                    Picker("Mic Position", selection: $settingsStore.settings.audio.micPosition) {
                        ForEach(MicPosition.allCases) { position in
                            Text(position.label).tag(position)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }
        } header: {
            Text("Input")
        } footer: {
            if settingsStore.settings.audio.inputKind == .builtIn {
                Text("Choose which built-in microphone to prefer (e.g. bottom/front/back).")
            }
        }
    }

    // MARK: - Format

    private var formatSection: some View {
        Section("Format") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Channels")
                Picker("Channels", selection: $settingsStore.settings.audio.channels) {
                    ForEach(AudioChannelSetting.allCases) { channels in
                        Text(channels.label).tag(channels)
                    }
                }
                .pickerStyle(.segmented)
            }
            Picker("Bitrate", selection: $settingsStore.settings.audio.bitrate) {
                ForEach(AudioBitrateSetting.allCases) { bitrate in
                    Text(bitrate.label).tag(bitrate)
                }
            }
            .pickerStyle(.menu)
            VStack(alignment: .leading, spacing: 6) {
                Text("Sample Rate")
                Picker("Sample Rate", selection: $settingsStore.settings.audio.sampleRate) {
                    ForEach(AudioSampleRateSetting.allCases) { rate in
                        Text(rate.label).tag(rate)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
    }

    // MARK: - Gain

    private var gainSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Input Gain")
                    Spacer()
                    Text("\(Int(round(settingsStore.settings.audio.inputGain * 100)))%")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                // Same binding path as the options popup's gain slider.
                Slider(value: $settingsStore.settings.audio.inputGain, in: 0...2)
            }
        } header: {
            Text("Gain")
        } footer: {
            Text("Digital gain applied to the microphone signal. 100% = unity.")
        }
    }
}
