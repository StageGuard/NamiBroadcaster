import SwiftUI

/// Audio input controls: digital gain, input port selection and (where the
/// hardware exposes data sources) the preferred built-in mic position.
struct OptionsAudioTab: View {
    @EnvironmentObject private var settingsStore: SettingsStore
    @ObservedObject private var audioSession = AudioSessionManager.shared

    var body: some View {
        VStack(spacing: 20) {
            gainSection
            microphoneSection
            if audioSession.supportsDataSources {
                micPositionSection
            }
        }
        .onAppear { audioSession.refresh() }
    }

    // MARK: - Gain

    private var gainSection: some View {
        OptionsSection(footer: "Digital gain applied before encoding.") {
            VStack(spacing: 4) {
                HStack {
                    Text("Input Gain")
                    Spacer()
                    Text("\(Int((settingsStore.settings.audio.inputGain * 100).rounded()))%")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $settingsStore.settings.audio.inputGain, in: 0...2)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Input port

    private var microphoneSection: some View {
        OptionsSection(title: "Microphone", footer: "Auto follows the system's active input.") {
            microphoneRow(title: "Auto", subtitle: "System default", uid: nil)
            ForEach(audioSession.availableInputs) { input in
                OptionsRowDivider()
                microphoneRow(title: input.name, subtitle: input.portTypeLabel, uid: input.uid)
            }
        }
    }

    private func microphoneRow(title: String, subtitle: String?, uid: String?) -> some View {
        Button {
            audioSession.selectInput(uid: uid)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 12)
                if audioSession.currentInputUID == uid {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Built-in mic position

    private var micPositionSection: some View {
        OptionsSection(
            title: "Preferred Source",
            footer: "Picks which built-in microphone to favor. Recent iPhones expose bottom, front and back mics."
        ) {
            Picker("Preferred Source", selection: micPositionSelection) {
                ForEach(micPositions) { position in
                    Text(position.label).tag(position)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private var micPositions: [MicPosition] {
        [.auto] + audioSession.availableMicPositions.filter { $0 != .auto }
    }

    private var micPositionSelection: Binding<MicPosition> {
        Binding(
            get: { audioSession.currentMicPosition },
            set: { audioSession.setPreferredMicPosition($0) }
        )
    }
}
