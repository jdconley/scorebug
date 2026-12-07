import ScorebugCore
import SwiftUI

struct CreateTeamSheet: View {
    @ObservedObject var home: HomeModel
    @ObservedObject var app: AppModel
    let created: (String) -> Void
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                SectionLabel("Team name")
                TextField("Cascade 14 Black", text: $name)
                    .textInputAutocapitalization(.words)
                    .fieldStyle()
                    .accessibilityIdentifier("createTeam.name")
                Text("The name shows on your matches. You can change it later.")
                    .font(.footnote).foregroundStyle(Theme.secondary)
                if let error = home.error { Text(error).font(.callout).foregroundStyle(Theme.warn) }
                Spacer()
                Button {
                    Task {
                        guard let id = await home.createTeam(name: name, app: app) else { return }
                        dismiss()
                        created(id)
                    }
                } label: {
                    if home.busy { ProgressView().tint(Theme.ground) } else { Text("Create team") }
                }
                .buttonStyle(BigButtonStyle())
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || home.busy)
                .accessibilityIdentifier("createTeam.submit")
            }
            .padding(20)
            .background(Color(hex: "#111418").ignoresSafeArea())
            .navigationTitle("New team")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { home.error = nil; dismiss() } } }
        }
    }
}
