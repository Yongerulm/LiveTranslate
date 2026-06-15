import SwiftUI

struct TranscriptCardView: View {
    let flag: String
    let title: String
    let text: String
    var placeholder = "Waiting for speech..."
    let isActive: Bool

    @State private var scrollOffset: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(flag)
                    .font(.title3)

                Text(title)
                    .font(.caption.bold())
                    .foregroundColor(Constants.Colors.textSecondary)
                    .tracking(1.2)

                Spacer()

                if isActive && text.isEmpty {
                    ProgressView()
                        .scaleEffect(0.7)
                        .tint(Constants.Colors.accent)
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    Text(text.isEmpty ? placeholder : text)
                        .font(.system(size: 20, weight: .medium, design: .default))
                        .foregroundColor(text.isEmpty ? Constants.Colors.textSecondary : Constants.Colors.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("bottom")
                }
                .onChange(of: text) {
                    withAnimation {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, minHeight: 156, alignment: .topLeading)
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: Constants.Layout.cardCornerRadius)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(Constants.Layout.cardCornerRadius)
    }
}
