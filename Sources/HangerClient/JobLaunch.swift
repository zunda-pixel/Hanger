import Darwin
import Foundation
public import HangerCore

public struct LaunchError: Error, CustomStringConvertible {
  public let description: String
}

extension DaemonClient {
  public func startJob(
    _ job: Job,
    onWait: @escaping @Sendable () -> Void
  ) async throws {
    let notice = Task {
      try await Task.sleep(for: .seconds(1))
      onWait()
    }
    defer { notice.cancel() }
    try await startJob(job)
  }
}

public enum ProcessImage {
  public static func replace(
    with executable: String,
    arguments: [String],
    environment: [String: String] = [:]
  ) -> LaunchError {
    for (name, value) in environment { unsafe setenv(name, value, 1) }
    var signals = sigset_t()
    unsafe sigemptyset(&signals)
    unsafe pthread_sigmask(SIG_SETMASK, &signals, nil)
    var argv = unsafe ([executable] + arguments).map { unsafe strdup($0) } + [nil]
    unsafe execvp(executable, &argv)
    let reason = unsafe String(cString: strerror(errno))
    return LaunchError(description: "Cannot run \(executable): \(reason)")
  }
}
