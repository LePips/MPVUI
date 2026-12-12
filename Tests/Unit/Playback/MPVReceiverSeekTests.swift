import CoreMedia
import Foundation
@testable import MPVUI
import Testing

@Suite(.tags(.unit))
struct MPVReceiverSeekTests {

    private typealias Seek = MPVReceiverSeeks

    @Test
    func `only successive in-range paused observations confirm the exact clock`() {
        let sequence = observations(seeking(2, from: 1.6), [1.6, 2, 2, 2, .nan, 2, 2], outsideRange: [2])
        #expect(sequence == [false, false, false, false, false, false, true])
    }

    @Test
    func `pausing after ordinary playback cannot confirm an unacknowledged keyframe seek`() {
        let seek = seeking(9, from: nil, before: .positiveInfinity, after: .positiveInfinity)
        #expect(observations(seek, [1.5, 1.5, 1.5]) == [false, false, false])
    }

    @Test(arguments: [false, true])
    func `relative keyframes must move to the permitted side`(forward: Bool) {
        let seek = seeking(
            6,
            from: forward ? 2 : 10,
            before: forward ? .zero : .positiveInfinity,
            after: forward ? .positiveInfinity : .zero
        )
        let times: [Double] = forward ? [0, 0, 10, 10] : [10, 10, 0, 0]
        #expect(observations(seek, times) == [false, false, false, true])
    }

    @Test
    func `an unacknowledged seek cannot claim an ambiguous earlier landing`() {
        let prior = seeking(9, from: 1)
        let current = seeking(4, from: 1, after: .positiveInfinity, superseding: prior)
        #expect(observations(current, [9, 9, 10, 10]) == [false, false, false, true])
        #expect(observations(seeking(1, from: 1, superseding: prior), [1, 1]) == [false, false])
        #expect(observations(seeking(1, from: 1), [1, 1]) == [false, true])
        let absolute = seeking(4, from: 1, before: .positiveInfinity, after: .positiveInfinity, superseding: prior)
        #expect(observations(absolute, [9, 9, 4, 4]) == [false, false, false, true])
    }

    @Test(arguments: [0.0, 10.0])
    func `an absolute keyframe can settle on either side when its paused clock moved`(keyframe: Double) {
        let seek = seeking(4, from: 1, before: .positiveInfinity, after: .positiveInfinity)
        #expect(observations(seek, [1, 1, keyframe, keyframe]) == [false, false, false, true])
    }

    @Test(arguments: [0.0, 10.0])
    func `an absolute keyframe can land outside a superseded exact seek`(keyframe: Double) {
        let prior = seeking(9, from: 1)
        let current = seeking(4, from: 1, before: .positiveInfinity, after: .positiveInfinity, superseding: prior)
        #expect(observations(current, [9, 9, keyframe, keyframe]) == [false, false, false, true])
    }

    @Test
    func `earlier seeks exclude only their own landing ranges including both boundary ticks`() {
        let first = seeking(2, from: 1)
        let second = seeking(11, from: 1, superseding: first)
        let current = seeking(8, from: 1, before: .positiveInfinity, after: .positiveInfinity, superseding: second)
        let tick = 1.0 / 600
        let times = [2 + tick, 2 + tick, 11 - tick, 11 - tick, 10, 10]
        #expect(observations(current, times) == [false, false, false, false, false, true])
    }

    @Test
    func `rejecting a keyframe seek keeps an overlapping exact seek ambiguous`() throws {
        let exact = seeking(9, from: 1)
        let keyframe = seeking(3, from: 1, before: .positiveInfinity, after: .positiveInfinity, superseding: exact)
        var current = seeking(8, from: 1, before: .positiveInfinity, after: .positiveInfinity, superseding: keyframe)
        #expect(observations(current, [10, 10]) == [false, false])
        let keyframeID = try #require(keyframe.current?.id)
        let retiredCurrent = current.complete(keyframeID, finished: false)
        #expect(!retiredCurrent)
        #expect(observations(current, [9, 9, 10, 10]) == [false, false, false, true])
    }

    @Test
    func `rejecting the newest request cannot erase an older unresolved landing`() throws {
        let older = seeking(9, from: 1)
        var rejected = seeking(3, from: 1, before: .positiveInfinity, after: .positiveInfinity, superseding: older)
        let id = try #require(rejected.current?.id)
        let retiredCurrent = rejected.complete(id, finished: false)
        #expect(retiredCurrent && rejected.current == nil)
        let next = seeking(4, from: 1, before: .positiveInfinity, after: .positiveInfinity, superseding: rejected)
        #expect(observations(next, [9, 9, 10, 10]) == [false, false, false, true])
    }

    private func seeking(
        _ target: Double,
        from origin: Double?,
        before: CMTime = .zero,
        after: CMTime = .zero,
        superseding previous: Seek? = nil
    ) -> Seek {
        var seeks = previous ?? Seek()
        seeks.submit(.init(
            itemID: ObjectIdentifier(Self.self),
            target: target,
            pausedOrigin: origin,
            toleranceBefore: before,
            toleranceAfter: after
        ))
        return seeks
    }

    private func observations(_ seek: Seek, _ times: [Double], outsideRange: Set<Int> = []) -> [Bool] {
        var seek = seek
        return times.enumerated().map { index, time in
            seek.observesLanding(at: outsideRange.contains(index) ? nil : time)
        }
    }
}
