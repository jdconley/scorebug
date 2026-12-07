import ScorebugCore
import SwiftUI
import WatchKit

/// Winner-colored set-point confirmation card ("SET 2 TO WILDCATS? 25–23") with side-by-side
/// [Play on][End set] buttons and Undo top-leading.
///
/// Omits `.navigationTitle` so watchOS never collides a centered title with the leading Undo item;
/// fits 40 mm completely without scrolling.
struct WatchSetPointView: View {
    @ObservedObject var link: WatchLink
    let state: WatchRemote.State
    let prompt: WatchRemote.Prompt

    private var winner: WatchRemote.Team { state.team(for: prompt.winner) }

    private var scoreText: String {
        if prompt.winnerPoints > 0 || prompt.loserPoints > 0 {
            return "\(prompt.winnerPoints)–\(prompt.loserPoints)"
        }
        return prompt.scoreLine.replacingOccurrences(of: " – ", with: "–")
    }

    var body: some View {
        let fill = Color(hex: winner.color)
        let ink = WatchTheme.inkOn(winner.color)

        NavigationStack {
            VStack(spacing: 6) {
                VStack(spacing: 0) {
                    Text("SET \(prompt.set) TO \(winner.shortName.uppercased())?")
                        .font(.system(size: 12, weight: .bold))
                        .opacity(0.85)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .padding(.horizontal, 8)
                    Text(scoreText)
                        .font(.custom("BarlowCondensed-Bold", size: 46))
                        .monospacedDigit()
                        .minimumScaleFactor(0.55)
                        .lineLimit(1)
                }
                .foregroundStyle(ink)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(fill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                HStack(spacing: 6) {
                    Button { link.send(.declineSetEnd, haptic: .click) } label: {
                        Text("Play on")
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity)
                    }
                    Button { link.send(.confirmSetEnd, haptic: .success) } label: {
                        Text(prompt.confirmLabel)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.white)
                    .foregroundStyle(.black)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 2)
            .ignoresSafeArea(edges: .bottom)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { link.send(.undo, haptic: .directionDown) } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .disabled(!state.canUndo)
                    .accessibilityLabel("Undo")
                }
            }
        }
    }
}

/// Between-set court-switch confirmation ("SWITCH SIDES?" + color chips + ⇄, [Keep][Switch]).
/// Fits 40 mm completely without scrolling.
struct WatchSwapView: View {
    @ObservedObject var link: WatchLink
    let state: WatchRemote.State

    var body: some View {
        NavigationStack {
            VStack(spacing: 6) {
                VStack(spacing: 6) {
                    Text("SWITCH SIDES?")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(WatchTheme.muted)
                    HStack(spacing: 4) {
                        teamChip(state.right)
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(WatchTheme.muted)
                        teamChip(state.left)
                    }
                }
                .frame(maxHeight: .infinity)

                HStack(spacing: 6) {
                    Button { link.send(.answerSwap(false), haptic: .click) } label: {
                        Text("Keep")
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity)
                    }
                    Button { link.send(.answerSwap(true), haptic: .click) } label: {
                        Text("Switch")
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.white)
                    .foregroundStyle(.black)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 2)
            .ignoresSafeArea(edges: .bottom)
        }
    }

    private func teamChip(_ team: WatchRemote.Team) -> some View {
        Text(team.shortName)
            .font(.custom("BarlowCondensed-Bold", size: 18))
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .foregroundStyle(WatchTheme.inkOn(team.color))
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(Color(hex: team.color), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
