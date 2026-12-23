import Darwin
import Foundation
import HangerCore
import Synchronization

struct POSIXFailure: Error, CustomStringConvertible {
  let operation: String
  let code: Int32

  var description: String { "\(operation): \(unsafe String(cString: strerror(code)))" }
}

final class PTYProcess: Sendable {
  enum Event: Sendable, Equatable {
    case output(Data)
    case exited(code: Int32)
  }

  let processID: pid_t
  let events: AsyncStream<Event>

  private static let maximumPendingInput = 1024 * 1024

  private let master: Int32
  private let hasExited = Mutex(false)
  private let isClosed = Mutex(false)
  private let pendingInput = Mutex(0)
  private let writeQueue = DispatchQueue(label: "hanger.pty.write")

  init(
    executable: String,
    arguments: [String],
    environment: [String: String],
    workingDirectory: String,
    size: TerminalSize
  ) throws {
    let (master, slave, slavePath) = try Self.openTerminal(size: size)
    defer { close(slave) }
    do {
      processID = try Self.spawn(
        executable: executable, arguments: arguments, environment: environment,
        workingDirectory: workingDirectory, terminal: slavePath)
    } catch {
      close(master)
      throw error
    }
    self.master = master

    let (events, continuation) = AsyncStream.makeStream(of: Event.self)
    self.events = events
    watch(continuation)
  }

  func waitUntilWritable() async throws {
    while pendingInput.withLock({ $0 }) > Self.maximumPendingInput {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func write(_ data: Data) {
    pendingInput.withLock { $0 += data.count }
    writeQueue.async { [self] in
      defer { pendingInput.withLock { $0 -= data.count } }
      guard !isClosed.withLock({ $0 }) else { return }
      unsafe data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
          let count = unsafe Darwin.write(master, buffer.baseAddress! + offset, buffer.count - offset)
          if count > 0 {
            offset += count
          } else if errno != EINTR {
            return
          }
        }
      }
    }
  }

  func resize(_ size: TerminalSize) {
    isClosed.withLock { closed in
      guard !closed else { return }
      var window = winsize(ws_row: size.rows, ws_col: size.columns, ws_xpixel: 0, ws_ypixel: 0)
      _ = unsafe ioctl(master, TIOCSWINSZ, &window)
    }
  }

  func signal(_ signal: Int32) {
    hasExited.withLock { exited in
      if !exited { killpg(processID, signal) }
    }
  }

  private func watch(_ continuation: AsyncStream<Event>.Continuation) {
    let master = master
    let readQueue = DispatchQueue(label: "hanger.pty.read")
    let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: readQueue)
    source.setEventHandler {
      if let data = Self.read(master) {
        continuation.yield(.output(data))
      } else {
        source.cancel()
      }
    }
    let watching = DispatchGroup()
    watching.enter()
    source.setCancelHandler { watching.leave() }
    source.activate()

    let thread = Thread { [self] in
      let code = waitForExit()
      readQueue.async { [self] in
        while Self.isReadable(master), let data = Self.read(master) {
          continuation.yield(.output(data))
        }
        source.cancel()
        continuation.yield(.exited(code: code))
        continuation.finish()
        watching.notify(queue: writeQueue) { [self] in
          isClosed.withLock { closed in
            closed = true
            close(master)
          }
        }
      }
    }
    thread.name = "hanger.pty.wait"
    thread.start()
  }

  private func waitForExit() -> Int32 {
    var info = unsafe siginfo_t()
    while unsafe waitid(P_PID, id_t(processID), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
    return hasExited.withLock { exited in
      exited = true
      var status: Int32 = 0
      while unsafe waitpid(processID, &status, 0) == -1, errno == EINTR {}
      let signal = status & 0x7f
      return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
  }

  private static func read(_ descriptor: Int32) -> Data? {
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let count = unsafe Darwin.read(descriptor, &buffer, buffer.count)
      if count > 0 { return Data(buffer[..<count]) }
      if count == 0 || errno != EINTR { return nil }
    }
  }

  private static func isReadable(_ descriptor: Int32) -> Bool {
    var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    return unsafe poll(&request, 1, 0) > 0 && request.revents & Int16(POLLIN) != 0
  }

  private static func openTerminal(
    size: TerminalSize
  ) throws -> (master: Int32, slave: Int32, path: String) {
    let master = posix_openpt(O_RDWR | O_NOCTTY)
    guard master >= 0 else { throw POSIXFailure(operation: "posix_openpt", code: errno) }
    var name = [CChar](repeating: 0, count: 128)
    guard fcntl(master, F_SETFD, FD_CLOEXEC) == 0, grantpt(master) == 0, unlockpt(master) == 0,
      unsafe ptsname_r(master, &name, name.count) == 0
    else {
      let code = errno
      close(master)
      throw POSIXFailure(operation: "pseudo-terminal setup", code: code)
    }
    let path = String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    let slave = unsafe open(path, O_RDWR | O_NOCTTY | O_CLOEXEC)
    guard slave >= 0 else {
      let code = errno
      close(master)
      throw POSIXFailure(operation: "open \(path)", code: code)
    }
    var window = winsize(ws_row: size.rows, ws_col: size.columns, ws_xpixel: 0, ws_ypixel: 0)
    _ = unsafe ioctl(slave, TIOCSWINSZ, &window)
    return (master, slave, path)
  }

  private static func spawn(
    executable: String,
    arguments: [String],
    environment: [String: String],
    workingDirectory: String,
    terminal: String
  ) throws -> pid_t {
    var attributes: posix_spawnattr_t?
    unsafe posix_spawnattr_init(&attributes)
    defer { unsafe posix_spawnattr_destroy(&attributes) }
    var allSignals = sigset_t()
    unsafe sigfillset(&allSignals)
    var noSignals = sigset_t()
    unsafe sigemptyset(&noSignals)
    unsafe posix_spawnattr_setsigdefault(&attributes, &allSignals)
    unsafe posix_spawnattr_setsigmask(&attributes, &noSignals)
    unsafe posix_spawnattr_setflags(
      &attributes,
      Int16(
        POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF
          | POSIX_SPAWN_SETSIGMASK))

    var actions: posix_spawn_file_actions_t?
    unsafe posix_spawn_file_actions_init(&actions)
    defer { unsafe posix_spawn_file_actions_destroy(&actions) }
    unsafe posix_spawn_file_actions_addopen(&actions, 0, terminal, O_RDWR, 0)
    unsafe posix_spawn_file_actions_adddup2(&actions, 0, 1)
    unsafe posix_spawn_file_actions_adddup2(&actions, 0, 2)
    unsafe posix_spawn_file_actions_addchdir(&actions, workingDirectory)

    var argv = unsafe ([executable] + arguments).map { unsafe strdup($0) } + [nil]
    var envp = unsafe environment.map { unsafe strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
      unsafe argv.forEach { unsafe free($0) }
      unsafe envp.forEach { unsafe free($0) }
    }
    var processID: pid_t = 0
    let code = unsafe posix_spawn(&processID, executable, &actions, &attributes, &argv, &envp)
    guard code == 0 else { throw POSIXFailure(operation: "start \(executable)", code: code) }
    return processID
  }
}
