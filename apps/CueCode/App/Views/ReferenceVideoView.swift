import AVFoundation
import Combine
import SwiftUI
import UIKit

/// A display-only video surface. All transport and audio belong to CueCode's
/// routed audio engine; there are no native controls that could unmute a stripe.
struct ReferenceVideoView: View {
    let player: AVPlayer
    @State private var presentationSize = CGSize.zero

    var body: some View {
        let aspect = presentationSize.width > 0 && presentationSize.height > 0
            ? presentationSize.width / presentationSize.height : 16.0 / 9.0
        VideoSurface(player: player)
            .aspectRatio(aspect, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .onReceive(player.publisher(for: \.currentItem).map { item -> AnyPublisher<CGSize, Never> in
                guard let item else { return Just(.zero).eraseToAnyPublisher() }
                return item.publisher(for: \.presentationSize, options: [.initial, .new]).eraseToAnyPublisher()
            }.switchToLatest().removeDuplicates().receive(on: RunLoop.main)) { presentationSize = $0 }
    }
}

private struct VideoSurface: UIViewRepresentable {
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
