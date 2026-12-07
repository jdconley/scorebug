import Foundation
import XCTest

/// Stands in for Photos: keeps what it was given and removes the source, as a move would.
actor FakeImporter: PhotoLibraryImporting {
    struct Import: Sendable { let fileName: String; let bytes: Data }
    private(set) var imports: [Import] = []
    private var refusing = false
    private var delay: Duration = .zero

    func refuse() { refusing = true }
    func allow() { refusing = false }
    func slow(_ delay: Duration) { self.delay = delay }

    func authorize() async throws {
        if refusing { throw PhotoImportError.accessDenied }
    }

    func importVideo(movingFileAt url: URL, fileName: String) async throws -> String {
        if refusing { throw PhotoImportError.accessDenied }
        if delay > .zero { try await Task.sleep(for: delay) }
        let bytes = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        imports.append(Import(fileName: fileName, bytes: bytes))
        return "asset-\(imports.count)"
    }
}

/// Polls `condition` until it holds, for up to `timeout`.
func eventually(timeout: Duration = .seconds(2), file: StaticString = #filePath, line: UInt = #line,
                _ condition: @escaping () async -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    if await condition() { return }
    XCTFail("Condition never held", file: file, line: line)
}
