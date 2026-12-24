import Darwin
import Dispatch
import Synchronization

final class Interruption: Sendable {
  static let exitCodeBase: Int32 = 128
  private static let gracePeriod: DispatchTimeInterval = .seconds(2)

  private let received = Mutex<Int32?>(nil)
  private let sources: Mutex<[any DispatchSourceSignal]> = Mutex([])

  var signal: Int32? { received.withLock { $0 } }

  init(onSignal: @escaping @Sendable () -> Void) {
    for number in [SIGINT, SIGTERM, SIGHUP] {
      Darwin.signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler { [weak self] in
        self?.received.withLock { $0 = $0 ?? number }
        onSignal()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.gracePeriod) {
          _exit(Self.exitCodeBase + number)
        }
      }
      source.resume()
      sources.withLock { $0.append(source) }
    }
  }
}
