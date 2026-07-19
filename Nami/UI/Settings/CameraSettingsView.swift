import SwiftUI

struct CameraSettingsView: View {
    @EnvironmentObject private var settingsStore: SettingsStore

    var body: some View {
        Form {
            cameraSection
            behaviorSection
            multiCamSection
        }
        .navigationTitle("Camera")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Sections

    private var cameraSection: some View {
        Section {
            Picker("Initial Camera", selection: $settingsStore.settings.camera.initialCamera) {
                ForEach(CameraPosition.allCases) { position in
                    Text(position.label).tag(position)
                }
            }
            Picker("Back Lens", selection: $settingsStore.settings.camera.backLens) {
                ForEach(CameraLens.allCases) { lens in
                    Text(lens.label).tag(lens)
                }
            }
            Picker("Front Lens", selection: $settingsStore.settings.camera.frontLens) {
                ForEach(CameraLens.allCases) { lens in
                    Text(lens.label).tag(lens)
                }
            }
            Picker("Resolution", selection: $settingsStore.settings.camera.resolution) {
                ForEach(CaptureResolution.allCases) { resolution in
                    Text(resolution.label).tag(resolution)
                }
            }
            Picker("Frame Rate", selection: $settingsStore.settings.camera.frameRate) {
                ForEach(FrameRateSetting.allCases) { fps in
                    Text("\(fps.label) fps").tag(fps)
                }
            }
            Picker("Orientation", selection: $settingsStore.settings.camera.orientation) {
                ForEach(StreamOrientation.allCases) { orientation in
                    Text(orientation.label).tag(orientation)
                }
            }
        } header: {
            Text("Camera")
        } footer: {
            Text("Orientation of the encoded stream.")
        }
    }

    private var behaviorSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Initial Zoom")
                    Spacer()
                    Text(String(format: "%.1fx", settingsStore.settings.camera.initialZoom))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $settingsStore.settings.camera.initialZoom, in: 1...8, step: 0.1)
            }
            Picker("Stabilization", selection: $settingsStore.settings.camera.stabilization) {
                ForEach(StabilizationSetting.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
        } header: {
            Text("Behavior")
        } footer: {
            Text("Cine++ (Cinematic Extended Enhanced) requires iOS 18 and device support.")
        }
    }

    private var multiCamSection: some View {
        Section {
            Picker("Multi-Cam Mode", selection: $settingsStore.settings.camera.multiCamMode) {
                ForEach(MultiCamMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            if settingsStore.settings.camera.multiCamMode == .custom {
                NavigationLink("Edit Layout") {
                    MultiCamLayoutCanvas()
                }
            }
        } header: {
            Text("Multi-Camera")
        } footer: {
            Text("Requires a multi-cam capable device. Not available in Simulator.")
        }
    }
}
