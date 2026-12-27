// LoopFollow
// TreatmentsPage.swift

import SwiftUI

/// Loads treatments from Nightscout for the Treatments page, a page at a time, the way the
/// phone's Treatments screen does.
@MainActor
final class TreatmentsLoader: ObservableObject {
    @Published private(set) var entries: [WatchTreatmentEntry] = []
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    /// Whether Nightscout may have older treatments than those loaded.
    @Published private(set) var hasMore = false

    private var seenIDs = Set<String>()
    /// The oldest treatment time asked for so far; the next page ends there.
    private var oldestRequested: Date?
    private var lastLoaded: Date?

    /// Loads the newest page, unless it was loaded in the last minute.
    func refreshIfStale(unit: GlucoseSnapshot.Unit) {
        if let lastLoaded, Date().timeIntervalSince(lastLoaded) < 60 { return }
        Task { await refresh(unit: unit) }
    }

    func refresh(unit: GlucoseSnapshot.Unit) async {
        guard !isLoading else { return }
        guard let (page, isFull) = await load(before: Date(), unit: unit, seen: []) else { return }
        seenIDs = page.ids
        entries = page.entries
        oldestRequested = page.oldest
        hasMore = isFull
        lastLoaded = Date()
    }

    func loadMore(unit: GlucoseSnapshot.Unit) async {
        guard !isLoading, hasMore, let before = oldestRequested else { return }
        guard let (page, isFull) = await load(before: before, unit: unit, seen: seenIDs) else { return }
        seenIDs.formUnion(page.ids)
        entries += page.entries
        oldestRequested = page.oldest ?? before
        hasMore = isFull
    }

    /// A page of treatments before `end`, and whether it was full, which means there may be more.
    private func load(before end: Date, unit: GlucoseSnapshot.Unit, seen: Set<String>) async -> (WatchTreatmentList.Page, Bool)? {
        guard let credentials = WatchKeychain.load(), !credentials.nightscoutURL.isEmpty else {
            error = "Treatments need Nightscout set up in LoopFollow on the iPhone."
            return nil
        }
        isLoading = true
        defer { isLoading = false }
        // The phone's query: up to a page of treatments before `end`, within a year of it.
        let start = Calendar.current.date(byAdding: .day, value: -365, to: end) ?? end
        do {
            let data = try await StandaloneFetcher.get(credentials, "/api/v1/treatments.json", [
                "find[created_at][$gte]": DeviceStatusSummary.iso.string(from: start),
                "find[created_at][$lt]": DeviceStatusSummary.iso.string(from: end),
                "count": "\(WatchTreatmentList.pageSize)",
            ])
            guard let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                error = "Nightscout's answer couldn't be read."
                return nil
            }
            error = nil
            return (WatchTreatmentList.page(from: json, unit: unit, skipping: seen), json.count >= WatchTreatmentList.pageSize)
        } catch {
            self.error = "Can't reach Nightscout."
            return nil
        }
    }
}

/// The latest insulin given, boluses and temp basals alike, as many rows as fit the screen, so the page never scrolls and the
/// Digital Crown goes straight on to the next page. Tap it to open the full list.
struct TreatmentsPage: View {
    @ObservedObject var loader: TreatmentsLoader
    let unit: GlucoseSnapshot.Unit
    /// Whether this is the page on screen; it loads only then.
    let isVisible: Bool

    @EnvironmentObject private var navigator: WatchNavigator

    private var insulin: [WatchTreatmentEntry] {
        loader.entries.filter { TreatmentHistoryView.Filter.insulin.includes($0.kind) }
    }

