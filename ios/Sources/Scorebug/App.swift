import ScorebugCore
import ScorebugMedia
import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Portrait everywhere except the live filming screen and the video player.
    static var orientations: UIInterfaceOrientationMask = .portrait
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : Self.orientations
    }
}

@main
struct ScorebugApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var app: AppModel
    @StateObject private var store = StoreModel()
    @StateObject private var film: FilmModel
    @StateObject private var camera: CameraModel
    @StateObject private var streaming: CameraStreamModel
    @StateObject private var watch = PhoneWatchLink()
    #if DEBUG
    private let recoveryLoopbackBridge: RecoveryLoopbackBridge?
    #endif

    init() {
        #if DEBUG && targetEnvironment(simulator)
        // Simulator QA only: start from a fresh install state.
        if ProcessInfo.processInfo.environment["SCOREBUG_TEST_RESET"] == "1" {
            let keychain = KeychainStore()
            for key in [StoreKey.account, StoreKey.route] { try? keychain.set(nil, for: key) }
            // The camera claim too, so a fresh local server isn't heartbeated with an old one.
            try? CameraClaimKeychain().save(nil)
            MatchOutbox.standard.removeAll()
            UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "")
        }
        #endif
        #if DEBUG
        OfflineDebugSwitch.restore()
        #endif
        let streaming = CameraStreamModel()
        #if DEBUG && targetEnvironment(simulator)
        let backend = SimulatedCamera { profile in
            try SimulatorCaptureSource.make(environment: ProcessInfo.processInfo.environment,
                supportDirectory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0], profile: profile)
        }
        let film = FilmModel(configuredSourceFactory: { try backend.recordingSource(profile: $0) }, sinkFactory: { directory, profile in
            try SimulatorCaptureSource.makeSink(directory: directory, profile: profile,
                environment: ProcessInfo.processInfo.environment)
        }, durationReader: { SimulatorCaptureSource.acceptedDuration($0) })
        #else
        let backend = DeviceCamera()
        let film = FilmModel(configuredSourceFactory: { try backend.recordingSource(profile: $0) })
        #endif
        film.onCaptureChanged = { [weak streaming] context in streaming?.captureChanged(context) }
        _film = StateObject(wrappedValue: film)
        _streaming = StateObject(wrappedValue: streaming)
        let preferences = AppPreferences()
        // Each video goes to Photos named for the match it filmed (or "<Team> warmup").
        film.recordingTitle = { [preferences] in preferences.recordingTitles[$0] }
        film.onRecordingTitled = { [preferences] id, title in preferences.recordingTitles[id] = title }
        film.onRecordingsRemoved = { [preferences] ids in
            var titles = preferences.recordingTitles
            for id in ids { titles.removeValue(forKey: id) }
            preferences.recordingTitles = titles
        }
        _camera = StateObject(wrappedValue: CameraModel(backend: backend, preferences: preferences))
        var server = try! ScoringEndpoint(ScorebugService.url.absoluteString)
        #if DEBUG
        // The Debug menu's server, or SCOREBUG_TEST_API_URL for simulator QA.
        let environment = ProcessInfo.processInfo.environment["SCOREBUG_TEST_API_URL"].flatMap { $0.isEmpty ? nil : $0 }
        if let address = environment ?? preferences.serverOverride, let custom = try? ScoringEndpoint(address) { server = custom }
        #endif
        _app = StateObject(wrappedValue: AppModel(store: KeychainStore(), preferences: preferences, server: server,
                                                  browser: WebAuthenticationBrowser(), attester: AppAttester(),
                                                  apple: AppleSignInController(), deviceModel: { UIDevice.current.model }))
        #if DEBUG
        if let configuration = try? RecoveryLoopbackConfiguration(environment: ProcessInfo.processInfo.environment),
           let bridge = try? RecoveryLoopbackBridge(configuration: configuration) {
            recoveryLoopbackBridge = bridge
            bridge.start()
        } else { recoveryLoopbackBridge = nil }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView(app: app, store: store, film: film, camera: camera, streaming: streaming, watch: watch)
                .preferredColorScheme(.dark)
                .tint(Theme.text)
                .onAppear {
                    watch.activate()
                    #if DEBUG
                    // Simulator QA: SCOREBUG_TEST_LINK opens a team invite or match join link on launch.
                    if let link = ProcessInfo.processInfo.environment["SCOREBUG_TEST_LINK"] { app.open(link) }
                    #endif
                }
        }
    }
}

#if DEBUG
/// Persists the `-ScorebugOfflineSwitch` state across relaunches so UI tests can relaunch offline
/// before the very first network call leaves the app.
enum OfflineDebugSwitch {
    private static let key = "debug.offlineSwitch"
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-ScorebugOfflineSwitch") }
    static func restore() {
        guard enabled else { DebugOfflineSwitch.isOffline = false; return }
        DebugOfflineSwitch.isOffline = UserDefaults.standard.bool(forKey: key)
    }
    static func toggle() {
        guard enabled else { return }
        let next = !DebugOfflineSwitch.isOffline
        DebugOfflineSwitch.isOffline = next
        UserDefaults.standard.set(next, forKey: key)
    }
}
#endif
