import Combine
import Foundation
import ScorebugCore

/// Home: the person's teams, each team's YouTube channel, and creating a team.
@MainActor final class HomeModel: ObservableObject {
    /// Team ID → its YouTube channel (nil value: none set). Teams not read yet have no key.
    @Published private(set) var channels: [String: TeamYouTube?] = [:]
    @Published private(set) var loaded = false
    @Published private(set) var busy = false
    @Published var error: String?

    private let clientFactory: AppModel.ClientFactory
    init(clientFactory: @escaping AppModel.ClientFactory = { MatchHTTPClient(endpoint: $0) }) {
        self.clientFactory = clientFactory
    }

    /// Reloads the person's teams, then each team's channel.
    func refresh(_ app: AppModel) async {
        await app.refreshMe()
        await loadChannels(app)
    }

    func loadChannels(_ app: AppModel) async {
        var teamChannels: [String: TeamYouTube?] = [:]
        await withTaskGroup(of: (String, TeamDetail?).self) { group in
            for team in app.teams {
                guard let access = app.access(teamId: team.id) else { continue }
                let client = clientFactory(app.server)
                group.addTask { (team.id, try? await client.teamDetail(team.id, token: access.token)) }
            }
            for await (teamId, detail) in group {
                if let detail { teamChannels[teamId] = .some(detail.youtube) }
            }
        }
        channels = teamChannels
        loaded = true
    }

    /// Owners JD has let create teams. Returns the new team's ID.
    func createTeam(name: String, app: AppModel) async -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !trimmed.isEmpty else { return nil }
        busy = true; error = nil
        defer { busy = false }
        guard await app.ensureAccount(), let account = app.account else { error = app.error; return nil }
        do {
            let created = try await clientFactory(app.server).createTeam(name: String(trimmed.prefix(80)), token: account.token)
            await app.refreshMe()
            return created.team.id
        } catch MatchClientError.forbidden {
            error = "Your account can't create teams yet."
            return nil
        } catch {
            self.error = FriendlyError.message(error)
            return nil
        }
    }
}
