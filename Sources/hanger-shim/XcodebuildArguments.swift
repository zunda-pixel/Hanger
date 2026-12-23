import HangerCore


enum XcodebuildArguments {
  private static let parallelOptions: Set = [
    "-parallel-testing-enabled", "-parallel-testing-worker-count",
    "-maximum-parallel-testing-workers", "-maximum-concurrent-test-simulator-destinations",
  ]

  static func runsTests(_ arguments: [String]) -> Bool {
    arguments.contains("test") || arguments.contains("test-without-building")
  }

  static func check(
    _ arguments: [String],
    against simulators: SessionSimulators
  ) throws -> [String] {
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

  private static func rewrite(
    _ destination: String,
    for simulators: SessionSimulators
  ) throws -> String? {
    var fields: [String: String] = [:]
    for field in destination.split(separator: ",") {
      let parts = field.split(separator: "=", maxSplits: 1)
      guard parts.count == 2 else { continue }
      fields[trim(parts[0]).lowercased()] = trim(parts[1])
    }
    let isSimulator =
      fields["platform"]?.lowercased().hasSuffix("simulator")
      ?? simulators.all.contains { $0.matches(fields["id"] ?? fields["name"] ?? "") }
    guard isSimulator else { return nil }
    let id = try simulators.resolve(fields["id"] ?? fields["name"])
    return (fields["platform"].map { "platform=\($0)," } ?? "") + "id=\(id)"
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
