import SwiftUI

/// 68pt record button: white ring with a red circle that morphs into a
/// rounded square while streaming.
struct GoLiveButton: View {
    let isStreaming: Bool
    let action: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Button(action: action) {
                ZStack {
                    Circle()
                        .strokeBorder(Color.white, lineWidth: 4)
                    RoundedRectangle(cornerRadius: isStreaming ? 6 : 27, style: .continuous)
                        .fill(Color.red)
                        .frame(width: isStreaming ? 28 : 54,
                               height: isStreaming ? 28 : 54)
                }
                .frame(width: 68, height: 68)
                .contentShape(Circle())
            }
            .buttonStyle(PressScaleButtonStyle())
            .animation(.easeInOut(duration: 0.2), value: isStreaming)
            .accessibilityIdentifier("btn-golive")

            Text(isStreaming ? "STOP" : "GO LIVE")
                .font(.caption2.weight(.semibold).smallCaps())
                .foregroundStyle(.gray)
        }
    }
}

struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
