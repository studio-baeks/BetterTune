@MainActor
protocol AudioProcessMonitoring: AnyObject {
    var activeApps: [AudioApp] { get }
    var onAppsChanged: (([AudioApp]) -> Void)? { get set }

    /// BetterTune: the alert daemon (systemsoundserverd) while it exists, running or idle. Never in `activeApps`.
    var alertApp: AudioApp? { get }

    func start()
    func stop()
}

extension AudioProcessMonitoring {
    var alertApp: AudioApp? { nil }
}
