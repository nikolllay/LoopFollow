// LoopFollow
// WatchSession.swift

import Foundation
import WatchConnectivity
import WatchKit
import WidgetKit

/// Watch side of the phone link. The phone is the main source: it sends
/// `WatchState` and relays commands. While the phone's data is stale and the
/// phone does not answer, the watch fetches from Nightscout or Dexcom itself
/// and sends commands directly.
@MainActor
final class WatchSession: NSObject, ObservableObject {
    static let shared = WatchSession()

    /// Phone data older than this hands over to the watch's own fetching.
    static let phoneStaleAfter: TimeInterval = 10 * 60
    /// Minimum time between two fetches made by the watch itself.
    private static let standaloneInterval: TimeInterval = 60
    /// After a command sent without the phone, the watch fetches this many seconds
    /// after the send instead of waiting for its regular minute, until the change shows up.
    private static let directFollowUpDelays: [TimeInterval] = [10, 20, 40, 60]

    @Published private(set) var state: WatchState?
    @Published private(set) var isReachable = false
    /// True while the refresh button's fetch is under way.
    @Published private(set) var isRefreshing = false

    private var session: WCSession { WCSession.default }
    private var credentials: WatchCredentials?
    private var lastPhoneBuiltAt: Date
    private var lastStandaloneAttempt: Date = .distantPast
    private var directFollowUp: Task<Void, Never>?

    override private init() {
        let stored = WatchStateStore.load()
        state = stored
        lastPhoneBuiltAt = stored?.phoneBuiltAt ?? .distantPast
        credentials = WatchKeychain.load()
        super.init()
    }

    func activate() {
        guard WCSession.isSupported(), session.delegate == nil else { return }
        session.delegate = self
        session.activate()
    }

    /// Commands go through the phone, or directly when the phone sent what that needs.
    var canSendCommands: Bool {
        isReachable || credentials?.remote != nil
    }

    /// True while the phone's latest state is recent enough to rely on.
    var isPhoneDataFresh: Bool {
        Date().timeIntervalSince(lastPhoneBuiltAt) < Self.phoneStaleAfter
    }

    /// Asks the phone for fresh state; the application context covers the case
    /// where the phone is out of reach.
    func requestState() {
        guard session.activationState == .activated, session.isReachable else { return }
        session.sendMessage([WatchMessageKey.requestState: true], replyHandler: { reply in
            guard let data = reply[WatchState.contextKey] as? Data else { return }
            Task { @MainActor in self.applyFromPhone(data) }
        }, errorHandler: nil)
    }

    /// With the phone asleep in LF Hub mode nothing announces a new reading, so the watch looks for it
    /// this long after the one it shows: a reading comes every 5 minutes and takes a moment to reach the source.
    private static let readingDueAfter: TimeInterval = 5 * 60 + 10
    /// How often it looks again while the due reading has not come…
    private static let dueRetryInterval: TimeInterval = 15
    /// …until the shown reading is this old; after that it is back to once a minute.
    private static let dueRetryUntil: TimeInterval = 7 * 60

    /// True in LF Hub mode, where the phone sleeps and the watch times its own fetches to the readings.
    private var pollsForDueReading: Bool {
        credentials?.phoneSleeps == true && credentials?.hasDataSource == true
    }

    /// How long the open app waits before it calls `refreshIfNeeded` again.
    var nextRefreshDelay: TimeInterval {
        guard pollsForDueReading, let shown = state?.snapshot?.updatedAt else { return Self.standaloneInterval }
        let age = Date().timeIntervalSince(shown)
        if age < Self.readingDueAfter {
            return min(Self.standaloneInterval, max(1, Self.readingDueAfter - age))
        }
        return age < Self.dueRetryUntil ? Self.dueRetryInterval : Self.standaloneInterval
    }

    /// After asking the phone to refresh, when to ask for what it fetched: once its fetches have
    /// had time to land, and once more if that brought no newer reading.
    private static let refreshFollowUps: [TimeInterval] = [8, 15]

