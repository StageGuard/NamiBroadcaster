import SwiftUI

/// Preview/overlay preferences; binds straight into the persisted settings.
struct OptionsDisplayTab: View {
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var broadcaster: BroadcastController

    var body: some View {
        VStack(spacing: 20) {
            OptionsSection(
                title: "Preview",
                footer: "Fill crops the preview to fill the screen; Fit letterboxes the whole frame."
            ) {
                OptionsRow("Preview Mode") {
                    Picker("Preview Mode", selection: $settingsStore.settings.display.previewMode) {
                        ForEach(PreviewMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 180)
                }
            }

            OptionsSection(
                title: "Orientation",
                footer: broadcaster.isStreaming
                    ? "Orientation is locked while live."
                    : "Rotates the app and the published stream together. Locked while live."
            ) {
                OptionsRow("Orientation") {
                    Picker("Orientation", selection: $settingsStore.settings.camera.orientation) {
                        ForEach(StreamOrientation.allCases) { orientation in
                            Text(orientation.label).tag(orientation)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 180)
                    .disabled(broadcaster.isStreaming)
                }
            }

            OptionsSection(
                title: "Overlays",
                footer: "Grid shows rule-of-thirds lines. Horizon level indicates device tilt. The VU meter shows live mic level."
            ) {
                OptionsRow("Grid") {
                    Toggle("Grid", isOn: $settingsStore.settings.display.showGrid)
                        .labelsHidden()
                }
                OptionsRowDivider()
                OptionsRow("Horizon Level") {
                    Toggle("Horizon Level", isOn: $settingsStore.settings.display.showHorizonLevel)
                        .labelsHidden()
                }
                OptionsRowDivider()
                OptionsRow("VU Meter") {
                    Toggle("VU Meter", isOn: $settingsStore.settings.display.showVUMeter)
                        .labelsHidden()
                }
            }
        }
    }
}
