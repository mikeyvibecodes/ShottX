import AppKit

@MainActor
final class PendingExports {
    private var count = 0

    func terminationReply(notify: (String) -> Void) -> NSApplication.TerminateReply {
        guard count > 0 || EditorPNGPromise.hasPendingWrites else { return .terminateNow }
        // A destination panel may still need input. Never wait inside AppKit's quit loop.
        notify("Save in progress. Finish or cancel the save, then quit again.")
        return .terminateCancel
    }

    func begin(_ action: String) -> @MainActor () -> Void {
        guard action == "save" || action == "saveAs" else { return {} }
        count += 1
        return { self.count -= 1 }
    }

    // Register synchronously. Quit can arrive before the task's first turn.
    @discardableResult
    func start(
        _ action: String, onError: @escaping @MainActor (Error) -> Void,
        perform: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Never> {
        let finish = begin(action)
        return Task {
            do {
                defer { finish() }
                try await perform()
            } catch { onError(error) }
        }
    }
}
