import HangerCore

enum XcodebuildArguments {
  private static let parallelOptions: Set = [
    "-parallel-testing-enabled", "-parallel-testing-worker-count",
    "-maximum-parallel-testing-workers", "-maximum-concurrent-test-simulator-destinations",
  ]
  private static let optionsTakingNames: Set = [
    "-scheme", "-target", "-project", "-workspace", "-configuration", "-testPlan", "-toolchain",
    "-derivedDataPath", "-resultBundlePath", "-xcconfig", "-xctestrun", "-sdk", "-arch",
    "-destination", "-only-testing", "-skip-testing", "-testProductsPath",
  ]
  private static let informational: Set = [
    "-help", "-version", "-list", "-showBuildSettings", "-showdestinations", "-showTestPlans",
    "-showsdks",
  ]

  static func runsTests(_ arguments: [String]) -> Bool {
    guard informational.isDisjoint(with: arguments) else { return false }
    return arguments.indices.contains { index in
      ["test", "test-without-building"].contains(arguments[index])
        && (index == 0 || !optionsTakingNames.contains(arguments[index - 1]))
    }
  }

  static func check(
    _ arguments: [String],
    against simulators: SessionSimulators
  ) throws -> [String] {
    guard arguments.contains("-destination") else {
      return try addingDestination(to: arguments, for: simulators)
    }
    var checked: [String] = []
    var usesSimulator = false
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      checked.append(argument)
      index += 1
      guard argument == "-destination", index < arguments.count else { continue }
      if let destination = try rewrite(arguments[index], for: simulators) {
        checked.append(destination)
        usesSimulator = true
      } else {
        checked.append(arguments[index])
      }
      index += 1
    }
    return usesSimulator ? withoutParallelTesting(checked) : checked
  }

  private static func addingDestination(
    to arguments: [String],
    for simulators: SessionSimulators
  ) throws -> [String] {
    guard let option = arguments.firstIndex(of: "-sdk"), option + 1 < arguments.count else {
      throw ShimRefusal.noDestination
    }
    guard arguments[option + 1].lowercased().contains("simulator") else { return arguments }
    return withoutParallelTesting(
      arguments + ["-destination", "id=\(try simulators.resolve(nil))"])
  }

  private static func rewrite(
    _ destination: String,
    for simulators: SessionSimulators
  ) throws -> String? {
    let fields = destination.split(separator: ",").map { field in
      let parts = field.split(separator: "=", maxSplits: 1)
      return (
        key: trim(parts.first ?? "").lowercased(), value: trim(parts.dropFirst().first ?? ""),
        text: trim(field)
      )
    }
    func value(_ key: String) -> String? { fields.first { $0.key == key }?.value }

    let device = value("id") ?? value("name")
    let isSimulator =
      value("platform")?.lowercased().hasSuffix("simulator")
      ?? simulators.all.contains { $0.matches(device ?? "") }
    guard isSimulator else { return nil }
    let id = try simulators.resolve(device, system: value("os"))
    let kept = fields.filter { !["id", "name", "os"].contains($0.key) }.map(\.text)
    return (kept + ["id=\(id)"]).joined(separator: ",")
  }

  private static func withoutParallelTesting(_ arguments: [String]) -> [String] {
    var kept: [String] = []
    var index = 0
    while index < arguments.count {
      if parallelOptions.contains(arguments[index]) {
        index += 2
      } else {
        kept.append(arguments[index])
        index += 1
      }
    }
    return kept + ["-parallel-testing-enabled", "NO"]
  }

  private static func trim(_ text: Substring) -> String {
    String(text.drop { $0 == " " }.reversed().drop { $0 == " " }.reversed())
  }
}
