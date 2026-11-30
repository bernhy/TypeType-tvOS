import Foundation
import SwiftUI
import UIKit
import AVFoundation

private final class SampleBufferView: UIView {
    var displayLayer: AVSampleBufferDisplayLayer? {
        didSet {
            oldValue?.removeFromSuperlayer()
            if let displayLayer { layer.addSublayer(displayLayer) }
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        displayLayer?.frame = bounds
    }
}

struct SabrVideoSurface: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> UIView {
        #if DEBUG
        // Rare, useful diagnostic: a second attachment during a seek could
        // explain a black flash even though the sample renderer flush
        // requests removingDisplayedImage: false.
        NSLog("TypeType SABR SURFACE makeUIView (display-layer attachment)")
        #endif
        let view = SampleBufferView()
        view.backgroundColor = .black
        view.displayLayer = displayLayer
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// tvOS-native modal error controls. The fullscreen SiriRemotePlayerInput is
/// removed while this is visible, so its focusable UIKit view cannot swallow
/// left/right/select presses intended for Retry and Back.
