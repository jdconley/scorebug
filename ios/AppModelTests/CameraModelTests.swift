import Foundation
import ScorebugMedia
import XCTest

@MainActor final class CameraModelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var backend: SimulatedCamera!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "camera.tests.\(UUID().uuidString)")
        backend = SimulatedCamera { _ in FilmTestSource() }
    }

    private func makeModel() -> CameraModel { CameraModel(backend: backend, preferences: AppPreferences(defaults: defaults)) }

    func testSettingsAreKeptAndAppliedToTheOpenCamera() async {
        let model = makeModel()
        XCTAssertEqual(model.settings.label, "1080p · 30")
        await model.open()
        XCTAssertEqual(model.state, .ready)
        model.update { $0.format = CameraFormat(resolution: .uhd2160, framesPerSecond: 60) }
        await Task.yield()
        await model.settle()
        XCTAssertEqual(backend.configured.last, CameraFormat(resolution: .uhd2160, framesPerSecond: 60))
        XCTAssertEqual(makeModel().settings.label, "4K · 60")
        await model.close()
        XCTAssertFalse(backend.isOpen)
        XCTAssertEqual(model.state, .closed)
    }

    func testChangingResolutionKeepsTheNearestFrameRate() async {
        let model = makeModel()
        await model.loadCapabilities()
        model.update { $0.format.framesPerSecond = 120 }
        XCTAssertEqual(model.settings.format.framesPerSecond, 120)
        model.update { $0.format.resolution = .uhd2160 }
        XCTAssertEqual(model.settings.format, CameraFormat(resolution: .uhd2160, framesPerSecond: 60), "4K stops at 60")
        XCTAssertEqual(model.rates(.uhd2160), [24, 25, 30, 60])
        XCTAssertEqual(model.rates(.hd1080), [24, 25, 30, 60, 120])
    }

    func testACameraWithoutTheSavedFormatOpensInOneItHas() async {
        makeModel().update { $0.format = CameraFormat(resolution: .uhd2160, framesPerSecond: 60) }
        backend.available.formats = [CameraFormat(), CameraFormat(framesPerSecond: 60)]
        let model = makeModel()
        await model.open()
        XCTAssertEqual(model.settings.format, CameraFormat())
        XCTAssertEqual(model.resolutions, [.hd1080])
    }

    func testZoomStaysInRangeAndKnowsItsLens() async {
        let model = makeModel()
        model.update { $0.openingZoom = 0.5 }
        await model.open()
        XCTAssertEqual(model.zoom, 0.5)
        model.setZoom(1.4)
        XCTAssertEqual(model.activeLens, 1)
        XCTAssertEqual(CameraModel.zoomLabel(model.zoom), "1.4")
        model.setZoom(100)
        XCTAssertEqual(model.zoom, 15)
        XCTAssertEqual(model.activeLens, 4)
        model.setZoom(0.1)
        XCTAssertEqual(model.zoom, 0.5)
        XCTAssertEqual(CameraModel.zoomLabel(0.5), ".5")
        XCTAssertEqual(CameraModel.zoomLabel(2), "2")
    }

    func testFailedOpenCanBeTriedAgain() async {
        backend.openError = CocoaError(.featureUnsupported)
        let model = makeModel()
        await model.open()
        XCTAssertEqual(model.state, .failed)
        backend.openError = nil
        await model.open()
        XCTAssertEqual(model.state, .ready)
    }

    func testClosingThenReopeningEndsOpen() async {
        let model = makeModel()
        await model.open()
        let closing = Task { await model.close() }
        await Task.yield()
        await model.open()
        await closing.value
        XCTAssertEqual(model.state, .ready)
        XCTAssertTrue(backend.isOpen)
    }

    func testFormatsSetTheRecordingBitRateAndQueue() {
        func profile(_ resolution: CameraFormat.Resolution, _ rate: Int) -> ArchiveProfile {
            ArchiveProfile(CameraFormat(resolution: resolution, framesPerSecond: rate))
        }
        XCTAssertEqual(profile(.hd1080, 30), ArchiveProfile())
        XCTAssertEqual(profile(.hd1080, 60).videoBitRate, 19_200_000)
        XCTAssertEqual(profile(.uhd2160, 30).videoBitRate, 30_000_000)
        XCTAssertEqual(profile(.uhd2160, 60).videoBitRate, 48_000_000)
        XCTAssertEqual([profile(.hd1080, 24), profile(.hd1080, 30), profile(.uhd2160, 30), profile(.uhd2160, 60)].map(\.captureQueueScale), [1, 1, 4, 8])
        for format in CameraFormat.candidates { XCTAssertNoThrow(try ArchiveProfile(format).validate()) }
    }
}
