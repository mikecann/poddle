import Foundation
import Observation

/// One pending user action. Account teardown discards it without committing or restoring it.
@MainActor @Observable
public final class UndoCenter {
    public struct Toast: Identifiable {
        public let id: UUID
        public let verb: String
        public let subject: String
        public let undo: () -> Void
        public let commit: () -> Void
    }

    public private(set) var toast: Toast?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    private let duration: Duration

    public init(duration: Duration = .seconds(5)) { self.duration = duration }

    public func show(_ verb: String, _ subject: String, undo: @escaping () -> Void, commit: @escaping () -> Void = {}) {
        finish()
        let gen = generation
        let next = Toast(id: UUID(), verb: verb, subject: subject, undo: { [weak self] in
            guard self?.generation == gen else { return }
            undo()
        }, commit: { [weak self] in
            guard self?.generation == gen else { return }
            commit()
        })
        toast = next
        timer = Task { [weak self] in
            try? await Task.sleep(for: self?.duration ?? .zero)
            guard !Task.isCancelled, let self, self.toast?.id == next.id else { return }
            self.finish()
        }
    }

    public func undo() {
        timer?.cancel()
        let current = toast
        toast = nil
        current?.undo()
        generation += 1
    }

    public func finish() {
        timer?.cancel()
        let current = toast
        toast = nil
        current?.commit()
        generation += 1
    }

    /// Cancels the timer and invalidates even callbacks retained before the account changed.
    public func discard() {
        timer?.cancel()
        timer = nil
        toast = nil
        generation += 1
    }
}
