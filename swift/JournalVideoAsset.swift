import AVFoundation
import LUIAppleBackend
import SwiftUI

#if os(iOS)
import AVKit
import Combine
import UIKit
#endif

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
}

#if os(iOS)
extension JournalImagePreview {
  final class VideoPage: Page {
    private let controller = AVPlayerViewController()
    private let progress = UIActivityIndicatorView(style: .large)
    private var loading: Task<Void, Never>?
    private var failureObservation: AnyCancellable?
    private var failed = false

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .black
      embed(controller)
      progress.color = .white
      progress.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(progress)
      NSLayoutConstraint.activate([
        progress.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        progress.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      ])
    }

    func setPlaying(_ playing: Bool) {
      guard playing else {
        loading?.cancel()
        loading = nil
        controller.player?.pause()
        return
      }
      if let player = controller.player {
        player.play()
        return
      }
      guard !failed, loading == nil else { return }
      loadViewIfNeeded()
      progress.startAnimating()
      loading = Task { [weak self, url] in
        let asset = AVURLAsset(url: url)
        let playable = (try? await asset.load(.isPlayable)) == true
        guard !Task.isCancelled, let self else { return }
        self.loading = nil
        self.progress.stopAnimating()
        if playable {
          self.play(asset)
        } else {
          self.showFailure()
        }
      }
    }

    private func play(_ asset: AVURLAsset) {
      let item = AVPlayerItem(asset: asset)
      let failedStatus = item.publisher(for: \.status).filter { $0 == .failed }.map { _ in () }
      let failedToFinish = NotificationCenter.default.publisher(
        for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item
      ).map { _ in () }
      failureObservation = failedStatus.merge(with: failedToFinish)
        .first()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.showFailure() }
      let player = AVPlayer(playerItem: item)
      controller.player = player
      player.play()
    }

    private func showFailure() {
      guard !failed else { return }
      failed = true
      failureObservation?.cancel()
      failureObservation = nil
      controller.player?.pause()
      controller.player = nil
      controller.willMove(toParent: nil)
      controller.view.removeFromSuperview()
      controller.removeFromParent()
      // Keep the failure inside the pager so its gestures and share action
      // remain available even when AVKit cannot open the file.
      let chinese = Locale.current.language.languageCode?.identifier == "zh"
      var configuration = UIContentUnavailableConfiguration.empty()
      configuration.image = UIImage(systemName: "video.slash")
      configuration.text = chinese ? "无法播放视频" : "Unable to Play Video"
      configuration.imageProperties.tintColor = .white
      configuration.textProperties.color = .white
      contentUnavailableConfiguration = configuration
    }

    private func embed(_ child: UIViewController) {
      addChild(child)
      child.view.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(child.view)
      NSLayoutConstraint.activate([
        child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        child.view.topAnchor.constraint(equalTo: view.topAnchor),
        child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      ])
      child.didMove(toParent: self)
    }
  }
}
#endif
