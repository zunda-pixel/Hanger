import ArgumentParser
import HangerCore

@main
struct HangerdCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "hangerd",
    abstract: "The Hanger daemon. Owns this Mac's sessions, simulators and builds.",
    version: HangerVersion.current
  )

  func run() async throws {
    throw ValidationError("hangerd cannot serve requests yet.")
  }
}
