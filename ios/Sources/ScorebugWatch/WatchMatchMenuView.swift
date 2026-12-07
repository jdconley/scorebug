import ScorebugCore
import SwiftUI
import WatchKit

/// Match menu sheet opened from the Score page's ••• button.
/// Lists: Take over (when another device is scoring), Switch sides, End set N (with confirm),
/// End match (with confirm), and Change match.
struct WatchMatchMenuView: View {
    @ObservedObject var link: WatchLink
    @State private var confirmsEndSet = false
    @State private var confirmsEndMatch = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let state = link.state {
                    if !state.canScore, !state.ended {
                        row("Take over scoring", icon: "hand.raised", detail: "Score from this Watch", tint: WatchTheme.fair) {
                            link.send(.takeOver, haptic: .click)
                            dismiss()
                        }
                    }

                    row("Switch sides", icon: "arrow.left.arrow.right") {
                        link.send(.swapSides, haptic: .click)
                        dismiss()
                    }

                    let leader = leaderInfo(state)
                    row("End set \(state.set)", icon: "checkmark",
                        detail: leader.map { "\($0.team.shortName) \($0.hi)–\($0.lo)" } ?? "Tied") {
                        confirmsEndSet = true
                    }
                    .disabled(leader == nil || !state.canScore)

                    row("End match", icon: "flag.checkered",
                        detail: "Sets \(state.left.sets)–\(state.right.sets)",
                        tint: WatchTheme.poor) {
                        confirmsEndMatch = true
                    }

                    if !link.matches.isEmpty {
                        let others = link.matches.filter { $0.id != state.matchId }.count
                        NavigationLink {
                            WatchMatchPickerView(link: link, isSheet: true, onStarted: { dismiss() })
                        } label: {
                            rowFace("Change match", icon: "list.bullet",
                                    detail: others > 0 ? "\(others) more today" : "Schedule",
                                    tint: .white)
                        }
                    }
                }
            }
            .navigationTitle("Match")
            .confirmationDialog(endSetTitle, isPresented: $confirmsEndSet, titleVisibility: .visible) {
                if let state = link.state, let leader = leaderInfo(state) {
                    Button("\(leader.team.shortName) wins \(leader.hi)–\(leader.lo)") {
                        link.send(.endSet, haptic: .success)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("End the match?", isPresented: $confirmsEndMatch, titleVisibility: .visible) {
                Button("End match", role: .destructive) {
                    link.send(.endMatch, haptic: .success)
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private var endSetTitle: String {
        guard let state = link.state else { return "End set?" }
        return "End set \(state.set)?"
    }

    private func leaderInfo(_ state: WatchRemote.State) -> (team: WatchRemote.Team, hi: Int, lo: Int)? {
        guard state.left.points != state.right.points else { return nil }
        if state.left.points > state.right.points {
            return (state.left, state.left.points, state.right.points)
        }
        return (state.right, state.right.points, state.left.points)
    }

    private func row(_ title: String, icon: String, detail: String? = nil, tint: Color = .white,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            rowFace(title, icon: icon, detail: detail, tint: tint)
        }
    }

    private func rowFace(_ title: String, icon: String, detail: String?, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.system(size: 13))
                        .foregroundStyle(WatchTheme.muted)
                        .lineLimit(1)
                }
            }
        }
        .foregroundStyle(tint)
    }
}
