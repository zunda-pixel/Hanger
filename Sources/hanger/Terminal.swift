import ArgumentParser
import Darwin
import Dispatch
import Foundation
import HangerClient
import HangerCore

enum Terminal {
  static var size: TerminalSize? {
    var window = winsize()
    guard unsafe ioctl(STDOUT_FILENO, TIOCGWINSZ, &window) == 0, window.ws_col > 0,
      window.ws_row > 0
    else { return nil }
    return TerminalSize(columns: window.ws_col, rows: window.ws_row)
  }

  static func requireInteractive() throws {
    guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
      throw ValidationError("This needs a terminal.")
    }
  }

  private enum LocalEvent: Sendable {
    case input(Data)
    case resized
    case terminated(signal: Int32)
  }

  private enum Outcome: Sendable {
    case detached
    case exited(code: Int32)
    case disconnected
    case terminated(signal: Int32)
  }

  static func attach(
    to id: UUID,
    client: DaemonClient
  ) async throws {
    let attached = try await client.attach(to: id, size: size ?? .standard)
    defer { attached.detach() }

    var original = termios()
    unsafe tcgetattr(STDIN_FILENO, &original)
    var raw = original
    unsafe cfmakeraw(&raw)
    unsafe tcsetattr(STDIN_FILENO, TCSANOW, &raw)

    let result: Result<Outcome, any Error>
    do {
      result = .success(try await relay(attached))
    } catch {
      result = .failure(error)
    }

    write(resetSequence)
    let isTerminated = if case .success(.terminated) = result { true } else { false }
    unsafe tcsetattr(STDIN_FILENO, isTerminated ? TCSANOW : TCSADRAIN, &original)

    let shortID = SessionTable.shortID(attached.session)
    switch try result.get() {
    case .detached:
      print("\n[detached from \(shortID). Return with: hanger session attach \(shortID)]")
    case .exited(let code):
      print("\n[\(shortID) exited (\(code))]")
      if code != 0 { throw ExitCode(code) }
    case .disconnected:
      print("\n[lost the connection to hangerd]")
      throw ExitCode.failure
    case .terminated(let signal):
      throw ExitCode(128 + signal)
    }
  }

  private static func relay(_ attached: AttachedSession) async throws -> Outcome {
    let events = localEvents()
    return try await withThrowingTaskGroup(of: Outcome.self) { group in
      group.addTask {
        for await event in events {
          switch event {
          case .input(let data):
            if let rest = DetachKey.inputBeforeDetach(in: data) {
              if !rest.isEmpty { try? await attached.send(rest) }
              return .detached
            }
            try? await attached.send(data)
          case .resized:
            if let size { try? await attached.resize(size) }
          case .terminated(let signal):
            return .terminated(signal: signal)
          }
        }
        return .detached
      }
      group.addTask {
        while let event = try await attached.nextEvent() {
          switch event {
          case .output(let data): write(data)
          case .exited(let code): return .exited(code: code)
          }
        }
        return .disconnected
      }
      defer { group.cancelAll() }
      return try await group.next() ?? .disconnected
    }
  }

  private static func localEvents() -> AsyncStream<LocalEvent> {
    AsyncStream { continuation in
      let queue = DispatchQueue(label: "hanger.terminal")
      let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: queue)
      input.setEventHandler {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let count = unsafe read(STDIN_FILENO, &buffer, buffer.count)
        if count > 0 {
          continuation.yield(.input(Data(buffer[..<count])))
        } else if count == 0 || errno != EINTR {
          continuation.finish()
        }
      }
      let resize = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: queue)
      resize.setEventHandler { continuation.yield(.resized) }
      let terminations = [SIGTERM, SIGHUP, SIGINT].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        source.setEventHandler { continuation.yield(.terminated(signal: number)) }
        return source
      }
      continuation.onTermination = { _ in
        input.cancel()
        resize.cancel()
        terminations.forEach { $0.cancel() }
      }
      input.activate()
      resize.activate()
      terminations.forEach { $0.activate() }
    }
  }

  private static func write(_ data: Data) {
    unsafe data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let count = unsafe Darwin.write(
          STDOUT_FILENO, buffer.baseAddress! + offset, buffer.count - offset)
        if count > 0 {
          offset += count
        } else if errno == EAGAIN {
          var request = pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0)
          unsafe poll(&request, 1, -1)
        } else if errno != EINTR {
          return
        }
      }
    }
  }

  private static let resetSequence = Data(
    [
      "\u{1B}[?1047l",
      "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l",
      "\u{1B}[?1004l\u{1B}[?2004l\u{1B}[?1l\u{1B}>",
      "\u{1B}[<u\u{1B}[>4m",
      "\u{1B}[r\u{1B}[0m\u{1B}[?25h",
    ].joined().utf8)
}