    /// The refresh button: asks the phone to fetch everything now, as pulling down on its home
    /// screen does, and takes what it fetched a few seconds later. When the phone is out of reach
    /// or can't fetch, fetches from Nightscout or Dexcom itself. The button shows it under way
    /// until a newer reading is in, or the phone's fetches have had time to land, and never longer
    /// than `refreshShownFor`.
    func refreshNow() async {
        guard !isRefreshing else { return }
        refreshID += 1
        let id = refreshID
        isRefreshing = true
        defer { endRefreshShown(id) }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(Self.refreshShownFor * 1_000_000_000))
            endRefreshShown(id)
        }
        WKInterfaceDevice.current().play(.click)

        let before = state?.snapshot?.updatedAt
        let hasNewerReading = { self.state?.snapshot?.updatedAt != before }
        if session.activationState == .activated, session.isReachable,
           let phoneIsFetching = await askPhone(WatchMessageKey.requestRefresh),
           phoneIsFetching
        {
            var elapsed: TimeInterval = 0
            for (index, delay) in Self.refreshFollowUps.enumerated() {
                // A newer reading arriving any way ends the wait at once.
                while elapsed < delay, !hasNewerReading() {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    elapsed += 1
                }
                if hasNewerReading() { return }
                _ = await askPhone(WatchMessageKey.requestState)
                if hasNewerReading() { return }
                // The first check comes once the phone's fetches have landed; the rest go on
                // without the button showing a refresh.
                if index == 0 { endRefreshShown(id) }
            }
            return
        }

        guard let credentials, credentials.hasDataSource, var fetched = await fetchStandalone(credentials) else { return }
        // Only a newer reading than the one shown replaces it; the phone's alarm stays while its state is fresh.
        guard (fetched.snapshot?.updatedAt ?? .distantPast) > (state?.snapshot?.updatedAt ?? .distantPast) else { return }
        if isPhoneDataFresh {
            fetched.alarm = state?.alarm
        }
        store(fetched)
    }

    /// Longest the refresh button shows a refresh, however long the phone or the network take.
    private static let refreshShownFor: TimeInterval = 10
    /// Which refresh the button is showing, so an older one that finishes late doesn't end a newer one's.
    private var refreshID = 0

    private func endRefreshShown(_ id: Int) {
        if refreshID == id { isRefreshing = false }
    }

    /// Sends a request to the phone and applies the state in its reply. Returns the reply's
    /// `refreshing` flag (true when absent), or nil when the phone didn't answer.
    private func askPhone(_ key: String) async -> Bool? {
        let reply: (refreshing: Bool, state: Data?)? = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            session.sendMessage([key: true], replyHandler: { reply in
                once.resume((reply[WatchMessageKey.refreshing] as? Bool ?? true, reply[WatchState.contextKey] as? Data))
            }, errorHandler: { _ in
                once.resume(nil)
            })
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                once.resume(nil)
            }
        }
        if let data = reply?.state {
            applyFromPhone(data)
        }
        return reply?.refreshing
    }

    /// Fetches from Nightscout or Dexcom when the phone's data is stale and the phone does not answer
    /// or sleeps in LoopFollow Hub mode.
    func refreshIfNeeded() async {
        if pollsForDueReading {
            await refreshWhenReadingDue()
            return
        }
        guard !isPhoneDataFresh else { return }
        if credentials?.phoneSleeps != true, session.activationState == .activated, session.isReachable {
            requestState()
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !isPhoneDataFresh else { return }
        }
        guard let credentials, credentials.hasDataSource else {
            LogManager.shared.log(category: .general, message: "Phone data is stale, but the watch has no data source credentials yet")
            return
        }
        guard Date().timeIntervalSince(lastStandaloneAttempt) >= Self.standaloneInterval else { return }
        guard let fetched = await fetchStandalone(credentials), !isPhoneDataFresh else { return }
        store(fetched)
    }

    /// LF Hub mode: fetches once the next reading is due, and again every few seconds until it has come.
    private func refreshWhenReadingDue() async {
        guard let credentials else { return }
        let shown = state?.snapshot?.updatedAt
        let age = shown.map { Date().timeIntervalSince($0) } ?? .infinity
        guard age >= Self.readingDueAfter else { return }
        // A little under the retry interval, so a timer that fires slightly early still fetches.
        let minimumGap = age < Self.dueRetryUntil ? Self.dueRetryInterval - 5 : Self.standaloneInterval
        guard Date().timeIntervalSince(lastStandaloneAttempt) >= minimumGap else { return }
        guard var fetched = await fetchStandalone(credentials) else { return }
        if isPhoneDataFresh {
            // While the phone's state is recent, only a newer reading replaces it, and the phone's alarm stays.
            // The same reading can differ by a fraction of a second between the phone and the source.
            if let shown, (fetched.snapshot?.updatedAt ?? .distantPast) <= shown.addingTimeInterval(1) { return }
            fetched.alarm = state?.alarm
        }
        store(fetched)
    }

    private func fetchStandalone(_ credentials: WatchCredentials) async -> WatchState? {
        lastStandaloneAttempt = Date()
        do {
            let fetched = try await StandaloneFetcher.fetch(credentials: credentials, base: state)
            LogManager.shared.log(category: .nightscout, message: "Standalone fetch: \(fetched.readings.count) readings")
            return fetched
        } catch {
            LogManager.shared.log(category: .nightscout, message: "Standalone fetch failed: \(error.localizedDescription)")
            return nil
        }
    }

    private nonisolated static let lastInsulinSentKey = "lastInsulinSentAt"

    /// When insulin was last sent from the watch, through the phone or directly.
    /// Set before sending, since a command without a clear reply may still have
    /// gone through.
    nonisolated static var lastInsulinSentAt: Date? {
        UserDefaults.standard.object(forKey: lastInsulinSentKey) as? Date
    }

    /// Sends a command through the phone when it is reachable, otherwise directly.
    /// Falls back to sending directly only when the phone turned out to be out of
    /// reach before the command was delivered; a command that may have reached
    /// the phone is never sent a second time.
    func send(_ action: WatchCommand.Action) async -> WatchCommandReply {
        if action.deliversInsulin {
            UserDefaults.standard.set(Date(), forKey: Self.lastInsulinSentKey)
        }
        if session.activationState == .activated, session.isReachable {
            switch await sendThroughPhone(action) {
            case let .replied(reply): return reply
            case .notDelivered: break
            }
        }
        switch action {
        case .snoozeAlarm, .snoozeAll:
            return WatchCommandReply(success: false, message: "Snoozing needs the iPhone, which is not reachable right now.")
        default:
            break
        }
        guard let credentials, let config = state?.remote else {
            return WatchCommandReply(success: false, message: "iPhone not reachable. Open LoopFollow on the iPhone and keep it near the watch.")
        }
        let reply = await DirectCommandSender.send(action, credentials: credentials, config: config)
        if reply.success {
            followUpDirectCommand(action, credentials: credentials, config: config)
        }
        return reply
    }

    /// The phone did not send this command, so it does not fetch early for it.
    /// The watch fetches a few times itself, even while the phone's last state is
    /// still fresh, and stops at the first fetch that shows the change.
    private func followUpDirectCommand(_ action: WatchCommand.Action, credentials: WatchCredentials, config: WatchRemoteConfig) {
        guard credentials.hasDataSource,
              let arrived = Self.arrivalCheck(for: action, config: config, sentAt: Date())
        else { return }
        let phoneBuiltAtSend = lastPhoneBuiltAt
        directFollowUp?.cancel()
        directFollowUp = Task {
            var elapsed: TimeInterval = 0
            for delay in Self.directFollowUpDelays {
                try? await Task.sleep(nanoseconds: UInt64((delay - elapsed) * 1_000_000_000))
                elapsed = delay
                guard !Task.isCancelled else { return }
                guard var fetched = await fetchStandalone(credentials) else { continue }
                // Once the phone is back, its states take over again; a fetch started
                // before one arrived would replace it with the watch's own.
                guard !Task.isCancelled, lastPhoneBuiltAt == phoneBuiltAtSend else { return }
                // The watch's own fetch has no alarms. While the phone's last state is
                // still fresh, its alarm stays shown, as it would without this fetch.
                if isPhoneDataFresh {
                    fetched.alarm = state?.alarm
                }
                store(fetched)
                if arrived(fetched) {
                    LogManager.shared.log(category: .nightscout, message: "Direct \(action.name) showed up after \(Int(delay)) s")
                    return
                }
            }
        }
    }

    /// True once a fetched state shows what the command changes. A check that never
    /// matches (a partial bolus, a renamed preset) only means every follow-up fetch runs.
    private static func arrivalCheck(for action: WatchCommand.Action, config: WatchRemoteConfig, sentAt: Date) -> ((WatchState) -> Bool)? {
        let sent = sentAt.timeIntervalSince1970
        switch action {
        case let .startOverride(presetID):
            let name = config.overridePresets.first { $0.id == presetID }?.name ?? presetID
            return { $0.snapshot?.override?.contains(name) == true }
        case .cancelOverride:
            return { $0.snapshot.map { $0.override == nil } ?? false }
        case let .startTempTarget(presetID):
            let target = config.tempTargetPresets.first { $0.id == presetID }?.targetMgdl
            return { state in
                guard let current = state.snapshot?.tempTargetMgdl else { return false }
                return target.map { abs(current - $0) < 1 } ?? true
            }
        case .cancelTempTarget:
            return { $0.snapshot.map { $0.tempTargetMgdl == nil } ?? false }
        case let .bolus(units):
            return { $0.boluses.contains { $0.t >= sent - 60 && abs($0.v - units) < 0.01 } }
        case let .meal(carbs, _, _, _, consumedAt):
            guard carbs > 0 else { return { _ in false } }
            let at = consumedAt.timeIntervalSince1970
            return { $0.carbs.contains { abs($0.t - at) < 5 * 60 && abs($0.v - carbs) < 0.5 } }
        case .snoozeAlarm, .snoozeAll:
            return nil
        }
    }

    private enum PhoneSendResult {
        case replied(WatchCommandReply)
        /// WatchConnectivity reported the phone unreachable, so the command never left the watch.
        case notDelivered
    }

    private func sendThroughPhone(_ action: WatchCommand.Action) async -> PhoneSendResult {
        guard let data = try? JSONEncoder().encode(WatchCommand(action: action)) else {
            return .replied(WatchCommandReply(success: false, message: "Could not encode the command."))
        }
        let noReply = WatchCommandReply(
            success: false,
            message: "No reply from the iPhone. The command may still have been sent: check Loop or Trio before trying again."
        )
        return await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            session.sendMessage([WatchCommand.messageKey: data], replyHandler: { reply in
                let result = (reply[WatchCommandReply.messageKey] as? Data)
                    .flatMap { try? JSONDecoder().decode(WatchCommandReply.self, from: $0) }
                once.resume(.replied(result ?? WatchCommandReply(success: false, message: "Unexpected reply from the iPhone.")))
            }, errorHandler: { error in
                once.resume((error as? WCError)?.code == .notReachable ? .notDelivered : .replied(noReply))
            })
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.phoneReplyTimeout) {
                once.resume(.replied(noReply))
            }
        }
    }

    /// Longest wait for the phone's verdict before telling the user it is unknown.
    private static let phoneReplyTimeout: TimeInterval = 30

    /// Lets a WatchConnectivity background task finish once queued data has been delivered.
    func waitForPendingContent() async {
        activate()
        for _ in 0 ..< 40 {
            if session.activationState == .activated, !session.hasContentPending { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    static let backgroundRefreshID = "standalone"

    /// Schedules the next background check for stale phone data.
    func scheduleBackgroundRefresh() {
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: Date().addingTimeInterval(15 * 60),
            userInfo: Self.backgroundRefreshID as NSString
        ) { _ in }
    }

    private func applyFromPhone(_ data: Data) {
        guard var incoming = WatchState.decode(data), incoming.builtAt > lastPhoneBuiltAt else { return }
        // A phone asleep in LF Hub mode, or one that cannot fetch, answers with the readings it last had.
        // When the watch has fetched a newer reading itself, that reading stays: only what the phone alone
        // knows (info rows, statistics, presets, alarm, settings) is taken, and the phone does not count as
        // up to date, so the watch goes on fetching.
        if let shown = state, let shownAt = shown.snapshot?.updatedAt,
           (incoming.snapshot?.updatedAt ?? .distantPast) < shownAt.addingTimeInterval(-1)
        {
            incoming.builtAt = shown.builtAt
            incoming.source = shown.source
            incoming.snapshot = shown.snapshot
            incoming.readings = shown.readings
            incoming.predictions = shown.predictions
            incoming.cone = shown.cone
            incoming.boluses = shown.boluses
            incoming.carbs = shown.carbs
            incoming.remote?.recommendedBolus = shown.remote?.recommendedBolus
            incoming.remote?.recommendedBolusAt = shown.remote?.recommendedBolusAt
            LogManager.shared.log(category: .general, message: "Phone state has an older reading than the watch; kept the watch's")
        } else {
            lastPhoneBuiltAt = incoming.builtAt
        }
        store(incoming)
    }

    private func store(_ incoming: WatchState) {
        guard let encoded = incoming.encoded() else { return }
        let newAlarm = incoming.alarm != nil && incoming.alarm?.id != state?.alarm?.id
        let complicationChanged = Self.complicationKey(incoming) != state.map(Self.complicationKey)
        state = incoming
        WatchStateStore.save(encoded)
        // Widget reloads are budgeted, so only reload when something the complication shows has changed.
        if complicationChanged {
            WidgetCenter.shared.reloadAllTimelines()
        }

        if newAlarm, WKApplication.shared().applicationState == .active {
            WKInterfaceDevice.current().play(.notification)
        }
    }

    private static func complicationKey(_ state: WatchState) -> String {
        let s = state.snapshot
        return "\(s?.updatedAt.timeIntervalSince1970 ?? 0)|\(s?.unit.rawValue ?? "")|\(state.lowMgdl)|\(state.highMgdl)|\(state.colorBGText)"
    }

    private func receiveCredentials(_ data: Data) {
        guard let received = try? JSONDecoder().decode(WatchCredentials.self, from: data) else {
            LogManager.shared.log(category: .general, message: "Could not decode credentials from the phone")
            return
        }
        credentials = received
        WatchKeychain.save(received)
        LogManager.shared.log(category: .general, message: "Credentials received (remote commands: \(received.remote != nil))")
    }

    /// Asks the phone for credentials when the watch has none, e.g. after a reinstall.
    private func requestCredentialsIfMissing() {
        guard credentials == nil, session.activationState == .activated else { return }
        if session.isReachable {
            session.sendMessage([WatchCredentials.requestKey: true], replyHandler: { reply in
                guard let data = reply[WatchCredentials.userInfoKey] as? Data else { return }
                Task { @MainActor in self.receiveCredentials(data) }
            }, errorHandler: nil)
        } else {
            session.transferUserInfo([WatchCredentials.requestKey: true])
        }
    }
}

extension WatchSession: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith _: WCSessionActivationState, error _: Error?) {
        let context = session.receivedApplicationContext[WatchState.contextKey] as? Data
        let reachable = session.isReachable
        Task { @MainActor in
            if let context { self.applyFromPhone(context) }
            self.isReachable = reachable
            self.requestState()
            self.requestCredentialsIfMissing()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isReachable = reachable
            if reachable {
                self.requestState()
                self.requestCredentialsIfMissing()
            }
        }
    }

    nonisolated func session(_: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let data = applicationContext[WatchState.contextKey] as? Data else { return }
        Task { @MainActor in self.applyFromPhone(data) }
    }

    nonisolated func session(_: WCSession, didReceiveMessage message: [String: Any]) {
        guard let credentials = message[WatchCredentials.userInfoKey] as? Data else { return }
        Task { @MainActor in self.receiveCredentials(credentials) }
    }

    nonisolated func session(_: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        let state = userInfo[WatchState.contextKey] as? Data
        let credentials = userInfo[WatchCredentials.userInfoKey] as? Data
        Task { @MainActor in
            if let state { self.applyFromPhone(state) }
            if let credentials { self.receiveCredentials(credentials) }
        }
    }
}

/// Resumes a continuation at most once, from whichever callback comes first.
private final class ResumeOnce<T>: @unchecked Sendable {
    private var continuation: CheckedContinuation<T, Never>?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
