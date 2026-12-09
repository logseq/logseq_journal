import AVKit
import SwiftUI

@MainActor enum JournalFeatureDemos {
  private struct Demo: Identifiable {
    let id: String
    let title: String
    let summary: String
    let symbol: String
    let tint: Color

    var url: URL? {
      Bundle.main.url(forResource: id, withExtension: "mp4", subdirectory: "FeatureDemos")
    }
  }

  private static let demos = [
    Demo(id: "fast-switch-graphs", title: "Fast switch graphs",
         summary: "On iPhone, swipe right to switch between resident graphs.",
         symbol: "arrow.left.arrow.right", tint: .blue),
    Demo(id: "toggle-detail-mode", title: "Toggle Detail mode",
         summary: "On iPhone, swipe left to show or hide Timeline details.",
         symbol: "list.bullet.rectangle", tint: .purple),
    Demo(id: "timeline-filters", title: "Timeline filters",
         summary: "Save filters and switch between them from Timeline.",
         symbol: "line.3.horizontal.decrease", tint: .teal),
    Demo(id: "use-bots", title: "Use bots",
         summary: "Choose a bot in Capture; run the listener and sync from the CLI.",
         symbol: "desktopcomputer", tint: .green),
  ]

  struct Presenter: View {
    let isPresented: Bool
    let close: () -> Void

    private var presentation: Binding<Bool> {
      Binding(get: { isPresented }, set: { if !$0 { close() } })
    }

    var body: some View {
      let anchor = Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
      #if os(iOS)
      anchor.fullScreenCover(isPresented: presentation) { catalog }
      #else
      anchor.sheet(isPresented: presentation) {
        catalog.frame(minWidth: 420, idealWidth: 480, minHeight: 400, idealHeight: 560)
      }
      #endif
    }

    private var catalog: some View {
      NavigationStack {
        List(demos) { demo in
          NavigationLink {
            Playback(demo: demo)
          } label: {
            DemoRow(demo: demo)
          }
          .accessibilityIdentifier("journal-demo-\(demo.id)")
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .navigationTitle("Feature Demos")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            JournalSheetDismissButton(label: "Done", action: close)
              .accessibilityIdentifier("journal-feature-demos-close")
          }
        }
      }
    }
  }

  private struct DemoRow: View {
    let demo: Demo

    var body: some View {
      HStack(spacing: 12) {
        Image(systemName: demo.symbol)
          .font(.system(size: 22, weight: .medium))
          .foregroundStyle(demo.tint)
          .frame(width: 68, height: 54)
          .background(demo.tint.opacity(0.14), in: .rect(cornerRadius: 10))
          .overlay(alignment: .bottomTrailing) {
            Image(systemName: "play.circle.fill")
              .font(.system(size: 15))
              .foregroundStyle(demo.tint)
              .padding(4)
          }
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) {
          Text(demo.title).font(.headline)
          Text(demo.summary).font(.subheadline).foregroundStyle(.secondary)
        }
      }
      .padding(.vertical, 6)
    }
  }

  private struct Playback: View {
    let demo: Demo
    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
      Group {
        if failed {
          ContentUnavailableView("Unable to play video", systemImage: "video.slash")
        } else if let player, let item = player.currentItem {
          VideoPlayer(player: player)
            .aspectRatio(720.0 / 1684.0, contentMode: .fit)
            .accessibilityIdentifier("journal-demo-player")
            .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
              if status == .failed { showFailure() }
            }
            .onReceive(NotificationCenter.default.publisher(
              for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item
            ).receive(on: DispatchQueue.main)) { _ in showFailure() }
        } else {
          ProgressView().accessibilityLabel("Loading video")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .navigationTitle(demo.title)
      #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
      #endif
      .task {
        guard player == nil, !failed else { return }
        guard let url = demo.url else { showFailure(); return }
        let asset = AVURLAsset(url: url)
        let playable = (try? await asset.load(.isPlayable)) == true
        guard !Task.isCancelled else { return }
        guard playable else { showFailure(); return }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        self.player = player
        player.play()
      }
      .onDisappear {
        player?.pause()
        player = nil
      }
    }

    private func showFailure() {
      failed = true
      player?.pause()
      player = nil
    }
  }
}
