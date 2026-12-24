public import Foundation
import Subprocess
import System

public enum DirectoryArchive {
  private static let messageLimit = 1024 * 1024

  public static func pack(
    _ directory: URL,
    into file: URL
  ) async throws {
    try await tar(
      "-cf", file.path(percentEncoded: false),
      "-C", directory.deletingLastPathComponent().path(percentEncoded: false),
      "--", directory.lastPathComponent)
  }

  public static func unpack(
    _ file: URL,
    to destination: URL
  ) async throws {
    let scratch = destination.deletingLastPathComponent().appending(
      path: ".hanger-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    try await tar(
      "-xf", file.path(percentEncoded: false), "-C", scratch.path(percentEncoded: false))
    let contents = try FileManager.default.contentsOfDirectory(
      at: scratch, includingPropertiesForKeys: nil)
    guard contents.count == 1 else {
      throw GitError(description: "The archive does not hold exactly one directory.")
    }
    try FileManager.default.moveItem(at: contents[0], to: destination)
  }

  private static func tar(_ arguments: String...) async throws {
    let result = try await run(
      .path("/usr/bin/tar"), arguments: Arguments(arguments),
      output: .discarded, error: .string(limit: messageLimit))
    guard result.terminationStatus.isSuccess else {
      let message = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
      throw GitError(description: "tar failed: \(message)")
    }
  }
}
