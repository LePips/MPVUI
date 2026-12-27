import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.unit, .subtitles), .serialized)
struct MPVSubtitleQueryLifecycleTests {

    @Test
    func `point replies keep only visible native cues in decoder order with owned strings`() {
        typealias Node = NativeNodeFixture
        let keys = ["start", "end", "text", "track-id"]
        let time = Duration.milliseconds(1001)
        let copy = Node.withString("An overlapping subtitle") { text in
            Node.withList([Node.double(0), Node.double(1.001), text, Node.integer(1)], keys: keys) { ended in
                Node.withList([Node.double(1.001), Node.double(2), text, Node.integer(3)], keys: keys) { starts in
                    Node.withList([Node.double(0), Node.double(2), text, Node.integer(2)], keys: keys) { spans in
                        Node.withList([starts, ended, spans]) { reply in
                            let full = MPVTextSubtitleTimeline.copyReply(reply, at: nil)
                            let point = MPVTextSubtitleTimeline.copyReply(reply, at: time)
                            #expect(full.arrayValue?.count == 3)
                            #expect(MPVTextSubtitleTimeline.snapshot(from: full, at: time)
                                == MPVTextSubtitleTimeline.snapshot(from: point, at: time))
                            return point
                        }
                    }
                }
            }
        }
        #expect(copy.arrayValue?.count == 2)
        let snapshot = MPVTextSubtitleTimeline.snapshot(from: copy, at: time)
        #expect(snapshot?.regions.map { $0.trackID?.mpvID } == [3, 2])
        #expect(snapshot?.regions.first?.text == "An overlapping subtitle")
    }

    @Test
    func `point replies reject invalid native cues outside the requested time`() {
        typealias Node = NativeNodeFixture
        for (start, end, text) in [(0.0, 1.0, ""), (1.0, 1.0, "empty interval"), (0.0, .nan, "bad end")] {
            Node.withString(text) { string in
                Node.withList([Node.double(start), Node.double(end), string], keys: ["start", "end", "text"]) { invalid in
                    Node.withList([invalid]) { reply in
                        #expect(MPVTextSubtitleTimeline.copyReply(reply, at: .seconds(3)) == .none)
                    }
                }
            }
        }
    }

    @Test
    func `query before media is loaded reports a precise recoverable error`() async {
        let engine = MPVSession(configuration: .init()) { _ in }

        do {
            _ = try await engine.textSubtitleSnapshots(for: .init(type: .subtitle, mpvID: 1))

            Issue.record("An unloaded query must fail")
        } catch let error as MPVPlayerError {
            #expect(error == .commandFailed(
                context: "Read text subtitles",
                code: MPV_ERROR_INVALID_PARAMETER.rawValue,
                message: "A loaded text subtitle track is required."
            ))
        } catch { Issue.record("Unexpected error: \(error)") }

        #expect(engine.queue.sync { engine.subtitleQueries.isEmpty && engine.lastState == .idle })
    }

    @Test
    func `cancelled caller never leaves a pending subtitle continuation`() async {
        let engine = MPVSession(configuration: .init()) { _ in }

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await engine.textSubtitleSnapshots(for: .init(type: .subtitle, mpvID: 1))
        }

        do {
            _ = try await task.value

            Issue.record("A cancelled query must throw")
        } catch { #expect(error is CancellationError) }

        #expect(engine.queue.sync { engine.subtitleQueries.isEmpty })
    }

    @Test
    func `targeted cancellation leaves unrelated subtitle queries pending`() async {
        let engine = MPVSession(configuration: .init()) { _ in }
        let selected = MPVOperationCancellation()
        let unrelated = MPVOperationCancellation()
        let (registrations, registered) = AsyncStream<Void>.makeStream()
        defer {
            registered.finish()
        }

        let first = Task {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MPVNodeValue, any Error>) in
                engine.queue.sync {
                    engine.subtitleQueries[1] = .init(cancellation: selected, continuation: continuation)
                    registered.yield(())
                }
            }
        }

        var readiness = registrations.makeAsyncIterator()
        await readiness.next()

        do {
            let result: MPVNodeValue = try await withCheckedThrowingContinuation { continuation in
                engine.queue.sync {
                    engine.subtitleQueries[2] = .init(cancellation: unrelated, continuation: continuation)
                    engine.cancelSubtitleQueries(matching: selected)

                    #expect(engine.subtitleQueries[1] == nil)
                    #expect(engine.subtitleQueries[2] != nil)

                    engine.subtitleQueries.removeValue(forKey: 2)?.continuation.resume(returning: .array([]))
                }
            }

            #expect(result == .array([]))
        } catch {
            Issue.record("Unrelated query was cancelled: \(error)")
        }

        do {
            _ = try await first.value

            Issue.record("Selected query was not cancelled")
        } catch {
            #expect(error is CancellationError)
        }

        #expect(engine.queue.sync { engine.subtitleQueries.isEmpty })
    }
}
