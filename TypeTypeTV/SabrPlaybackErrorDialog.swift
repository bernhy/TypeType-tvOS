import SwiftUI

struct SabrPlaybackErrorDialog: View {
    let unavailable: Bool
    let failure: String
    let onRetry: () -> Void
    let onBack: () -> Void

    private enum Action: Hashable { case retry, back }
    @FocusState private var focusedAction: Action?

    var body: some View {
        VStack(spacing: 22) {
            Text(unavailable ? "player.videoUnavailable" : "player.sabrError")
                .font(.largeTitle)
            Text(failure)
                .multilineTextAlignment(.center)
            HStack(spacing: 28) {
                Button("common.retry", action: onRetry)
                    .buttonStyle(.borderedProminent)
                    .focused($focusedAction, equals: .retry)
                Button("common.back", action: onBack)
                    .buttonStyle(.bordered)
                    .focused($focusedAction, equals: .back)
            }
            .focusSection()
            // Prefer Retry on entry, without a Task.yield() focus correction
            // after the UIKit player remote surface is removed.
            .defaultFocus($focusedAction, .retry, priority: .userInitiated)
        }
        .padding(50)
        .background(.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 20))
    }
}