    var body: some View {
        VStack(spacing: 4) {
            if loader.entries.isEmpty, loader.isLoading {
                ProgressView()
            } else if loader.entries.isEmpty, let error = loader.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if insulin.isEmpty {
                Text("No recent insulin")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                // As many of the latest rows as the screen holds.
                ViewThatFits(in: .vertical) {
                    ForEach([7, 6, 5, 4, 3, 2, 1], id: \.self) { count in
                        rows(count)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                Text("Tap for all treatments")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Keeps the times clear of the page indicator.
        .padding(.trailing, 10)
        .contentShape(Rectangle())
        .onTapGesture { navigator.push(.treatmentHistory) }
        .accessibilityAddTraits(.isButton)
        .navigationTitle("Insulin")
        .onChange(of: isVisible, initial: true) { _, visible in
            if visible { loader.refreshIfStale(unit: unit) }
        }
    }

    private func rows(_ count: Int) -> some View {
        VStack(spacing: 3) {
            ForEach(insulin.prefix(count)) { entry in
                HStack(spacing: 6) {
                    Text(entry.title)
                        .font(.body.weight(.semibold))
                    Text(Self.shortKind(entry))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text(Self.time(entry))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// The kind in a word, so the amount and time keep their room.
    private static func shortKind(_ entry: WatchTreatmentEntry) -> String {
        switch entry.kind {
        case .tempBasal: "Basal"
        case .automaticBolus: "Auto"
        default: entry.subtitle
        }
    }

    /// The time alone for today; with the weekday before for older rows.
    private static func time(_ entry: WatchTreatmentEntry) -> String {
        let date = Date(timeIntervalSince1970: entry.date)
        let time = date.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(date) ? time : "\(date.formatted(.dateTime.weekday(.abbreviated))) \(time)"
    }
}

/// The treatments from Nightscout, newest first and grouped by day, like the phone's
/// Treatments screen. It opens on the insulin given: boluses, SMBs, automatic boluses and temp basals.
struct TreatmentHistoryView: View {
    @ObservedObject var loader: TreatmentsLoader
    let unit: GlucoseSnapshot.Unit

    @State private var filter = Filter.insulin

    /// In the order the "Show" picker lists them.
    enum Filter: CaseIterable {
        case insulin
        case automatic
        case bolus
        case carbs
        case basal
        case all

        var title: String {
            switch self {
            case .insulin: "Insulin"
            case .automatic: "SMB / Automatic"
            case .bolus: "Boluses"
            case .carbs: "Carbs"
            case .basal: "Temp Basals"
            case .all: "All"
            }
        }

        func includes(_ kind: WatchTreatmentEntry.Kind) -> Bool {
            switch self {
            case .insulin: kind == .bolus || kind == .smb || kind == .automaticBolus || kind == .tempBasal
            case .automatic: kind == .smb || kind == .automaticBolus
            case .bolus: kind == .bolus
            case .carbs: kind == .carbs
            case .basal: kind == .tempBasal
            case .all: true
            }
        }
    }

    private var shown: [WatchTreatmentEntry] {
        loader.entries.filter { filter.includes($0.kind) }
    }

    /// Days, newest first, with their treatments.
    private var days: [(day: Date, entries: [WatchTreatmentEntry])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: shown) { calendar.startOfDay(for: Date(timeIntervalSince1970: $0.date)) }
        return grouped.keys.sorted(by: >).map { ($0, grouped[$0] ?? []) }
    }

    var body: some View {
        List {
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }

            if loader.entries.isEmpty, loader.isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
            } else if loader.entries.isEmpty, let error = loader.error {
                VStack(spacing: 6) {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Try Again") { Task { await loader.refresh(unit: unit) } }
                }
                .frame(maxWidth: .infinity)
            } else if shown.isEmpty, !loader.isLoading {
                Text("No recent treatments")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            ForEach(days, id: \.day) { day in
                Section(Self.dayTitle(day.day)) {
                    ForEach(day.entries) { entry in
                        TreatmentRow(entry: entry)
                    }
                }
            }

            // A refresh or a further page that failed leaves the list as it was; say so.
            if !loader.entries.isEmpty, let error = loader.error {
                Text("Couldn't update: \(error)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if loader.hasMore, !loader.entries.isEmpty {
                Button {
                    Task { await loader.loadMore(unit: unit) }
                } label: {
                    if loader.isLoading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        Text("Load More").frame(maxWidth: .infinity)
                    }
                }
                .disabled(loader.isLoading)
            }
        }
        .navigationTitle("Treatments")
        .refreshable { await loader.refresh(unit: unit) }
        .onAppear { loader.refreshIfStale(unit: unit) }
    }

    private static func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }
}

/// One treatment: its symbol and color as on the phone, the amount, and what and when.
private struct TreatmentRow: View {
    let entry: WatchTreatmentEntry

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .opacity(entry.kind == .tempBasal ? 0.5 : 1)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text("\(entry.subtitle) · \(Date(timeIntervalSince1970: entry.date).formatted(date: .omitted, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch entry.kind {
        case .carbs, .bolus: "circle.fill"
        case .automaticBolus, .smb: "arrowtriangle.down.fill"
        case .tempBasal: "chart.xyaxis.line"
        case .override: "slider.horizontal.3"
        case .tempTarget: "scope"
        }
    }

    private var color: Color {
        switch entry.kind {
        case .carbs: .orange
        case .bolus, .automaticBolus, .smb, .tempBasal: .blue
        case .override: .purple
        case .tempTarget: .green
        }
    }
}
