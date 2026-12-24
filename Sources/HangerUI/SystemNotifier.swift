import Foundation
import UserNotifications
import os

protocol NoticeCenter: Sendable {
  func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
  func add(_ request: UNNotificationRequest) async throws
  func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: NoticeCenter {}

final class SystemNotifier: NSObject, SessionNotifier {
  private nonisolated static let sessionKey = "session"
  private nonisolated static let hostKey = "host"

  private let center: any NoticeCenter
  private let logger = Logger(subsystem: "io.github.zunda-pixel.Hanger", category: "notifications")
  private let onOpen: @MainActor (SidebarRow.ID) -> Void

  private var authorization: Task<Void, Never>?
  private var posting: [String: Task<Void, Never>] = [:]

  init(
    center: any NoticeCenter,
    onOpen: @escaping @MainActor (SidebarRow.ID) -> Void
  ) {
    self.center = center
    self.onOpen = onOpen
    super.init()
  }

  convenience init(onOpen: @escaping @MainActor (SidebarRow.ID) -> Void) {
    let center = UNUserNotificationCenter.current()
    self.init(center: center, onOpen: onOpen)
    center.delegate = self
  }

  func prepare() {
    guard authorization == nil else { return }
    authorization = Task { [center, logger] in
      do {
        _ = try await center.requestAuthorization(options: [.alert, .sound])
      } catch {
        logger.error(
          "Notifications are unavailable: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  func post(_ notice: SessionNotice) {
    guard case .session(let id, let host) = notice.row else { return }
    prepare()
    let identifier = Self.identifier(of: notice.row)
    let content = UNMutableNotificationContent()
    content.title = notice.title
    content.body = notice.body
    content.sound = .default
    content.userInfo = [Self.sessionKey: id.uuidString, Self.hostKey: host]
    let request = UNNotificationRequest(
      identifier: identifier, content: content, trigger: nil)
    posting[identifier]?.cancel()
    posting[identifier] = Task { [authorization, center, logger] in
      await authorization?.value
      guard !Task.isCancelled else { return }
      do {
        try await center.add(request)
      } catch {
        logger.error(
          "A notification was not shown: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  func withdraw(_ row: SidebarRow.ID) {
    let identifier = Self.identifier(of: row)
    posting.removeValue(forKey: identifier)?.cancel()
    center.removeDeliveredNotifications(withIdentifiers: [identifier])
  }

  private static func identifier(of row: SidebarRow.ID) -> String {
    switch row {
    case .host(let host): host
    case .session(let id, let host): "\(host)/\(id.uuidString)"
    }
  }

  nonisolated static func row(from information: [AnyHashable: Any]) -> SidebarRow.ID? {
    guard let id = (information[sessionKey] as? String).flatMap(UUID.init(uuidString:)),
      let host = information[hostKey] as? String
    else { return nil }
    return .session(id, host: host)
  }
}

extension SystemNotifier: UNUserNotificationCenterDelegate {
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list, .sound]
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse
  ) async {
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
      let row = Self.row(from: response.notification.request.content.userInfo)
    else { return }
    await onOpen(row)
  }
}
