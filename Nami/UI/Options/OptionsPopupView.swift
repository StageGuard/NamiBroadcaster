import SwiftUI

// MARK: - Tabs

enum OptionsTab: String, CaseIterable, Identifiable {
    case camera, display, audio, stats

    var id: String { rawValue }

    var label: String {
        switch self {
        case .camera: return "Camera"
        case .display: return "Display"
        case .audio: return "Audio"
        case .stats: return "Stats"
        }
    }
}

// MARK: - Popup

/// Compact in-stream options sheet: segmented tab picker pinned on top,
/// selected tab content scrolling below. Presented over the live preview.
struct OptionsPopupView: View {
    @State private var selectedTab: OptionsTab
    private let onDismiss: () -> Void

    init(initialTab: OptionsTab = .camera, onDismiss: @escaping () -> Void = {}) {
        _selectedTab = State(initialValue: initialTab)
        self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Section", selection: $selectedTab) {
                    ForEach(OptionsTab.allCases) { tab in
                        Text(tab.label).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .background(.thinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close options")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            ScrollView {
                Group {
                    switch selectedTab {
                    case .camera: OptionsCameraTab()
                    case .display: OptionsDisplayTab()
                    case .audio: OptionsAudioTab()
                    case .stats: OptionsStatsTab()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .background(Color.clear)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Adaptive presentation

/// In portrait this behaves like a two-detent bottom sheet whose initial and
/// lower anchor is exactly half of the screen. In landscape it becomes a
/// right-aligned panel occupying 60% of the available width, avoiding iPhone's
/// compact-height full-screen sheet adaptation.
struct AdaptiveOptionsOverlay: View {
    @Binding var isPresented: Bool
    let initialTab: OptionsTab

    @State private var portraitDetent: PortraitDetent = .half
    @GestureState private var dragTranslation: CGFloat = 0

    private enum PortraitDetent {
        case half
        case expanded
    }

    var body: some View {
        GeometryReader { proxy in
            let isLandscape = proxy.size.width > proxy.size.height

            ZStack {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismiss() }

                if isLandscape {
                    landscapePanel(in: proxy)
                } else {
                    portraitPanel(in: proxy)
                }
            }
        }
        .ignoresSafeArea()
        .accessibilityAddTraits(.isModal)
    }

    private func landscapePanel(in proxy: GeometryProxy) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 28,
            bottomLeadingRadius: 28,
            bottomTrailingRadius: 0,
            topTrailingRadius: 0,
            style: .continuous)
        let availableHeight = proxy.size.height
            - proxy.safeAreaInsets.top
            - proxy.safeAreaInsets.bottom
            - 24

        return OptionsPopupView(initialTab: initialTab, onDismiss: dismiss)
            .frame(
                width: proxy.size.width * 0.60,
                height: max(240, availableHeight))
            .namiLiquidGlass(in: shape)
            .clipShape(shape)
            .shadow(color: .black.opacity(0.3), radius: 28, x: -12)
            .padding(.top, proxy.safeAreaInsets.top)
            .padding(.bottom, proxy.safeAreaInsets.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }

    private func portraitPanel(in proxy: GeometryProxy) -> some View {
        let halfHeight = proxy.size.height * 0.50
        let expandedHeight = proxy.size.height - max(proxy.safeAreaInsets.top + 8, 20)
        let baseHeight = portraitDetent == .half ? halfHeight : expandedHeight
        let displayedHeight = min(
            expandedHeight,
            max(halfHeight * 0.72, baseHeight - dragTranslation))
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 28,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: 28,
            style: .continuous)

        return VStack(spacing: 0) {
            Capsule()
                .fill(.secondary)
                .frame(width: 36, height: 5)
                .padding(.top, 8)
                .padding(.bottom, 2)
                .contentShape(Rectangle().inset(by: -16))
                .gesture(portraitDragGesture(
                    halfHeight: halfHeight,
                    expandedHeight: expandedHeight,
                    baseHeight: baseHeight))
                .accessibilityLabel("Resize options")

            OptionsPopupView(initialTab: initialTab, onDismiss: dismiss)
        }
        .frame(width: proxy.size.width, height: displayedHeight, alignment: .top)
        .namiLiquidGlass(in: shape)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.3), radius: 24, y: -8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.interactiveSpring, value: portraitDetent)
    }

    private func portraitDragGesture(
        halfHeight: CGFloat,
        expandedHeight: CGFloat,
        baseHeight: CGFloat
    ) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($dragTranslation) { value, state, _ in
                state = value.translation.height
            }
            .onEnded { value in
                let projectedHeight = baseHeight - value.predictedEndTranslation.height
                if projectedHeight < halfHeight * 0.72 {
                    dismiss()
                    return
                }
                let midpoint = (halfHeight + expandedHeight) / 2
                portraitDetent = projectedHeight >= midpoint ? .expanded : .half
            }
    }

    private func dismiss() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isPresented = false
        }
    }
}

private extension View {
    @ViewBuilder
    func namiLiquidGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.tint(Color.black.opacity(0.12)), in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }
}

// MARK: - Shared building blocks for the option tabs

/// Inset-grouped-style section card; the tabs live in a plain ScrollView, so
/// this mimics Form/List section chrome.
struct OptionsSection<Content: View>: View {
    private let title: String?
    private let footer: String?
    private let content: Content

    init(title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title.uppercased())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            VStack(spacing: 0) { content }
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
        }
    }
}

/// Standard "label left, control right" row.
struct OptionsRow<Content: View>: View {
    private let label: String
    private let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
            Spacer(minLength: 12)
            content
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
    }
}

/// Divider indented to align with row labels.
struct OptionsRowDivider: View {
    var body: some View {
        Divider().padding(.leading, 16)
    }
}
