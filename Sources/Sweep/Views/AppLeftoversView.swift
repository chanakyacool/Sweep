import SwiftUI

// MARK: - View

/// The App Leftovers section: the shared category checklist, one group per identifier.
struct AppLeftoversView: View {
    @ObservedObject var model: CategoryModel

    var body: some View {
        CategoryCleanerView(
            model: model, title: "App Leftovers",
            subtitle: "Support files left in your Library by apps that are no longer installed.",
            icon: Section.appLeftovers.icon,
            intro: "Sweep compares the data in your Library with the apps installed, running or registered on this Mac. Only caches, logs and saved window state are selected for you; preferences, containers and app data are listed for you to review.")
            .onAppear {
                // Lets `--snapshot <dir> --with-scan` capture this section with results.
                if CommandLine.arguments.contains("--with-scan"), model.state == .idle { model.scan() }
            }
    }
}
