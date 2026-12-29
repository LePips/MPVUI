import Foundation

/// One step down after a cache interruption, one step up only after
/// sustained throughput and buffer headroom. Times use the session clock.
package struct MPVHLSAdaptation {

    package struct Selection: Equatable {

        package let video: Int
        package let audio: Int?
    }

    var detachedVideoID: String?
    private var healthySince: ContinuousClock.Instant?
    private var lastBurst: ContinuousClock.Instant?
    private var lastChange: ContinuousClock.Instant?

    package init() {}

    package mutating func select(
        tracks: [MPVMediaTrack],
        state: MPVPlaybackState,
        newCacheStall: Bool,
        buffer: MPVBufferStatus,
        playbackRate: Double,
        automaticAudio: Bool,
        at now: ContinuousClock.Instant = .now
    ) -> Selection? {
        if state != .playing {
            healthySince = nil
            lastBurst = nil
        }
        guard newCacheStall || state == .playing,
              lastChange.map({ now - $0 >= .seconds(8) }) ?? true,
              let current = tracks.first(where: { $0.type == .video && $0.isSelected && !$0.isExternal }),
              let rate = current.hlsBitrate
        else { return nil }

        // A cache update needs only the nearest compatible rate and whether
        // it identifies a single stream. A closer rate supersedes earlier ties.
        var next: Int64?
        var videoID: Int?
        for track in tracks {
            guard track.type == .video, !track.isExternal, !track.isStillImage,
                  track.codec == current.codec, track.language == current.language,
                  let candidate = track.hlsBitrate,
                  newCacheStall ? candidate < rate : candidate > rate else { continue }

            if let next {
                if candidate == next {
                    videoID = nil
                    continue
                }
                if newCacheStall ? candidate < next : candidate > next {
                    continue
                }
            }
            next = candidate
            videoID = track.mpvID
        }
        guard let next, let videoID,
              !tracks.contains(where: { $0.isSelected && !$0.isExternal && $0.type == .subtitle && $0.hlsBitrate == rate })
        else {
            healthySince = nil
            return nil
        }

        if !newCacheStall {
            // A full cache pauses network reads. Require recent evidence
            // of capacity during a burst, not 20 seconds of continuous I/O.
            guard buffer.bufferedDurationAhead >= .seconds(3), buffer.waitReasons.isEmpty else {
                healthySince = nil
                lastBurst = nil
                return nil
            }

            if Double(buffer.inputRate) * 8 >= Double(next) * max(1, playbackRate) * 1.5 {
                lastBurst = now
            }
            if healthySince == nil {
                healthySince = now
            }
            guard let healthySince, now - healthySince >= .seconds(20),
                  let lastBurst, now - lastBurst <= .seconds(20) else { return nil }
        }

        // A muxed audio track left on the old program would keep both variants
        // downloading. Only move it if the destination has an unambiguous match.
        var audioID: Int?
        if let audio = tracks.first(where: { $0.type == .audio && $0.isSelected && !$0.isExternal }),
           audio.hlsBitrate == rate
        {
            guard automaticAudio else { return nil }

            for track in tracks where track.type == .audio && !track.isExternal && track.hlsBitrate == next &&
                track.language == audio.language && track.title == audio.title && track.codec == audio.codec &&
                track.isCommentary == audio.isCommentary && track.isVisualImpaired == audio.isVisualImpaired &&
                track.isHearingImpaired == audio.isHearingImpaired
            {
                guard audioID == nil else { return nil }

                audioID = track.mpvID
            }
            guard audioID != nil else { return nil }
        }
        healthySince = nil
        lastBurst = nil
        lastChange = now
        return Selection(video: videoID, audio: audioID)
    }
}

extension MPVSession {

    // An automatically chosen rendition can have a concrete mpv track ID. Only
    // explicit selections pin the receiver, regardless of local cache adaptation.
    var allowsAutomaticHLSVideo: Bool {
        latestSnapshot.mediaInformation.container == "hls" && requestedVideoSelection == "auto"
            && fileLocalPlaybackPolicyOverrides.isDisjoint(with: ["vid", "video"])
            && playbackPolicyOverride(for: "hls-bitrate") == nil
    }

    func updateHLSRendition(state: MPVPlaybackState, newCacheStall: Bool) {
        guard configuration.cache.adaptsHLSBitrate, isFileLoaded, hasPlaybackStarted,
              renderTarget != nil, allowsAutomaticHLSVideo else { return }

        let tracks = latestSnapshot.mediaInformation.tracks
        let audioSelection = desiredProperties["aid"] ?? configuration.additionalOptions["aid"] ?? configuration.additionalOptions["audio"]
        var proposed = hlsAdaptation
        guard let change = proposed.select(
            tracks: tracks,
            state: state,
            newCacheStall: newCacheStall,
            buffer: latestSnapshot.buffer,
            playbackRate: latestSnapshot.playbackRate,
            automaticAudio: (audioSelection ?? "auto") == "auto" &&
                fileLocalPlaybackPolicyOverrides.isDisjoint(with: ["aid", "audio"])
        ) else {
            hlsAdaptation = proposed
            return
        }
        guard !isPaused, !isSeeking, !isPlaybackHeldForDisplay, seeks.inFlight == nil,
              let video = tracks.first(where: { $0.type == .video && $0.isSelected }),
              getInt64("current-tracks/video/id") == Int64(video.mpvID)
        else { return }

        if change.audio != nil {
            guard let audio = tracks.first(where: { $0.type == .audio && $0.isSelected }),
                  getInt64("current-tracks/audio/id") == Int64(audio.mpvID) else { return }
        }
        let status = setPropertyImmediately("file-local-options/vid", to: String(change.video))
        guard status >= 0 else {
            publishCommandError(status, context: "Select HLS video")
            return
        }

        if let audio = change.audio {
            let status = setPropertyImmediately("file-local-options/aid", to: String(audio))
            if status < 0 {
                let rollback = setPropertyImmediately("file-local-options/vid", to: String(video.mpvID))
                guard rollback >= 0 else {
                    // The video and audio now belong to different variants. Do
                    // not report a healthy selection or keep adapting this pair.
                    failActivePlayback(.commandFailed(
                        context: "Restore HLS video after audio selection failed",
                        code: rollback,
                        message: mpvErrorMessage(rollback)
                    ))
                    return
                }

                publishCommandError(status, context: "Select HLS audio")
                return
            }
        }
        hlsAdaptation = proposed
    }
}
