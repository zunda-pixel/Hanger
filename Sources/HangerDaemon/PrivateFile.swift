import Darwin
import Foundation

enum PrivateFile {
  static func read(_ url: URL) throws -> Data? {
    do {
      return try Data(contentsOf: url)
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    }
  }

  static func decode<Value: Decodable>(
    _ type: Value.Type,
    from url: URL
  ) throws -> Value? {
    do {
      return try read(url).map { try JSONDecoder().decode(type, from: $0) }
    } catch {
      throw PeerError.unreadable(url, error)
    }
  }

  static func write(
    _ data: Data,
    to url: URL
  ) throws {
    let path = url.path(percentEncoded: false)
    let temporary = path + ".new"
    unsafe unlink(temporary)
    let descriptor = unsafe open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw POSIXFailure(operation: "open \(temporary)", code: errno) }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try file.write(contentsOf: data)
    try file.synchronize()
    guard unsafe rename(temporary, path) == 0 else {
      throw POSIXFailure(operation: "rename \(temporary)", code: errno)
    }
  }
}
