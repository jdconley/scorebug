import ScorebugCore
import SwiftUI
import WebKit

/// The team's stream as parents see it, full screen: the site's bare player (`/<slug>/player`,
/// YouTube or our HLS, switching on its own) in a black web view. Close and Share sit over the
/// top; the phone can turn to watch it wide.
struct WatchStreamView: View {
    /// The player page.
    let url: URL
    /// The team's watch link, for Share.
    let link: URL
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            PlayerWebView(url: url)
                .ignoresSafeArea(edges: [.horizontal, .bottom])
                .accessibilityIdentifier("watch.player")
            topBar
        }
        .statusBarHidden()
        .onAppear { OrientationLock.allow(.allButUpsideDown) }
        .onDisappear { OrientationLock.set(.portrait, rotateTo: .portrait) }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: { face("xmark") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("watch.close")
            Spacer(minLength: 8)
            Text(title).font(Theme.score(22)).foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Link(destination: link.deletingLastPathComponent().appendingPathComponent("support/report").appendingPathComponent(link.lastPathComponent)) {
                face("flag")
            }
            .accessibilityLabel("Report a concern")
            .accessibilityIdentifier("watch.report")
            ShareLink(item: link, subject: WatchLinkText.subject(title), message: WatchLinkText.message(title, link)) {
                face("square.and.arrow.up")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Share watch link")
            .accessibilityIdentifier("watch.share")
        }
        .padding(.horizontal, 16).padding(.top, 8)
    }

    private func face(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 44, height: 44).background(Color.white.opacity(0.14), in: Circle()).contentShape(Circle())
    }
}

/// A black web view that plays inline and starts without a tap.
private struct PlayerWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: ()) {
        // Stops the video and its sound with the screen.
        view.loadHTMLString("", baseURL: nil)
    }
}
