import ScorebugCore
import SwiftUI

/// How filming works, looping over the camera picture until a tap. Shown the first time and from the menu.
struct LiveTutorial: View {
    let left: Color
    let right: Color
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Step: CaseIterable {
        case shutter, left, right, zoom
        var caption: String {
            switch self {
            case .shutter: "Start and stop"
            case .left, .right: "Tap a side to score"
            case .zoom: "Pinch to zoom"
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Theme.ground.opacity(0.72).ignoresSafeArea()
                if reduceMotion { still } else {
                    TimelineView(.animation(minimumInterval: 1 / 60)) { timeline in
                        frame(at: timeline.date.timeIntervalSinceReferenceDate, size: geo.size)
                    }
                }
                Text("Tap to close").font(.footnote.weight(.medium)).foregroundStyle(Theme.secondary)
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 14)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: dismiss)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("How it works. The shutter starts and stops filming. Tap a side of the picture to score. Pinch to zoom.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { dismiss() }
        .accessibilityIdentifier("live.tutorial")
    }

    private static let stepTime = 1.9

    private func frame(at time: Double, size: CGSize) -> some View {
        let total = Self.stepTime * Double(Step.allCases.count)
        let position = time.truncatingRemainder(dividingBy: total) / Self.stepTime
        let step = Step.allCases[min(Int(position), Step.allCases.count - 1)]
        let progress = position - Double(Int(position))
        // Come in, press at the middle, let go, fade.
        let press = max(0, 1 - abs(progress - 0.5) / 0.16)
        let visible = min(1, progress / 0.15, (1 - progress) / 0.15)
        return ZStack {
            switch step {
            case .shutter:
                ShutterFace(recording: progress > 0.5)
                    .scaleEffect(1 - press * 0.08)
                    .position(x: size.width - 57, y: size.height / 2)
                hand(press).position(x: size.width - 47, y: size.height / 2 + 50)
                caption(step).position(x: size.width - 190, y: size.height / 2)
            case .left, .right:
                let isLeft = step == .left
                let x = size.width * (isLeft ? 0.25 : 0.75)
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill((isLeft ? left : right).opacity(0.18 + press * 0.3))
                    .frame(width: size.width / 2 - 24, height: size.height - 24)
                    .position(x: x, y: size.height / 2)
                Text("+1").font(Theme.score(64)).foregroundStyle(.white)
                    .opacity(progress > 0.5 ? 1 : 0)
                    .position(x: x, y: size.height / 2 - 40 - max(0, progress - 0.5) * 50)
                hand(press).position(x: x + 10, y: size.height / 2 + 50)
                caption(step).position(x: x, y: size.height - 60)
            case .zoom:
                let spread = 24 + progress * 70
                ForEach([-1.0, 1], id: \.self) { side in
                    Circle().fill(.white.opacity(0.9)).frame(width: 30, height: 30)
                        .position(x: size.width / 2 + side * spread, y: size.height / 2 - side * spread * 0.5)
                }
                caption(step).position(x: size.width / 2, y: size.height - 60)
            }
        }
        .opacity(visible)
    }

    private func hand(_ press: Double) -> some View {
        Image(systemName: "hand.point.up.left.fill").font(.system(size: 46)).foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 6, y: 3)
            .scaleEffect(1 - press * 0.16)
    }

    private func caption(_ step: Step) -> some View {
        Text(step.caption).font(.title3.weight(.bold)).foregroundStyle(.white).fixedSize()
    }

    private var still: some View {
        HStack(spacing: 44) {
            item("Start and stop") { ShutterFace().scaleEffect(0.8) }
            item("Tap a side to score") { Image(systemName: "hand.tap.fill") }
            item("Pinch to zoom") { Image(systemName: "arrow.up.left.and.arrow.down.right") }
        }
    }
    private func item(_ text: String, @ViewBuilder icon: () -> some View) -> some View {
        VStack(spacing: 12) {
            icon().font(.system(size: 40)).frame(height: 70)
            Text(text).font(.headline)
        }
        .foregroundStyle(.white)
    }
}
