// LoopFollow
// ContentView.swift

import SwiftUI

/// Screens pushed on the main navigation stack.
enum WatchRoute: Hashable {
    case chartScrub
    /// The full treatments list, opened from its page.
    case treatmentHistory
    case treatments
    case meal
    case bolus
    case bolusPresets
    case overrides
    case tempTargets
    case confirm(CommandRequest)
}

/// What a confirmation screen sends, and how it describes it.
struct CommandRequest: Hashable {
    let title: String
    let lines: [String]
    let action: WatchCommand.Action
    let deliversInsulin: Bool
    /// Set when a bolus amount is the AID's recommendation, so it can be checked again before sending.
    var recommendation: BolusRecommendation? = nil
}

/// Owns the navigation path so a finished command can return to the glucose page.
final class WatchNavigator: ObservableObject {
    @Published var path: [WatchRoute] = []

    func push(_ route: WatchRoute) {
        path.append(route)
    }

    func popToRoot() {
        path.removeAll()
    }
}

/// The pages of the main vertical tab view.
enum WatchPage: Hashable {
    case glucose
    case chart
    case treatments
    case snooze
    case stats
    case info
}

struct ContentView: View {
    @EnvironmentObject private var session: WatchSession
    @StateObject private var navigator = WatchNavigator()
    @StateObject private var treatments = TreatmentsLoader()
    @Environment(\.scenePhase) private var scenePhase
    @State private var page = WatchPage.glucose

    var body: some View {
        NavigationStack(path: $navigator.path) {
            if let state = session.state {
                TabView(selection: $page) {
                    GlucosePage(state: state)
                        .tag(WatchPage.glucose)
                    ChartPage(state: state)
                        .tag(WatchPage.chart)
                    // Loads from Nightscout only while it is the page on screen.
                    TreatmentsPage(loader: treatments, unit: state.snapshot?.unit ?? .mgdl, isVisible: page == .treatments && scenePhase == .active)
                        .tag(WatchPage.treatments)
                    SnoozePage(state: state)
                        .tag(WatchPage.snooze)
                    if let stats = state.stats {
                        StatsPage(state: state, stats: stats)
                            .tag(WatchPage.stats)
                    }
                    InfoPage(state: state)
                        .tag(WatchPage.info)
                }
                .tabViewStyle(.verticalPage)
                .navigationDestination(for: WatchRoute.self) { route in
                    destination(route, state: state)
                }
            } else {
                WaitingForPhoneView()
            }
        }
        .environmentObject(navigator)
    }

    @ViewBuilder
    private func destination(_ route: WatchRoute, state: WatchState) -> some View {
        if route == .chartScrub {
            ChartScrubView(state: state)
        } else if route == .treatmentHistory {
            TreatmentHistoryView(loader: treatments, unit: state.snapshot?.unit ?? .mgdl)
        } else if let remote = state.remote {
            switch route {
            case .chartScrub, .treatmentHistory:
                EmptyView()
            case .treatments:
                TreatmentMenuView()
            case .meal:
                MealEntryView(remote: remote)
            case .bolus:
                BolusAmountView(remote: remote)
            case .bolusPresets:
                BolusPresetsView(remote: remote)
            case .overrides:
                PresetListView(kind: .override, state: state, presets: remote.overridePresets)
            case .tempTargets:
                PresetListView(kind: .tempTarget, state: state, presets: remote.tempTargetPresets)
            case let .confirm(request):
                CommandConfirmView(request: request)
            }
        } else {
            Text("Remote commands are turned off in LoopFollow on the iPhone.")
                .multilineTextAlignment(.center)
        }
    }
}

private struct WaitingForPhoneView: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "iphone.radiowaves.left.and.right")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Waiting for LoopFollow on iPhone")
                .font(.headline)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("Open LoopFollow on the paired iPhone.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }
}
