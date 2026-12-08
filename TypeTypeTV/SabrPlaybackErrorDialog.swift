import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

struct SabrPlaybackErrorDialog: View {
    let unavailable: Bool
    let failure: String
    var youtubeURL: URL? = nil
    var connectionURL: URL? = nil
    var onStartOver: (() -> Void)? = nil
    let onRetry: () -> Void
    let onBack: () -> Void

    private enum Action: Hashable { case retry, startOver, back }
    @FocusState private var focusedAction: Action?

    var body: some View {
        VStack(spacing: 22) {
            Text(unavailable ? "player.videoUnavailable" : "player.sabrError")
                .font(.largeTitle)
            Text(failure)
                .multilineTextAlignment(.center)
            if let youtubeURL {
                HStack(alignment: .top, spacing: 40) {
                    TVPlaybackQRCode(url: youtubeURL, title: "player.qr.youtubeTitle",
                                     explanation: "player.qr.youtubeHelp")
                    if let connectionURL {
                        TVPlaybackQRCode(url: connectionURL, title: "player.qr.connectTitle",
                                         explanation: "player.qr.connectHelp")
                    }
                }
            }
            HStack(spacing: 28) {
                Button("common.retry", action: onRetry)
                    .buttonStyle(.borderedProminent)
                    .focused($focusedAction, equals: .retry)
                if let onStartOver {
                    Button("player.startOver", action: onStartOver)
                        .buttonStyle(.bordered)
                        .focused($focusedAction, equals: .startOver)
                }
                Button("common.back", action: onBack)
                    .buttonStyle(.bordered)
                    .focused($focusedAction, equals: .back)
            }
            .focusSection()
            .defaultFocus($focusedAction, .retry, priority: .userInitiated)
        }
        .padding(50)
        .frame(maxWidth: 1400)
        .background(.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 20))
    }
}

/// A QR is generated locally only while an error is visible. No HTTP request,
/// timer, focusable image or credentials are involved.
private struct TVPlaybackQRCode: View {
    let url: URL
    let title: LocalizedStringKey
    let explanation: LocalizedStringKey
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 12) {
            Text(title).font(.headline)
            if let image {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 180, height: 180)
                    .padding(12)
                    .background(.white, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }
            Text(explanation)
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 490)
        .task(id: url) {
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(url.absoluteString.utf8)
            filter.correctionLevel = "M"
            guard let output = filter.outputImage else { return }
            let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
            guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return }
            image = UIImage(cgImage: cg)
        }
    }
}
