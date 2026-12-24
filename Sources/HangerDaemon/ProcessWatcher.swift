import Darwin
import Dispatch

enum ProcessWatcher {
  static func watch(
    _ id: Int32,
    onExit: @escaping @Sendable () -> Void
  ) -> (any DispatchSourceProcess)? {
    guard isRunning(id) else { return nil }
    let source = DispatchSource.makeProcessSource(
      identifier: id, eventMask: .exit, queue: .global())
    source.setEventHandler(handler: onExit)
    source.activate()
    return source
  }

  private static func isRunning(_ id: Int32) -> Bool {
    id > 0 && (kill(id, 0) == 0 || errno == EPERM)
  }
}
