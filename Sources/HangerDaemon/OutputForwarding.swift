import Foundation
import Subprocess

extension Execution where Output == SequenceOutput, Error == SequenceOutput {
  func forwardOutput(
    stoppingWith teardown: [TeardownStep],
    after prepare: @escaping @Sendable () async throws -> Void = {},
    toStandardOutput: @escaping @Sendable (Data) async throws -> Void,
    toStandardError: @escaping @Sendable (Data) async throws -> Void
  ) async throws {
    let (isDone, done) = AsyncStream.makeStream(of: Void.self)
    try await withThrowingTaskGroup { group in
      group.addTask {
        try await prepare()
        async let output: Void = standardOutput.forward(to: toStandardOutput)
        async let error: Void = standardError.forward(to: toStandardError)
        _ = try await (output, error)
        done.finish()
      }
      group.addTask {
        for await _ in isDone {}
        guard Task.isCancelled else { return }
        await self.teardown(using: teardown)
        try? send(signal: .kill, toProcessGroup: true)
      }
      defer { group.cancelAll() }
      while try await group.next() != nil {}
    }
  }
}

extension SubprocessOutputSequence {
  fileprivate func forward(to receive: @Sendable (Data) async throws -> Void) async throws {
    for try await buffer in self { try await receive(Data(buffer: buffer)) }
  }
}

extension URL {
  private static let chunkLength = 1024 * 1024

  func forEachChunk(_ body: (Data) async throws -> Void) async throws {
    let file = try FileHandle(forReadingFrom: self)
    defer { try? file.close() }
    while let data = try file.read(upToCount: Self.chunkLength), !data.isEmpty {
      try await body(data)
    }
  }
}
