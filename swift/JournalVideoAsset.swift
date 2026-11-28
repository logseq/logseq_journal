import AVFoundation
import AVKit
import Combine
import LUIAppleBackend
import SwiftUI

@MainActor enum JournalVideoAsset {
  private struct ThumbnailProperties: Decodable {
    let path: String
    let width: CGFloat
    let height: CGFloat
    let accessibility_id: String
  }

  struct Thumbnail: View {
    let context: LUIAppleExtensionViewContext

    var body: some View {
      if let properties = JournalExtensions.decode(ThumbnailProperties.self, context: context) {
        Button {
          JournalExtensions.emit(context: context, payload: Data("play".utf8))
        } label: {
          Cover(properties: properties)
            .id(properties.path)
        }
        .buttonStyle(.plain)
        .disabled(!context.isUserInteractionEnabled)
        .accessibilityLabel("Play video")
        .accessibilityIdentifier(properties.accessibility_id)
      }
    }
  }

  private struct Cover: View {
    let properties: ThumbnailProperties
    @State private var image: CGImage?
    @State private var generator: AVAssetImageGenerator?

    var body: some View {
      ZStack {
        Color(white: 0.18)
        if let image {
          Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFill()
        }
      }
      .frame(width: properties.width, height: properties.height)
      .clipped()
      .overlay {
        Image(systemName: "play.fill")
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 36, height: 36)
          .background(.black.opacity(0.68), in: Circle())
      }
      .clipShape(.rect(cornerRadius: 10))
      .contentShape(.rect(cornerRadius: 10))
      .task {
        guard image == nil, !Task.isCancelled else { return }
        let url = URL(fileURLWithPath: properties.path)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 576, height: 576)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        self.generator = generator
        let frame: CGImage? = await withCheckedContinuation { continuation in
          generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
            continuation.resume(returning: image)
          }
        }
        guard !Task.isCancelled else { return }
        self.generator = nil
        image = frame
      }
      .onDisappear {
        generator?.cancelAllCGImageGeneration()
        generator = nil
      }
    }
  }

  struct Player<Fallback: View>: View {
    let url: URL
    let onClose: () -> Void
    @ViewBuilder let fallback: () -> Fallback
    @State private var player: AVPlayer?
    @State private var failureObservation: AnyCancellable?
    @State private var failed = false

    var body: some View {
      Group {
        if failed {
          fallback()
        } else {
          VStack(spacing: 0) {
            HStack {
              Spacer()
              Button(action: onClose) {
                Image(systemName: "xmark")
                  .font(.system(size: 17, weight: .semibold))
                  .frame(width: 44, height: 44)
                  .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .accessibilityLabel("Close")
              .accessibilityIdentifier("journal-video-close")
            }
            .padding(.horizontal, 12)

            ZStack {
              Color.black
              if let player {
                VideoPlayer(player: player)
              } else {
                ProgressView().tint(.white)
              }
            }
          }
          .foregroundStyle(.white)
          .background(.black)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .task {
        guard player == nil, !failed else { return }
        let asset = AVURLAsset(url: url)
        let playable = (try? await asset.load(.isPlayable)) == true
        guard !Task.isCancelled else { return }
        guard playable else { failed = true; return }
        let item = AVPlayerItem(asset: asset)
        let failedStatus = item.publisher(for: \.status).filter { $0 == .failed }.map { _ in () }
        let failedToFinish = NotificationCenter.default.publisher(
          for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item
        ).map { _ in () }
        failureObservation = failedStatus.merge(with: failedToFinish)
          .first()
          .receive(on: DispatchQueue.main)
          .sink { _ in
            self.player?.pause()
            failed = true
          }
        let player = AVPlayer(playerItem: item)
        self.player = player
        player.play()
      }
      .onDisappear {
        failureObservation?.cancel()
        failureObservation = nil
        player?.pause()
        player = nil
      }
    }
  }
}
