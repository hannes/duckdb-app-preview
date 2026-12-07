// Asks Sparkle's own comparator (SUStandardVersionComparator, the one the app's updater uses)
// how builds order: whether a copy with the first CFBundleVersion is offered the second.
//
//   F=.build/arm64/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64
//   swiftc -F $F -Xlinker -rpath -Xlinker $F release/sparkle-compare.swift -o /tmp/sparkle-compare
//   /tmp/sparkle-compare 2.0.1.17 18  18 19  18 2.0.1.17
//
// prints, with Sparkle 2.10.1:
//   2.0.1.17 is older than 18: an update is offered
//   18 is older than 19: an update is offered
//   18 is newer than 2.0.1.17: no update
//
// This is what the app's build number rests on (release/set-version.sh): 2.0.1.17 was the
// last build named after the DuckDB version, 18 is the first plain number.
import Foundation
import Sparkle

let arguments = Array(CommandLine.arguments.dropFirst())
guard !arguments.isEmpty, arguments.count % 2 == 0 else {
    FileHandle.standardError.write(Data("usage: sparkle-compare <installed> <offered> [<installed> <offered> ...]\n".utf8))
    exit(2)
}
for index in stride(from: 0, to: arguments.count, by: 2) {
    let (installed, offered) = (arguments[index], arguments[index + 1])
    switch SUStandardVersionComparator.default.compareVersion(installed, toVersion: offered) {
    case .orderedAscending: print("\(installed) is older than \(offered): an update is offered")
    case .orderedSame: print("\(installed) is the same as \(offered): no update")
    case .orderedDescending: print("\(installed) is newer than \(offered): no update")
    }
}
