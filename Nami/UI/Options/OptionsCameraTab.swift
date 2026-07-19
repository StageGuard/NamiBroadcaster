import SwiftUI

/// Live camera controls (torch / exposure / lens / zoom / white balance /
/// stabilization). Local @State mirrors keep the sliders smooth; they are
/// re-synced whenever the controller publishes a new CameraRuntimeState,
/// except while the user is actively dragging.
struct OptionsCameraTab: View {
    @EnvironmentObject private var broadcaster: BroadcastController

    @State private var torchOn = false
    @State private var exposure: Float = 0
    @State private var lens: CameraLens = .wide
    @State private var zoom: Double = 1
    @State private var wbMode: WhiteBalanceSetting = .auto
    @State private var wbTemperature: Float = 5000
    @State private var stabilization: StabilizationSetting = .off

    @State private var isEditingExposure = false
    @State private var isEditingZoom = false
    @State private var isEditingWBTemperature = false

    private var state: CameraRuntimeState { broadcaster.cameraState }

    var body: some View {
        VStack(spacing: 20) {
            torchAndExposureSection
            lensAndZoomSection
            whiteBalanceSection
            stabilizationSection
        }
        .onAppear { sync(from: state) }
        .onChange(of: broadcaster.cameraState) { _, newState in sync(from: newState) }
        .onChange(of: torchOn) { _, on in
            if on != state.isTorchOn { broadcaster.setTorch(on) }
        }
        .onChange(of: exposure) { _, ev in
            if abs(ev - state.exposureBias) > 0.001 { broadcaster.setExposureBias(ev) }
        }
        .onChange(of: lens) { _, newLens in
            if newLens != state.currentLens { broadcaster.selectLens(newLens) }
        }
        .onChange(of: zoom) { _, factor in
            if abs(factor - Double(state.zoomFactor)) > 0.005 { broadcaster.setZoom(CGFloat(factor)) }
        }
        .onChange(of: wbMode) { _, mode in
            if mode != state.whiteBalanceMode {
                broadcaster.setWhiteBalance(mode, temperature: state.wbTemperature)
            }
        }
        .onChange(of: wbTemperature) { _, kelvin in
            if wbMode == .fixed, abs(kelvin - state.wbTemperature) >= 1 {
                broadcaster.setWhiteBalance(.fixed, temperature: kelvin)
            }
        }
        .onChange(of: stabilization) { _, mode in
            if mode != state.stabilization { broadcaster.setStabilization(mode) }
        }
    }

    // MARK: - Sections

    private var torchAndExposureSection: some View {
        OptionsSection {
            OptionsRow("Torch") {
                Toggle("Torch", isOn: $torchOn)
                    .labelsHidden()
                    .disabled(!state.hasTorch)
            }
            OptionsRowDivider()
            VStack(spacing: 4) {
                HStack {
                    Text("Exposure")
                    Spacer()
                    Text(String(format: "%+.1f EV", exposure))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $exposure, in: exposureRange, step: 0.1) { editing in
                    isEditingExposure = editing
                    if !editing { broadcaster.setExposureBias(exposure) }
                }
                .disabled(!canAdjustExposure)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private var lensAndZoomSection: some View {
        OptionsSection {
            OptionsRow("Lens") {
                Picker("Lens", selection: $lens) {
                    ForEach(state.availableLenses) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)
                .disabled(state.availableLenses.count <= 1)
            }
            OptionsRowDivider()
            VStack(spacing: 4) {
                HStack {
                    Text("Zoom")
                    Spacer()
                    Text(String(format: "%.1f×", zoom))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $zoom, in: zoomRange) { editing in
                    isEditingZoom = editing
                    if !editing { broadcaster.setZoom(CGFloat(zoom)) }
                }
                .disabled(!canAdjustZoom)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private var whiteBalanceSection: some View {
        OptionsSection(title: "White Balance") {
            OptionsRow("Mode") {
                Picker("White Balance", selection: $wbMode) {
                    ForEach(WhiteBalanceSetting.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 180)
            }
            if wbMode == .fixed {
                OptionsRowDivider()
                VStack(spacing: 4) {
                    HStack {
                        Text("Temperature")
                        Spacer()
                        Text("\(Int(wbTemperature)) K")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $wbTemperature, in: wbTemperatureRange, step: 100) { editing in
                        isEditingWBTemperature = editing
                        if !editing { broadcaster.setWhiteBalance(.fixed, temperature: wbTemperature) }
                    }
                    .disabled(!canAdjustWBTemperature)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
    }

    private var stabilizationSection: some View {
        OptionsSection(title: "Stabilization") {
            Picker("Stabilization", selection: $stabilization) {
                ForEach(state.supportedStabilizationModes) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .disabled(state.supportedStabilizationModes.count <= 1)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    // MARK: - Safe ranges (Slider traps on an empty/inverted range)

    private var canAdjustExposure: Bool { state.minExposureBias < state.maxExposureBias }
    private var exposureRange: ClosedRange<Float> {
        canAdjustExposure ? state.minExposureBias...state.maxExposureBias : -2...2
    }

    private var canAdjustZoom: Bool { state.minZoom < state.maxZoom }
    private var zoomRange: ClosedRange<Double> {
        canAdjustZoom ? Double(state.minZoom)...Double(state.maxZoom) : 1...2
    }

    private var canAdjustWBTemperature: Bool { state.minWBTemperature < state.maxWBTemperature }
    private var wbTemperatureRange: ClosedRange<Float> {
        canAdjustWBTemperature ? state.minWBTemperature...state.maxWBTemperature : 2500...8000
    }

    // MARK: - State sync

    /// Mirrors runtime state into the local controls without fighting an
    /// in-progress drag. The onChange handlers no-op when the new value
    /// already matches the runtime state, so this never echoes a set back.
    private func sync(from newState: CameraRuntimeState) {
        if torchOn != newState.isTorchOn { torchOn = newState.isTorchOn }
        if !isEditingExposure, exposure != newState.exposureBias { exposure = newState.exposureBias }
        if lens != newState.currentLens { lens = newState.currentLens }
        if !isEditingZoom {
            let factor = Double(newState.zoomFactor)
            if zoom != factor { zoom = factor }
        }
        if wbMode != newState.whiteBalanceMode { wbMode = newState.whiteBalanceMode }
        if !isEditingWBTemperature, wbTemperature != newState.wbTemperature {
            wbTemperature = newState.wbTemperature
        }
        if stabilization != newState.stabilization { stabilization = newState.stabilization }
    }
}
