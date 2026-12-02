// FineTune/Views/Starter/StarterFlow.swift
import Foundation

/// The screens of the first-run Starter, in order.
enum StarterStep: Int, CaseIterable, Equatable {
    case welcome, permission, importSettings, options, done
}

/// Which step the Starter is on. The FineTune import step only exists when the importer found
/// settings on this Mac.
@MainActor
@Observable
final class StarterFlow {
    enum ImportState: Equatable {
        case ready
        /// Brought over automatically when BetterTune first started.
        case alreadyDone
        case done(lines: [String])
        case failed(message: String)
    }

    let steps: [StarterStep]
    private(set) var index = 0
    var importState: ImportState

    private let importer: () throws -> FineTuneImportSummary

    init(
        importAvailable: Bool,
        alreadyImported: Bool = false,
        importer: @escaping () throws -> FineTuneImportSummary = { throw FineTuneImportError.notFound }
    ) {
        steps = StarterStep.allCases.filter { importAvailable || $0 != .importSettings }
        importState = alreadyImported ? .alreadyDone : .ready
        self.importer = importer
    }

    var step: StarterStep { steps[index] }
    var isFirst: Bool { index == 0 }
    var isLast: Bool { index == steps.count - 1 }

    func next() { if !isLast { index += 1 } }
    func back() { if !isFirst { index -= 1 } }

    func runImport(_ locale: Locale) {
        do {
            importState = .done(lines: try importer().lines(locale))
        } catch {
            importState = .failed(
                message: (error as? FineTuneImportError)?.message(locale) ?? l10n("Something went wrong.", locale)
            )
        }
    }
}

/// Decides when the Starter appears. The flag lives in `AppSettings`, so old settings files
/// (which have no such key) never get it.
enum StarterPolicy {
    /// Call once at launch. A launch with no BetterTune settings file yet is a fresh install.
    @MainActor
    static func prepare(isFirstLaunch: Bool, settings: SettingsManager) {
        if isFirstLaunch { settings.appSettings.starterPending = true }
    }

    @MainActor
    static func shouldShow(settings: SettingsManager) -> Bool {
        settings.appSettings.starterPending
    }
}
