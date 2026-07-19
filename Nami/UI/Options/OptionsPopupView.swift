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

    init(initialTab: OptionsTab = .camera) {
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $selectedTab) {
                ForEach(OptionsTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 18) // clears the sheet drag indicator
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
        .background(Color(.systemGroupedBackground))
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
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
                .background(Color(.secondarySystemGroupedBackground))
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
