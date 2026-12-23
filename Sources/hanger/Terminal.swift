import ArgumentParser
import Darwin
import Dispatch
import Foundation
import HangerClient
import HangerCore

/// Connects the terminal `hanger` runs in to a session.
enum Terminal {
  static var size: TerminalSize? {
    var window = winsize()
    guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &window) == 0, window.ws_col > 0, window.ws_row > 0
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
  }

  private enum Outcome: Sendable {
    case detached
    case exited(code: Int32)
    case disconnected
  }

  static func attach(to id: UUID, client: DaemonClient) async throws {
    let attached = try await client.attach(to: id, size: size ?? .standard)
    defer { attached.detach() }

    var original = termios()
    tcgetattr(STDIN_FILENO, &original)
    var raw = original
    cfmakeraw(&raw)
    tcsetattr(STDIN_FILENO, TCSANOW, &raw)

    let result: Result<Outcome, any Error>
    do {
      result = .success(try await relay(attached))
    } catch {
      result = .failure(error)
    }

    write(resetSequence)
    tcsetattr(STDIN_FILENO, TCSADRAIN, &original)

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
              if !rest.isEmpty { try await attached.send(rest) }
              return .detached
            }
            try await attached.send(data)
          case .resized:
            if let size { try await attached.resize(size) }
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

  /// Ends when the terminal goes away.
  private static func localEvents() -> AsyncStream<LocalEvent> {
    AsyncStream { continuation in
      let queue = DispatchQueue(label: "hanger.terminal")
      let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: queue)
      input.setEventHandler {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count > 0 {
          continuation.yield(.input(Data(buffer[..<count])))
        } else if count == 0 || errno != EINTR {
          continuation.finish()
        }
      }
      let resize = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: queue)
      resize.setEventHandler { continuation.yield(.resized) }
      continuation.onTermination = { _ in
        input.cancel()
        resize.cancel()
      }
      input.activate()
      resize.activate()
    }
  }

  private static func write(_ data: Data) {
    data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let count = Darwin.write(STDOUT_FILENO, buffer.baseAddress! + offset, buffer.count - offset)
        if count > 0 {
          offset += count
        } else if errno == EAGAIN {
          var request = pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0)
          poll(&request, 1, -1)
        } else if errno != EINTR {
          return
        }
      }
    }
  }

  /// Undoes what a full-screen agent may have switched on, since it keeps running when we leave.
  private static let resetSequence = Data(
    [
      "\u{1B}[?1047l",  // Main screen, without moving the cursor if already there.
      "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l",  // Mouse reports.
      "\u{1B}[?1004l\u{1B}[?2004l\u{1B}[?1l\u{1B}>",  // Focus, bracketed paste, keypad modes.
      "\u{1B}[<u\u{1B}[>4m",  // Keyboard encodings.
      "\u{1B}[r\u{1B}[0m\u{1B}[?25h",  // Scroll region, colours, visible cursor.
    ].joined().utf8)
}
