import Foundation
import Observation
import OSLog
#if os(iOS)
import UserNotifications
#endif

@_silgen_name("journal_ocaml_set_unread_callbacks")
private func registerUnreadCallbacks(
  _ cutoff: @convention(c) () -> Int64,
  _ update: @convention(c) (UnsafePointer<CChar>?, Int32) -> Void)

@MainActor @Observable final class JournalTimelineUnread {
  static let shared = JournalTimelineUnread()

  private struct Snapshot: Decodable {
    let owner: String?
    let since: Int64
    let roots: Set<String>
  }

  private let key = "journal.timeline.lastExitMilliseconds"
  private var snapshot: Snapshot?
  private var active = false
  private var cutoff: Int64

  private init() {
    cutoff = Int64(UserDefaults.standard.integer(forKey: key))
  }

  func install() {
    registerUnreadCallbacks({
      MainActor.assumeIsolated { JournalTimelineUnread.shared.cutoff }
    }, { bytes, length in
      guard let bytes, length > 0 else { return }
      let data = Data(bytes: bytes, count: Int(length))
      MainActor.assumeIsolated { JournalTimelineUnread.shared.receive(data) }
    })
  }

  func contains(_ id: String?, owner: String?) -> Bool {
    guard let snapshot, snapshot.owner == owner, let id else { return false }
    return snapshot.roots.contains(id)
  }

  var badgeCount: Int { snapshot?.roots.count ?? 0 }

  func activate() {
    active = true
    #if os(iOS)
    if snapshot != nil { authorizeBadge() }
    writeBadge()
    #endif
  }

  func leave() {
    guard active else { return }
    active = false
    cutoff = Int64(Date.now.timeIntervalSince1970 * 1000)
    UserDefaults.standard.set(cutoff, forKey: key)
    clear()
  }

  func clear() {
    snapshot = nil
    #if os(iOS)
    writeBadge()
    #endif
  }

  private func receive(_ data: Data) {
    guard let next = try? JSONDecoder().decode(Snapshot.self, from: data),
          next.since == cutoff else { return }
    if next.owner == nil {
      clear()
      return
    }
    snapshot = next
    #if os(iOS)
    if active { authorizeBadge() }
    writeBadge()
    #endif
  }

  #if os(iOS)
  private let logger = Logger(subsystem: "com.logseq.journal", category: "timeline-badge")
  private var requested = false
  private var pending: Task<Void, Never>?

  private func authorizeBadge() {
    guard !requested else { return }
    requested = true
    Task {
      let center = UNUserNotificationCenter.current()
      guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
      do {
        if try await center.requestAuthorization(options: [.badge]) {
          await finishBadgeUpdate()
          writeBadge()
        }
      } catch {
        requested = false
        logger.error("Badge authorization failed: \(error.localizedDescription)")
      }
    }
  }

  private func writeBadge() {
    guard pending == nil else { return }
    pending = Task {
      let center = UNUserNotificationCenter.current()
      if await center.notificationSettings().badgeSetting == .enabled {
        var count: Int
        repeat {
          count = badgeCount
          do { try await center.setBadgeCount(count) }
          catch {
            logger.error("Badge update failed: \(error.localizedDescription)")
          }
        } while count != badgeCount
      }
      pending = nil
    }
  }

  func finishBadgeUpdate() async {
    await pending?.value
  }
  #endif
}
