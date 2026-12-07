# Match Day Part 1: Instant Save and Readable Names, Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A finished recording is in Photos within about a second of stopping, named like
`2026-12-06 0855 Eagles vs Hawks.mp4`, with no Save wait and no second full copy left on the phone.

**Architecture:** The segment store also appends every committed fMP4 piece to a single
`recording.mp4` in the recording's directory (the mirror). When the recording finishes, the app
moves that file into Photos (`shouldMoveFile`) under its readable name. It then records the Photos
asset ID and removes the segment payloads. A recording whose mirror is incomplete (interrupted,
or the disk filled up) falls back to assembling the segments into a temporary file once. There is
no remux and no full read-back, so `ArchiveExporter` is deleted.

**Tech Stack:** Swift 6, SwiftUI, AVFoundation, PhotoKit (`PHAssetCreationRequest`,
`PHAssetResourceCreationOptions`), XCTest (ScorebugMedia package and ScorebugModelTests).

**Spec:** `docs/superpowers/specs/2026-12-06-match-day-design.md` (section "Camera phone and
recordings", goals 3–4). Recording rollover per match is part 3, not this plan.

## Global Constraints

- **Name:** `YYYY-MM-DD HHmm <Home> vs <Away>.mp4`, using the recording's start in the phone's
  time zone. With no match known, `YYYY-MM-DD HHmm Scorebug.mp4`.
- **Saving is automatic** for every recording that finishes with media. Save never remuxes and never
  re-reads the whole video.
- **Permission:** add-only Photos access is asked the first time a recording closes. If it's refused
  or the save fails, the recording stays in the app with a Save button and a one-line explanation.
- **No legacy:** remove the old export path (`ArchiveExporter`, `RecordingLibrary.export`,
  `Exports/` directory) once nothing uses it.
- **Fresh look:** the Recordings screen is redesigned as a whole (JD's standing rule). Verify it
  with simulator screenshots in light and dark, on the smallest and largest iPhone.
- **Recording safety:** a failure writing the mirror must never stop or fail the recording; the
  per-segment archive stays authoritative until Photos holds the video.
- **Tests:** `swift test --package-path ios/Packages/ScorebugMedia --scratch-path ios/.build/media`,
  plus `xcodebuild test -project ios/Scorebug.xcodeproj -scheme ScorebugModelTests -destination 'platform=macOS' -derivedDataPath ios/DerivedData/Model CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-`
  (run `xcodegen generate --spec ios/Project.yml` first when files are added).

## Review Focus

1. **Photos access refused or limited:** the recording stays in the app, marked "Not saved", and
   the Save button says how to allow access. Nothing is deleted. (Task 4 test
   `testRefusedPhotosAccessKeepsTheRecording`.)
2. **App killed or crashed mid-recording:** the mirror is shorter than the archive. Save assembles
   from the segments instead, and the video in Photos is complete. (Task 3 test
   `testShortMirrorFallsBackToTheSegments`.)
3. **Disk fills while recording:** the mirror write fails, recording continues, and the mirror is
   discarded. Save later uses the fallback. (Task 1 test
   `testMirrorFailureNeverStopsTheArchive`.)
4. **Team names with `/`, `:`, emoji, or 200 characters:** the file name stays legal and readable,
   at most 120 characters before `.mp4`. (Task 2 test `testUnsafeTitlesBecomeSafeFileNames`.)
5. **Save tapped while auto-save is running:** exactly one asset lands in Photos. (Task 3 test
   `testConcurrentSavesOfOneRecordingSaveOnce`.)

---

### Task 1: The segment store writes the mirror as it goes

**Files:**

- Modify: `ios/Packages/ScorebugMedia/Sources/ScorebugMedia/ArchiveSegmentStore.swift`
- Test: `ios/Packages/ScorebugMedia/Tests/ScorebugMediaTests/ArchiveSegmentStoreTests.swift`

**Interfaces:**

- Produces:
    - `ArchiveSegmentStore.mirrorFileName == "recording.mp4"`.
    - `RecoveredArchive.mirror: URL?`, which is `directory/recording.mp4` only when it is a regular
      file whose size equals `byteCount`, otherwise nil.
    - `ArchiveSegmentStore.init(..., mirrorFailureInjection: (@Sendable () throws -> Void)? = nil)`,
      for tests only.

- [ ] **Step 1: Write the failing tests**

```swift
func testMirrorHoldsEveryCommittedPieceInOrder() throws {
    let store = try makeStore()
    try store.append(data: Data("init".utf8), kind: .initialization)
    try store.append(data: Data("one".utf8), kind: .media, startTime: 0, duration: 2)
    try store.append(data: Data("two".utf8), kind: .media, startTime: 2, duration: 2)
    let archive = try ArchiveSegmentStore.index(directory: store.directory)
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archive.mirror)), Data("initonetwo".utf8))
}

func testMirrorFailureNeverStopsTheArchive() throws {
    let store = try makeStore(mirrorFailureInjection: { throw ArchiveStoreError.insufficientCapacity })
    try store.append(data: Data("init".utf8), kind: .initialization)
    try store.append(data: Data("one".utf8), kind: .media, startTime: 0, duration: 2)
    XCTAssertEqual(store.segments.count, 2)
    XCTAssertNil(try ArchiveSegmentStore.index(directory: store.directory).mirror)
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("recording.mp4").path))
}
```

`makeStore` is the file's existing store helper, extended to take `mirrorFailureInjection`.

- [ ] **Step 2: Run them and confirm they fail**

Run: `swift test --package-path ios/Packages/ScorebugMedia --scratch-path ios/.build/media --filter ArchiveSegmentStoreTests`
Expected: FAIL. `mirror` and `mirrorFailureInjection` don't exist yet.

- [ ] **Step 3: Implement it in `ArchiveSegmentStore.append`**

After `replaceManifest` succeeds:

1. Open `recording.mp4` with `O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW` (mode 0600).
2. Write the payload, then `synchronize()`.

Any error (including the injected one) marks the mirror broken: unlink the file and skip mirror
writes for the rest of this store's life. The error is never rethrown, and `stopped` and `failures`
are untouched. `RecoveredArchive.mirror` checks the file with `lstat` (regular file, size equal to
`byteCount`).

- [ ] **Step 4: Run the tests and confirm they pass**

Run: `swift test --package-path ios/Packages/ScorebugMedia --scratch-path ios/.build/media`
Expected: all tests pass.

- [ ] **Step 5: Commit** with the message `Recordings: write a playable mirror as each piece is recorded`.

### Task 2: Readable recording names

**Files:**

- Create: `ios/Sources/Scorebug/Capture/RecordingName.swift`
- Test: `ios/FilmModelTests/RecordingNameTests.swift`

**Interfaces:**

- Produces:
    - `enum RecordingName { static func fileName(startedAt: Date, title: String?, timeZone: TimeZone = .current) -> String }`
    - `MatchRecap.recordingTitle: String`, which is `"\(team1.name) vs \(team2.name)"`.

- [ ] **Step 1: Write the failing tests**

```swift
func testNameUsesLocalStartTimeAndTitle() {
    let start = ISO8601DateFormatter().date(from: "2026-12-06T16:55:02Z")!
    XCTAssertEqual(RecordingName.fileName(startedAt: start, title: "Eagles vs Hawks", timeZone: TimeZone(identifier: "America/Los_Angeles")!),
                   "2026-12-06 0855 Eagles vs Hawks.mp4")
    XCTAssertEqual(RecordingName.fileName(startedAt: start, title: nil, timeZone: TimeZone(identifier: "America/Los_Angeles")!),
                   "2026-12-06 0855 Scorebug.mp4")
}

func testUnsafeTitlesBecomeSafeFileNames() {
    let start = ISO8601DateFormatter().date(from: "2026-12-06T16:55:02Z")!
    let la = TimeZone(identifier: "America/Los_Angeles")!
    XCTAssertEqual(RecordingName.fileName(startedAt: start, title: "A/B: 14s  vs\nC", timeZone: la),
                   "2026-12-06 0855 A-B- 14s vs C.mp4")
    XCTAssertEqual(RecordingName.fileName(startedAt: start, title: "   ", timeZone: la), "2026-12-06 0855 Scorebug.mp4")
    XCTAssertEqual(RecordingName.fileName(startedAt: start, title: "🏐 Eagles vs Hawks", timeZone: la), "2026-12-06 0855 🏐 Eagles vs Hawks.mp4")
    let long = RecordingName.fileName(startedAt: start, title: String(repeating: "x", count: 200), timeZone: la)
    XCTAssertEqual(long.count, 120 + ".mp4".count)
}
```

- [ ] **Step 2: Run them and confirm they fail**

Run: `xcodegen generate --spec ios/Project.yml && xcodebuild test … -only-testing:ScorebugModelTests/RecordingNameTests`
Expected: FAIL. `RecordingName` doesn't exist yet.

- [ ] **Step 3: Implement it**

Format the time with a POSIX `DateFormatter` using `"yyyy-MM-dd HHmm"` in `timeZone`. Clean the
title:

- `/` and `:` become `-`.
- Control characters and newlines become spaces.
- Runs of whitespace collapse to one space, then trim.
- Empty after cleaning becomes `Scorebug`.

Truncate the whole stem (date + space + title) to 120 characters, then append `.mp4`.

- [ ] **Step 4: Run the tests and confirm they pass**, using the same command as Step 2.

- [ ] **Step 5: Commit** with the message `Recordings: readable file names from start time and teams`.

### Task 3: The library saves to Photos by moving the mirror

**Files:**

- Modify: `ios/Sources/Scorebug/Capture/RecordingLibrary.swift`
- Create: `ios/Sources/Scorebug/Capture/PhotoLibraryImporter.swift`
- Test: `ios/FilmModelTests/RecordingLibraryTests.swift`

**Interfaces:**

- Consumes: `RecoveredArchive.mirror` (Task 1) and `RecoveredArchive.assemble(to:)` (existing).
- Produces:
    - `protocol PhotoLibraryImporting: Sendable { func importVideo(movingFileAt url: URL, fileName: String) async throws -> String }`.
      It returns the asset's local identifier.
    - `struct PhotoLibraryImporter: PhotoLibraryImporting` (real PhotoKit).
    - `enum PhotoImportError: Error { case accessDenied }`.
    - `RecordingLibrary.init(rootDirectory:statusSync:importer: any PhotoLibraryImporting = PhotoLibraryImporter())`.
    - `func saveToPhotos(id: String, fileName: String) async throws -> String`, which returns the
      asset ID.
    - `RecordingEntry.Status` gains the case `.inPhotos`.
    - `RecordingEntry` gains `photosAssetID: String?` and `fileName: String?`.

- [ ] **Step 1: Write the failing tests**

Use a `FakeImporter` actor that records `(fileName, bytes at url)`, deletes the file (as a move
would), and returns `"asset-\(n)"`. It can also be set to throw `PhotoImportError.accessDenied`.

```swift
func testSaveMovesTheMirrorAndKeepsOnlyTheRow() async throws {
    // begin + store appends init/one/two via a real ArchiveSegmentStore sink, finish(id:failure:nil)
    let asset = try await library.saveToPhotos(id: draft.id, fileName: "2026-12-06 0855 Eagles vs Hawks.mp4")
    XCTAssertEqual(asset, "asset-1")
    XCTAssertEqual(await importer.imports.map(\.bytes), [Data("initonetwo".utf8)])
    XCTAssertEqual(await importer.imports.map(\.fileName), ["2026-12-06 0855 Eagles vs Hawks.mp4"])
    let row = try await XCTUnwrap(library.list().first)
    XCTAssertEqual(row.status, .inPhotos); XCTAssertEqual(row.photosAssetID, "asset-1")
    XCTAssertEqual(row.fileName, "2026-12-06 0855 Eagles vs Hawks.mp4"); XCTAssertEqual(row.duration, 4)
    XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.appendingPathComponent("000001.segment").path))
}

func testShortMirrorFallsBackToTheSegments() async throws {
    // same recording, then truncate recording.mp4 to 3 bytes before saving
    _ = try await library.saveToPhotos(id: draft.id, fileName: "x.mp4")
    XCTAssertEqual(await importer.imports.map(\.bytes), [Data("initonetwo".utf8)])
}

func testRefusedPhotosAccessKeepsTheRecording() async throws {
    await importer.refuse()
    do { _ = try await library.saveToPhotos(id: draft.id, fileName: "x.mp4"); XCTFail() }
    catch PhotoImportError.accessDenied {}
    XCTAssertEqual(try await library.list().first?.status, .completed)
    XCTAssertNotNil(try ArchiveSegmentStore.index(directory: draft.directory).mirror)
}

func testConcurrentSavesOfOneRecordingSaveOnce() async throws {
    async let a = library.saveToPhotos(id: draft.id, fileName: "x.mp4")
    async let b = library.saveToPhotos(id: draft.id, fileName: "x.mp4")
    let ids = try await [a, b]
    XCTAssertEqual(ids[0], ids[1]); XCTAssertEqual(await importer.imports.count, 1)
}
```

Also update the existing test that called `export(id:)` to call `saveToPhotos` with a fake
importer instead.

- [ ] **Step 2: Run them and confirm they fail**

Run: `xcodebuild test … -only-testing:ScorebugModelTests/RecordingLibraryTests`
Expected: FAIL.

- [ ] **Step 3: Implement `saveToPhotos` on the actor**

1. If the status already has `photosAssetID`, return it.
2. Otherwise, if a save of this id is already in flight, await and return its result. Keep
   `[String: Task<String, Error>]` on the actor.
3. Call `thumbnail(id:)` first, so the row keeps a picture after the payloads go.
4. Take the source:
    - `archive.mirror` if it's present;
    - otherwise `assemble(to:)` into `root/.saving/<uuid>.mp4`.
5. Call `importer.importVideo`.
6. Write the status with `photosAssetID`, `fileName`, `summary` (computed from the index when it's
   missing) and `completedAt` (set if nil).
7. Remove every `*.segment` directory, `manifest.json` and any leftover `recording.mp4`. Keep
   `part.json` and the status.

`StatusRecord` gains `photosAssetID: String?` and `fileName: String?`. `inspect` maps a status
with `photosAssetID` to `.inPhotos` using the saved summary, without touching the archive.

`PhotoLibraryImporter.importVideo`:

1. `PHPhotoLibrary.requestAuthorization(for: .addOnly)`. Anything except `.authorized` or
   `.limited` throws `.accessDenied`.
2. `performChanges` with `PHAssetCreationRequest.forAsset()` and `addResource(with: .video, …)`,
   using options `shouldMoveFile = true` and `originalFilename = fileName`.
3. Return the placeholder's `localIdentifier`.

Delete `export(id:)`, the `exporting` flag and the `Exports` directory handling.

- [ ] **Step 4: Run the tests and confirm they pass**, using the same command as Step 2.

- [ ] **Step 5: Commit** with the message `Recordings: save to Photos by moving the recorded file`.

### Task 4: Auto-save when a recording stops

**Files:**

- Modify: `ios/Sources/Scorebug/Capture/FilmModel.swift`
- Modify: `ios/Sources/Scorebug/Models/LiveModel.swift`
- Modify: `ios/Project.yml`
- Test: `ios/FilmModelTests/FilmModelTests.swift`

**Interfaces:**

- Consumes: `RecordingLibrary.saveToPhotos` (Task 3), `RecordingName.fileName`,
  `MatchRecap.recordingTitle` (Task 2).
- Produces:
    - `FilmModel.recordingTitle: ((String) -> String?)?`, which takes a recording id and returns a
      title.
    - `@Published FilmModel.savingIDs: Set<String>`.
    - `func FilmModel.save(id: String) async`.
    - `FilmModel.message` after a save is `"Saved to Photos: <title or Scorebug>"`. On
      `.accessDenied` it is
      `"Not saved to Photos. Allow Scorebug to add photos in Settings, then tap Save."`

- [ ] **Step 1: Write the failing tests**

Build `FilmModel` with a `RecordingLibrary` that uses a fake importer. `FakeImporter` moves from Task 3's test file into a shared `ios/FilmModelTests/PhotoTestDoubles.swift`, and `eventually` (poll a condition for up to 2 s) is added there too.

```swift
func testStoppingARecordingSavesItToPhotosWithItsMatchName() async throws {
    film.recordingTitle = { _ in "Eagles vs Hawks" }
    await film.start(); await film.stop()
    await eventually { await importer.imports.count == 1 }
    XCTAssertTrue(await importer.imports[0].fileName.hasSuffix(" Eagles vs Hawks.mp4"))
    XCTAssertEqual(film.message, "Saved to Photos: Eagles vs Hawks")
    XCTAssertEqual(film.recordings.first?.status, .inPhotos)
}

func testRefusedPhotosAccessLeavesASaveButton() async throws {
    await importer.refuse()
    await film.start(); await film.stop()
    await eventually { film.savingIDs.isEmpty && film.recordings.first?.status == .completed }
    XCTAssertEqual(film.message, "Not saved to Photos. Allow Scorebug to add photos in Settings, then tap Save.")
}
```

- [ ] **Step 2: Run them and confirm they fail**

Run: `xcodebuild test … -only-testing:ScorebugModelTests/FilmModelTests`
Expected: FAIL.

- [ ] **Step 3: Implement it**

After `library.finish` succeeds with no failure in `stop()`, start the save. It must not hold up
the stop itself, which `LiveModel.isSaved` waits on.

`save(id:)`:

1. Insert `id` into `savingIDs`.
2. Build the name from the entry's `createdAt` and `recordingTitle?(id)`.
3. Await `library.saveToPhotos`.
4. Set `message`.
5. Remove the id from `savingIDs`.
6. `refreshRecordings()`.

In `LiveModel.init`, set
`film.recordingTitle = { [preferences] in preferences.recordingMatches[$0]?.recordingTitle }`.
`noteRecording()` already runs before `film.stop()` on both stop paths.

In `Project.yml`:

- `NSPhotoLibraryAddUsageDescription` becomes "Scorebug saves each match video to Photos when
  you stop recording."
- Add `NSPhotoLibraryUsageDescription`: "Scorebug plays and shares match videos it saved to
  Photos."

Delete `FilmModel.export`, `selectedExport` and `exportingID`.

- [ ] **Step 4: Run the tests and confirm they pass**, using the same command as Step 2.

- [ ] **Step 5: Commit** with the message `Recordings: save each recording to Photos as soon as it stops`.

### Task 5: Recordings screen, redesigned

**Files:**

- Modify: `ios/Sources/Scorebug/UI/RecordingsView.swift`
- Create: `ios/Sources/Scorebug/Capture/PhotosPlayback.swift`
- Delete: `ios/Packages/ScorebugMedia/Sources/ScorebugMedia/ArchiveExporter.swift`
- Delete: `ios/Packages/ScorebugMedia/Tests/ScorebugMediaTests/ArchiveExporterTests.swift`
- Test: `ios/FilmModelTests/RecordingLibraryTests.swift`

**Interfaces:**

- Consumes: `RecordingEntry.status`, `photosAssetID` and `fileName`, plus `FilmModel.savingIDs`
  and `save(id:)`.
- Produces: `enum PhotosPlayback { static func asset(localIdentifier: String) async throws -> AVAsset }`.
  It requests `.readWrite` access (limited is fine, since the app created the asset) and uses
  `PHImageManager.requestAVAsset` with `.original`.

- [ ] **Step 1: Take a fresh look before changing anything**

Screenshot today's screen in the simulator with three or more rows. Then decide the new layout as
a whole. Requirements:

- One card per recording: thumbnail, title (`recap.title`, falling back to the file name stem),
  date and time, duration, resolution.
- **One clear state per row:**
    - "In Photos", with a check
    - "Saving to Photos…", with progress
    - "Not saved", with a prominent Save button
    - "Interrupted · Recover", which runs the same save
- Tapping the card plays the video: from Photos when it's `.inPhotos`, otherwise from the archive
  (as today).
- Share sits secondary. For `.inPhotos` it shares the Photos asset's `AVURLAsset.url`; otherwise it
  shares the mirror.
- The free-space line stays.
- No size or byte-count clutter on rows that are in Photos.

- [ ] **Step 2: Write the failing test for the row-state mapping**

`RecordingEntry.fixture(status:)` is a test-only extension in the test file (id = new UUID, createdAt = now, duration 60, byteCount 1, reason nil).

Put it in a `RecordingRowState(entry:saving:)` value type in the same file.

```swift
func testRowStates() {
    XCTAssertEqual(RecordingRowState(entry: .fixture(status: .inPhotos), saving: false), .inPhotos)
    XCTAssertEqual(RecordingRowState(entry: .fixture(status: .completed), saving: true), .saving)
    XCTAssertEqual(RecordingRowState(entry: .fixture(status: .completed), saving: false), .notSaved)
    XCTAssertEqual(RecordingRowState(entry: .fixture(status: .recoverable), saving: false), .interrupted)
    XCTAssertEqual(RecordingRowState(entry: .fixture(status: .unavailable), saving: false), .unavailable)
}
```

- [ ] **Step 3: Implement the redesign, `PhotosPlayback`, and the deletions**

Remove `PhotoSaver`. Keep the `recordings.*` accessibility identifiers that the device driver
uses: `recordings.<id>`, `recordings.play`, `recordings.save`, `recordings.share`,
`recordings.closePlayer`.

- [ ] **Step 4: Verify**

Run the ScorebugMedia and ScorebugModelTests suites; all tests pass. Then build the app for the
simulator. Screenshot the Recordings screen with an In Photos row, a Saving row, a Not saved row
and an Interrupted row, in light and dark, on iPhone SE (3rd generation) and iPhone 17 Pro Max.
Fix anything cramped or misaligned before committing.

- [ ] **Step 5: Commit** with the message `Recordings: redesigned list with Photos state; remove the export path`.

### Task 6: Prove it on the phone and ship

**Files:** none new.

- [ ] **Step 1: Run on the device**

Using the XCUITest device driver on JD's iPhone:

1. Film a 10-minute record-only match.
2. Stop it.
3. Confirm "Saved to Photos: <teams>" appears within 2 s.
4. Confirm the video is in Photos with the readable name and full length, and plays.
5. Confirm the Recordings row says In Photos and plays from Photos.

Note the move time from the app log.

- [ ] **Step 2: Ship it**

Open the PR, merge it once it's green (squash), then attach the TestFlight build to 1.0.2, add it to
Friends & Family, submit it for beta review, and expire the previous build.
