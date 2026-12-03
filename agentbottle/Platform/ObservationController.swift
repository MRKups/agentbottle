import Foundation
import Observation

/// Coordinates `withObservationTracking` updates for `@MainActor` AppKit controllers with explicit stop semantics.
@MainActor
final class ObservationController {
    private var continuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]

    func observe(_ render: @escaping @MainActor () -> Void) {
        let token = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuations[token] = continuation

        withObservationTracking {
            render()
        } onChange: {
            continuation.yield()
        }

        tasks[token] = Task { [weak self] in
            for await _ in stream {
                guard !Task.isCancelled else { break }
                guard let self, self.continuations[token] != nil else { break }
                withObservationTracking {
                    render()
                } onChange: {
                    continuation.yield()
                }
            }
            self?.removeToken(token)
        }
    }

    func stop() {
        for continuation in continuations.values {
            continuation.finish()
        }
        continuations.removeAll()
        for task in tasks.values {
            task.cancel()
        }
        tasks.removeAll()
    }

    private func removeToken(_ token: UUID) {
        continuations.removeValue(forKey: token)
        tasks.removeValue(forKey: token)
    }
}
