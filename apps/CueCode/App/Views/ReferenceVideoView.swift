import AVFoundation
import SwiftUI
import UIKit

/// A display-only video surface. All transport and audio belong to CueCode's
/// routed audio engine; there are no native controls that could unmute a stripe.
struct ReferenceVideoView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerSurface {
        let view = PlayerSurface()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: PlayerSurface, context: Context) {
        view.playerLayer.player = player
    }

    final class PlayerSurface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
