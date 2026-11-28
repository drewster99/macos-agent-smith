import Testing
import Foundation

/// Guards the rule that `@SceneStorage` is a persistence slot and never what a view's `body`
/// branches on.
///
/// Why this is a source scan: the defect it prevents is a SwiftUI runtime behavior no unit test
/// can reach. When a window's content is first installed by an update that a `@SceneStorage`
/// write triggered, every `@State` of that content stops invalidating the views that hold a
/// `Binding` to it. The value is stored and reads back, but nothing redraws, so a sheet bound to
/// it never presents. Found 2026-11-28: session windows opened after launch adopted their session
/// by writing scene storage, and New Task, Orchestration Overrides and the startup configuration
/// sheet did nothing there, while the same windows worked once restored at the next launch.
///
/// The shape that avoids it: scene storage is read once when the window boots and written by one
/// function; `@State` is what the view tree reads. This test holds each scene-storage property to
/// exactly that one read and one write.
@Suite("Scene storage boundary (app target)")
struct SceneStorageBoundaryGuardTests {

    /// One `@SceneStorage` property and the code lines that touch it.
    private struct Usage {
        let file: String
        let property: String
        var reads: [Int] = []
        var writes: [Int] = []
    }

    private static func isComment(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
    }

    /// Every `@SceneStorage` property in the app target with its reads and writes.
    ///
    /// Unreadable files are fatal rather than skipped: a guard that ignores what it could not read
    /// reports a clean result for code it never looked at.
    private static func usages() throws -> (usages: [Usage], filesScanned: Int) {
        let declaration = try NSRegularExpression(
            pattern: #"@SceneStorage\([^)]*\)\s+(?:private\s+)?var\s+([A-Za-z_][A-Za-z0-9_]*)"#
        )
        let files = CodeStyleGuardTests.swiftFiles()
        var found: [Usage] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let lines = source.components(separatedBy: "\n")
            var declared: [(name: String, line: Int)] = []
            for (index, line) in lines.enumerated() where !isComment(line) {
                let range = NSRange(line.startIndex..., in: line)
                guard let match = declaration.firstMatch(in: line, range: range),
                      let nameRange = Range(match.range(at: 1), in: line) else { continue }
                declared.append((String(line[nameRange]), index))
            }
            for (name, declarationLine) in declared {
                let reference = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_$])"# + name + #"(?![A-Za-z0-9_])"#)
                let write = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_$])"# + name + #"\s*=(?!=)"#)
                var usage = Usage(file: file.lastPathComponent, property: name)
                for (index, line) in lines.enumerated() where index != declarationLine && !isComment(line) {
                    let range = NSRange(line.startIndex..., in: line)
                    guard reference.firstMatch(in: line, range: range) != nil else { continue }
                    if write.firstMatch(in: line, range: range) != nil {
                        usage.writes.append(index + 1)
                    } else {
                        usage.reads.append(index + 1)
                    }
                }
                found.append(usage)
            }
        }
        return (found, files.count)
    }

    @Test("Each @SceneStorage property has exactly one read and one write")
    func sceneStorageIsReadOnceAndWrittenOnce() throws {
        let (usages, filesScanned) = try Self.usages()
        #expect(filesScanned > 0, "The scan found no app-target Swift files, so it checked nothing.")
        #expect(!usages.isEmpty, "No @SceneStorage property was found. Session windows rely on one; the scan pattern is stale.")
        for usage in usages {
            #expect(
                usage.reads.count == 1 && usage.writes.count == 1,
                """
                \(usage.file): @SceneStorage `\(usage.property)` is read on lines \(usage.reads) and \
                written on lines \(usage.writes). It must be read once (when the window boots) and \
                written by one function. Keep what the view tree shows in @State and copy it to scene \
                storage; a view installed by a scene-storage update has dead @State bindings.
                """
            )
        }
    }
}
