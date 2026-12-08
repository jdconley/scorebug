import Foundation
import XCTest

/// Stands in for Photos: keeps what it was given and removes the source, as a move would.
actor FakeImporter: PhotoLibraryImporting {
    struct Import: Sendable { let fileName: String; let bytes: Data }
    private(set) var imports: [Import] = []
    private(set) var existingAssets: Set<String> = []
    private(set) var deletedAssets: [String] = []
    private var refusing = false
    private var readAllowed = true
    private var deleteError: Error?
    private var delay: Duration = .zero

    func refuse() { refusing = true }
    func allow() { refusing = false }
    func slow(_ delay: Duration) { self.delay = delay }
    func setReadAllowed(_ allowed: Bool) { readAllowed = allowed }
    func setDeleteError(_ error: Error?) { deleteError = error }
    func removeExternally(_ id: String) { existingAssets.remove(id) }

    func authorize() async throws {
        if refusing { throw PhotoImportError.accessDenied }
    }

    func importVideo(movingFileAt url: URL, fileName: String) async throws -> String {
        if refusing { throw PhotoImportError.accessDenied }
        if delay > .zero { try await Task.sleep(for: delay) }
        let bytes = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        imports.append(Import(fileName: fileName, bytes: bytes))
        let id = "asset-\(imports.count)"
        existingAssets.insert(id)
        return id
    }

    func existingAssetIDs(in identifiers: [String]) async -> Set<String>? {
        guard readAllowed else { return nil }
        return existingAssets.intersection(identifiers)
    }

    func deleteAsset(localIdentifier: String) async throws {
        if let deleteError { throw deleteError }
        existingAssets.remove(localIdentifier)
        deletedAssets.append(localIdentifier)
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
