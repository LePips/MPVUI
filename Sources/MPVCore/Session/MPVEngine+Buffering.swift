import Foundation

package extension MPVSession {

    enum BufferingPhase {

        case initial
        case seek
        case seekRefill
        case playback
    }

    func applyBufferingPolicy(_ phase: BufferingPhase) {
        bufferingPhase = phase
        let duration = switch phase {
        case .initial: configuration.initialBufferDuration
        case .seek, .seekRefill: configuration.cache.seekBufferDuration ?? configuration.rebufferDuration
        case .playback: configuration.rebufferDuration
        }
        var options = [
            "cache-pause-wait": Self.format(duration),
            "cache-pause-initial": duration > .zero ? "yes" : "no",
        ]

        // A global mutation made after a file-local change can be rolled
        // back by mpv when the previous item unloads.
        if phase == .initial {
            for name in ["cache-secs", "demuxer-readahead-secs", "hls-bitrate"] {
                options[name] = playbackPolicyOverride(for: name)
            }
        }
        for (name, configuredValue) in options {
            let value = playbackPolicyOverride(for: name) ?? configuredValue
            let status = setPropertyImmediately("file-local-options/\(name)", to: value)
            if status < 0 {
                publishCommandError(status, context: "Set \(phase) buffering")
            }
        }
    }

    func retireSeekBuffering() {
        if bufferingPhase == .seek || bufferingPhase == .seekRefill {
            applyBufferingPolicy(.playback)
        }
    }

    func completeBufferingIfReady() {
        // playback-restart can precede the end of the cache pause. A seek
        // also needs its own restart before a stale unpause can end the fill.
        guard bufferingPhase == .initial || bufferingPhase == .seekRefill,
              hasPlaybackStarted, getFlag("paused-for-cache") == false
        else { return }

        applyBufferingPolicy(.playback)
    }

    func updateReadAhead(state: MPVPlaybackState, newCacheStall: Bool = false, sample: MPVBufferStatus? = nil) {
        guard let maximum = configuration.cache.maximumAdaptiveReadAhead,
              configuration.cache.mode != .disabled, handle != nil
        else { return }

        var proposed = adaptiveReadAhead
        let limit = newCacheStall ? getInt64("demuxer-max-bytes") : nil
        guard let target = proposed.update(
            state: state,
            newCacheStall: newCacheStall,
            buffer: sample,
            base: configuration.networkCacheDuration,
            maximum: maximum,
            byteLimit: limit ?? configuration.cache.maximumBytes
        ) else {
            adaptiveReadAhead = proposed
            return
        }
        guard playbackPolicyOverride(for: "cache-secs") == nil,
              playbackPolicyOverride(for: "demuxer-readahead-secs") == nil,
              getString("cache") != "no"
        else { return }

        let status = setPropertyImmediately("file-local-options/cache-secs", to: Self.format(target))
        if status < 0 {
            publishCommandError(status, context: "Adjust cache read-ahead")
        } else {
            adaptiveReadAhead = proposed
        }
    }
}

/// Tracks cache pressure for one loaded source. Uses demuxed bytes per
/// second of media, not network throughput, to estimate the byte ceiling.
package struct MPVAdaptiveReadAhead {

    private var target: Double?
    private var bytesPerSecond: Double?
    private var stableSince: ContinuousClock.Instant?

    package init() {}

    package mutating func update(
        state: MPVPlaybackState,
        newCacheStall: Bool,
        buffer: MPVBufferStatus?,
        base: Duration,
        maximum: Duration,
        byteLimit: Int64,
        at now: ContinuousClock.Instant = .now
    ) -> Double? {
        guard base > .zero, maximum > base, byteLimit > 0 else { return nil }

        let floor = base.seconds
        let current = target ?? floor
        var next = current
        if state == .playing {
            if let buffer, buffer.bufferedDurationAhead >= .seconds(1), buffer.bytesAhead > 0 {
                let rate = Double(buffer.bytesAhead) / buffer.bufferedDurationAhead.seconds
                bytesPerSecond = bytesPerSecond.map { 0.8 * $0 + 0.2 * rate } ?? rate
            }
            if let stableSince, now - stableSince >= .seconds(30) {
                next = max(floor, current / 1.5)
                self.stableSince = now
            } else if stableSince == nil {
                stableSince = now
            }
        } else {
            stableSince = nil
        }
        if newCacheStall {
            let capacity = bytesPerSecond.map { Double(byteLimit) / $0 } ?? maximum.seconds
            next = max(floor, min(current * 1.5, maximum.seconds, capacity))
        }
        guard abs(next - current) > 0.000_001 else { return nil }

        target = next
        return next
    }
}
