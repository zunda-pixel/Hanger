public import Foundation
import Subprocess
import System

public struct GitError: Error, CustomStringConvertible {
  public let description: String

  public init(description: String) {
    self.description = description
  }
}

public struct Git: Sendable {
  private static let outputLimit = 256 * 1024 * 1024
  private static let toolDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

  public let directory: URL
  private let environment: [String: String]

  public init(
    directory: URL,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) {
    self.directory = directory
    var environment = environment.filter { !$0.key.hasPrefix("GIT_") }
    let path = environment["PATH"] ?? "/usr/bin:/bin"
    environment["PATH"] = ([path] + Self.toolDirectories).joined(separator: ":")
    environment["LC_ALL"] = "C"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    self.environment = environment
  }

  private init(
    directory: URL,
    exactEnvironment: [String: String]
  ) {
    self.directory = directory
    environment = exactEnvironment
  }

  public func at(_ directory: URL) -> Git {
    Git(directory: directory, exactEnvironment: environment)
  }

  public func setting(_ variables: [String: String]) -> Git {
    Git(directory: directory, exactEnvironment: environment.merging(variables) { $1 })
  }

  @discardableResult
  public func callAsFunction(
    _ arguments: String...,
    input: String = ""
  ) async throws -> String {
    try await run(arguments, input: input)
  }

  public func succeeds(_ arguments: String...) async throws -> Bool {
    try await output(of: arguments, input: "").isSuccess
  }

  @discardableResult
  public func run(
    _ arguments: [String],
    input: String = ""
  ) async throws -> String {
    let result = try await output(of: arguments, input: input)
    guard result.isSuccess else {
      let message = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
      throw GitError(description: "git \(arguments.first ?? "") failed: \(message)")
    }
    var output = result.output
    if output.hasSuffix("\n") { output.removeLast() }
    return output
  }

  private func output(
    of arguments: [String],
    input: String
  ) async throws -> (isSuccess: Bool, output: String, error: String) {
    let variables = environment.map { (Environment.Key(stringLiteral: $0.key), $0.value) }
    let result = try await Subprocess.run(
      .path("/usr/bin/git"),
      arguments: Arguments(arguments),
      environment: .custom(Dictionary(uniqueKeysWithValues: variables)),
      workingDirectory: FilePath(directory.path(percentEncoded: false)),
      input: .string(input),
      output: .string(limit: Self.outputLimit),
      error: .string(limit: Self.outputLimit))
    return (result.terminationStatus.isSuccess, result.standardOutput, result.standardError)
  }
}
