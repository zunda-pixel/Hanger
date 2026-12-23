import Foundation

// Stands in for `xcrun` and `xcodebuild` inside a session. The rules arrive with the simulator pool.
FileHandle.standardError.write(Data("hanger-shim: not implemented yet\n".utf8))
exit(64)
