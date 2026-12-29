import Foundation
import NanoParrotCore

enum MainRunLoop {
    /// Runs modal UI from the run loop itself. `runModal` called from a main-queue or main-actor job keeps the main
    /// queue busy until the alert closes, which blocks the SIGTERM handler and leaves the old process behind.
    static func present(_ body: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated(body)
        }
    }

    static func onSIGTERM(_ handler: @escaping @MainActor () -> Void) -> DispatchSourceSignal {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated(handler) }
        source.resume()
        return source
    }
}

/// Owns the "an update is being installed" state and is the only writer of install progress and failures.
@MainActor
final class UpdateInstallCoordinator {
    typealias ProgressHandler = @Sendable (SelfUpdater.Stage) -> Void
    /// A successful install ends this process, so returning normally means the app failed to exit.
    typealias Install = @Sendable (AvailableUpdate, @escaping ProgressHandler) async throws -> Void

    private(set) var isUpdating = false
    private let publish: @MainActor (UpdateUIState) -> Void
    private let install: Install

    init(publish: @escaping @MainActor (UpdateUIState) -> Void, install: @escaping Install) {
        self.publish = publish
        self.install = install
    }

    @discardableResult
    func start(
        _ update: AvailableUpdate,
        onFailure: @escaping @MainActor (SelfUpdater.Failure) -> Void
    ) -> Task<Void, Never>? {
        guard !isUpdating else { return nil }
        isUpdating = true
        publish(.updating(SelfUpdater.Stage.downloading.statusText))

        // Progress goes through one stream that is drained before the outcome is published,
        // so a late progress callback can never overwrite the failure state.
        let (stages, progress) = AsyncStream.makeStream(of: SelfUpdater.Stage.self)
        let install = self.install
        let work = Task.detached { () -> SelfUpdater.Failure in
            defer { progress.finish() }
            do {
                try await install(update) { progress.yield($0) }
                return .appDidNotExit
            } catch let failure as SelfUpdater.Failure {
                return failure
            } catch {
                return .unexpected(SelfUpdater.describe(error))
            }
        }
        return Task {
            for await stage in stages {
                publish(.updating(stage.statusText))
            }
            let failure = await work.value
            isUpdating = false
            publish(.failed(failure.localizedDescription, fallbackURL: update.url, retryUpdate: update))
            NSLog(
                "module=NanoParrot component=self_updater operation=update status=failed error=%@",
                failure.localizedDescription
            )
            onFailure(failure)
        }
    }
}
