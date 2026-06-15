import SwiftUI

struct HoldToTalkButton: View {
    let state: RecordingState
    let isEnabled: Bool
    let disabledText: String
    let onTap: () -> Void
    /// When `true`, render a shorter button (good for iPhone
    /// landscape where vertical space is precious). Default is the
    /// full-height design used in portrait + iPad.
    var compactHeight: Bool = false

    @State private var isPressed = false

    var body: some View {
        Button(action: onTap) {
            content
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isPressed = true }
                .onEnded { _ in isPressed = false }
        )
        .disabled(!isEnabled || state == .processing)
        .opacity(isEnabled ? 1 : 0.62)
        .accessibilityLabel(buttonText)
    }

    private var content: some View {
        // Compact mode trims height ~30% and uses slightly smaller
        // icon + text. Still meets Apple's 44pt minimum tap-target
        // (compact height is 48pt). Visual hierarchy preserved by
        // keeping the strong accent color + bold weight.
        let height: CGFloat = compactHeight ? 48 : Constants.Layout.buttonHeight
        let iconFont: Font = compactHeight ? .body : .title2
        let textFont: Font = compactHeight ? .callout.weight(.semibold) : .headline.weight(.semibold)

        return ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(backgroundColor)
                .frame(height: height)
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(strokeColor, lineWidth: isPressed ? 3 : 1)
                )
                .scaleEffect(isPressed ? 0.96 : 1.0)
                .animation(.easeInOut(duration: 0.1), value: isPressed)

            HStack(spacing: compactHeight ? 8 : 10) {
                Image(systemName: iconName)
                    .font(iconFont)

                Text(buttonText)
                    .font(textFont)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .padding(.horizontal, compactHeight ? 14 : 18)
            .foregroundColor(foregroundColor)
        }
    }

    private var backgroundColor: Color {
        switch state {
        case .idle:
            return isEnabled ? Constants.Colors.accent : Color.gray.opacity(0.24)
        case .recording:
            return Constants.Colors.liveRed.opacity(0.2)
        case .processing:
            return Color.gray.opacity(0.2)
        case .error:
            return Color.red.opacity(0.2)
        }
    }

    private var strokeColor: Color {
        switch state {
        case .idle:
            return isEnabled ? Constants.Colors.accent.opacity(0.5) : Color.gray.opacity(0.28)
        case .recording:
            return Constants.Colors.liveRed
        case .processing:
            return Color.gray
        case .error:
            return Color.red
        }
    }

    private var foregroundColor: Color {
        switch state {
        case .idle:
            return isEnabled ? .white : Constants.Colors.textSecondary
        case .recording:
            return Constants.Colors.liveRed
        case .processing:
            return Constants.Colors.textSecondary
        case .error:
            return Color.red
        }
    }

    private var buttonText: String {
        switch state {
        case .idle:
            return isEnabled ? "START TRANSLATOR" : disabledText
        case .recording:
            return "STOP TRANSLATOR"
        case .processing:
            return "TRANSLATING..."
        case .error(let message):
            return message
        }
    }

    private var iconName: String {
        switch state {
        case .recording:
            return "mic.fill"
        case .idle:
            return isEnabled ? "mic.fill" : "wifi"
        case .processing:
            return "waveform"
        case .error:
            return "exclamationmark.triangle.fill"
        }
    }
}
