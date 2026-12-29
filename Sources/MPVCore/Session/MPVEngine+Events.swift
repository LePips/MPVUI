import CMPV
import Dispatch
import Foundation

// Observes properties and drains libmpv events on the engine queue.
package extension MPVSession {

    private enum PropertySnapshot {

        case audio
        case buffer
        case tracks
        case media
    }

    static let observedProperties = [
        "pause",
        "core-idle",
        "idle-active",
        "seeking",
        "paused-for-cache",
        "eof-reached",
        "seekable",
        "duration",
        "time-pos",
        // Cache updates invalidate the whole map. Track selection and A/V
        // reconfiguration invalidate track-list together with its aliases.
        "demuxer-cache-state",
        // Decoder transitions flush earlier snapshots. Observe them before
        // the related track and video invalidations so those share one read.
        "hwdec-current",
        "track-list",
        "media-title",
        "metadata",
        "chapter-list",
        "chapter",
        "video-out-params",
        "video-params",
        "video-dec-params",
        "video-target-params",
        "file-format",
        "file-size",
        "estimated-vf-fps",
        "container-fps",
        "volume",
        "mute",
        "speed",
    ] + audioOutputProperties

    #if canImport(Darwin)
    private static let audioOutputProperties = ["audio-output-waiting"]
    #else
    private static let audioOutputProperties: [String] = []
    #endif

    var isRequestedPlaylistEntryActive: Bool {
        guard playbackRequestIsActive,
              expandedPlaylistEntries.isEmpty || activePlaylistEntryID != nil
        else { return false }

        return Self.nativeDiagnosticMatchesCurrentEntry(requested: requestedPlaylistEntryID, active: activePlaylistEntryID)
    }

    static func nativeDiagnosticMatchesCurrentEntry(requested: Int64?, active: Int64?) -> Bool {
        requested == nil || active == requested
    }

    func observeProperties() throws(MPVPlayerError) {
        guard let handle else { return }

        for (index, property) in Self.observedProperties.enumerated() {
            let format: mpv_format = switch property {
            case "hwdec-current":
                MPV_FORMAT_STRING
            case "idle-active", "paused-for-cache", "audio-output-waiting", "seekable":
                MPV_FORMAT_FLAG
            case "chapter":
                MPV_FORMAT_INT64
            case "time-pos", "duration", "estimated-vf-fps", "container-fps":
                // Scalar observations suppress notifications for unchanged
                // values. Position events also carry the value into Swift.
                MPV_FORMAT_DOUBLE
            case "video-params", "video-dec-params", "video-out-params", "video-target-params":
                // mpv invalidates these maps on every playback tick. Typed
                // observations compare every field and suppress unchanged
                // values, avoiding repeated full media-information snapshots
                // while retaining color metadata and availability changes.
                MPV_FORMAT_NODE
            default:
                MPV_FORMAT_NONE
            }

            let status = native.observe(
                handle,
                UInt64(index + 1),
                property,
                format
            )

            if status < 0 {
                // Missing transport notifications make the clock or waiting state unreliable.
                switch property {
                case "time-pos", "pause", "seeking", "paused-for-cache", "idle-active", "eof-reached", "audio-output-waiting":
                    try check(status, context: "Observe \(property)")
                default:
                    publishCommandError(status, context: "Observe \(property)")
                }
            }
        }

        if isTextSubtitleInterceptionEnabled {
            observeTextSubtitleSnapshot()
        }
    }

    func scheduleEventDrain() {
        // Native callbacks can arrive concurrently or while a drain is in
        // progress. Dispatch merges pending wakeups without allocating one
        // work item per callback, and rearms if more arrive during the handler.
        eventDrainSource.add(data: 1)
    }

    func drainEvents() {
        dispatchPrecondition(condition: .onQueue(queue))
        lifecycleDiagnostics.engineActivity.eventDrainPasses &+= 1

        coalescingPropertySnapshots {
            while let handle {
                guard let eventPointer = mpv_wait_event(handle, 0) else { return }

                let event = eventPointer.pointee

                if event.event_id == MPV_EVENT_NONE {
                    return
                }

                handleEvent(event)
            }
        }
    }

    // A single native update invalidates several properties backed by the same
    // snapshot. Read that snapshot once per burst, before leaving the drain.
    // Reconfiguration and property events invalidate the same snapshots.
    // Lifecycle and command events flush pending work before changing state.
    func coalescingPropertySnapshots(_ body: () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        precondition(!isCoalescingPropertySnapshots)
        isCoalescingPropertySnapshots = true

        defer {
            flushPropertySnapshots()
            isCoalescingPropertySnapshots = false
        }

        body()
    }

    // Consume one borrowed native event on the engine queue. Keeping this
    // boundary separate from polling also lets tests deliver rare/stale events.
    func handleEvent(_ event: mpv_event) {
        dispatchPrecondition(condition: .onQueue(queue))

        switch event.event_id {
        case MPV_EVENT_PROPERTY_CHANGE, MPV_EVENT_VIDEO_RECONFIG, MPV_EVENT_AUDIO_RECONFIG, MPV_EVENT_LOG_MESSAGE:
            break
        default:
            let eventHandle = handle
            flushPropertySnapshots()
            // A failed HLS rollback can retire the client while flushing a
            // cache update. Its borrowed event payload is no longer valid.
            guard handle == eventHandle else { return }
        }

        if event.event_id != MPV_EVENT_NONE {
            lifecycleDiagnostics.engineActivity.nativeEvents &+= 1
        }

        switch event.event_id {
        case MPV_EVENT_HOOK:
            guard let handle, let data = event.data else {
                return
            }

            let hook = data.assumingMemoryBound(to: mpv_event_hook.self).pointee

            if isRequestedPlaylistEntryActive, getFlag("playback-abort") != true {
                pendingPreloadHookID = hook.id
                prepareEqualizerForLoad()
                // Only surface discovery and display matching need metadata
                // before mpv selects tracks and starts the decoders.
                if renderTarget == nil || isWaitingForDisplayPreparation {
                    refreshMediaInformation()
                }
                continuePreloadIfPossible()
            } else {
                // A replacement or stop can overtake delivery of this hook.
                continuePreload(hook.id, on: handle)
            }

        case MPV_EVENT_COMMAND_REPLY:
            if let request = activeExternalTrackRequest, request.id == event.reply_userdata {
                finishExternalTrackRequest(request, status: event.error)
                return
            }
            guard let (query, failure) = removeSubtitleQuery(event.reply_userdata) else {
                return
            }

            if query.cancellation.isCancelled {
                query.continuation.resume(throwing: CancellationError())
            } else if let failure {
                // A demuxer can interpret a failed read as EOF and return a partial timeline.
                query.continuation.resume(throwing: subtitleQueryError(MPV_ERROR_LOADING_FAILED.rawValue, message: failure))
            } else if event.error < 0 {
                query.continuation.resume(throwing: subtitleQueryError(event.error))
            } else if let data = event.data {
                let result = data.assumingMemoryBound(to: mpv_event_command.self).pointee.result
                query.continuation.resume(returning: MPVTextSubtitleTimeline.copyReply(result, at: query.timestamp))
            } else {
                query.continuation.resume(throwing: subtitleQueryError(MPV_ERROR_GENERIC.rawValue))
            }

        case MPV_EVENT_START_FILE:
            lifecycleDiagnostics.startFileEvents &+= 1
            guard playbackRequestIsActive, let data = event.data else {
                return
            }

            let startEvent = data.assumingMemoryBound(to: mpv_event_start_file.self).pointee
            let entryID = startEvent.playlist_entry_id

            if let requestedPlaylistEntryID {
                guard entryID == requestedPlaylistEntryID else { return }
            } else if !expandedPlaylistEntries.isEmpty {
                guard expandedPlaylistEntries.contains(where: { $0.contains(entryID) }) else { return }
            }

            if deferredPlaylistEndStatus != nil {
                deferredPlaylistEndStatus = nil
                // mpv advances between children without submitting a new loadfile.
                resetFileLocalPlaybackPolicyOverrides()
                nativeLoadStart = nil
                seeks.reset(throwing: MPVPlayerError.seekUnavailable)
                cancelExternalTrackRequests()
            }

            cancelSubtitleQueries()
            resetMediaObservations()

            // Native logs from the old item can arrive after load() resets the
            // resolver. Clear them again at the accepted item boundary.
            dolbyVisionResolver.reset()
            requestedPlaylistEntryID = entryID
            activePlaylistEntryID = entryID
            isLoading = true
            isFileLoaded = false
            isSeeking = false
            isPausedForCache = false
            isIdle = false
            didReachEnd = false
            hasPlaybackStarted = false
            fatalPlaybackError = nil
            clearTextSubtitleSnapshot()
            publishState(.loading)

        case MPV_EVENT_FILE_LOADED:
            guard isRequestedPlaylistEntryActive else {
                return
            }

            isLoading = false
            isFileLoaded = true
            isIdle = false
            refreshTiming()
            prepareSeeksAfterLoad()
            refreshBufferWaits()
            refreshBuffer()
            refreshAudioState()
            refreshEqualizer()
            refreshMediaInformation()
            loadPendingExternalTracks()
            refreshTextSubtitleSnapshot()
            refreshState()

        case MPV_EVENT_SEEK:
            guard isRequestedPlaylistEntryActive else {
                return
            }

            restoreSeekOffsetAfterStartup()
            clearTextSubtitleSnapshot()
            isWaitingForAudioOutput = false
            if hasPlaybackStarted {
                nativeLoadStart = nil
                cancelAudioStartupObservation()
            }
            persistEqualizerAdjustments()
            seeks.didSeek()
            seekUptime = DispatchTime.now().uptimeNanoseconds
            isSeeking = true
            publishState(.seeking)

        case MPV_EVENT_PLAYBACK_RESTART:
            guard isRequestedPlaylistEntryActive else {
                return
            }

            restoreSeekOffsetAfterStartup()
            let now = DispatchTime.now().uptimeNanoseconds
            let isFirstRestart = requestedLoadUptime != nil

            if let requestedLoadUptime {
                playbackDiagnostics.startLatencySeconds = Double(now - requestedLoadUptime) / 1_000_000_000
                self.requestedLoadUptime = nil
            }

            if let seekUptime {
                playbackDiagnostics.seekLatencySeconds = Double(now - seekUptime) / 1_000_000_000
                self.seekUptime = nil
            }

            isLoading = false
            isSeeking = false
            isIdle = false
            hasPlaybackStarted = true
            refreshEqualizer()
            if didReachEnd {
                // A restart can precede the EOF flag notification when seeking
                // away from a retained last frame.
                didReachEnd = getFlag("eof-reached") ?? didReachEnd
            }
            if bufferingPhase == .seek, seeks.inFlight?.sawSeek == true {
                bufferingPhase = .seekRefill
            }
            refreshBufferWaits()

            if checkAndroidVideoPresentation() {
                return
            }

            // A restart at EOF can have a selected track and a retained VO.
            let hasFrame = getInt64("video-dec-params/w") != nil && getInt64("video-out-params/w") != nil
            publish(.videoFrame(hasFrame))

            if isDiagnosticsEnabled {
                refreshPlaybackDiagnostics()
                if isFirstRestart {
                    observeAudioStartup()
                }
            } else {
                nativeLoadStart = nil
                publish(.diagnostics(playbackDiagnostics))
            }

            refreshTiming()
            if advanceSeekOnRestart() {
                return
            }
            refreshBuffer()
            refreshTextSubtitleSnapshot()
            refreshState()

            if !lastState.isTerminal {
                publish(.playbackReady(true))
            }

            // FILE_LOADED can publish .paused before a frame exists. A restart
            // also occurs for paused playback after its first frame is ready.
            if let target = seeks.settledDestination(at: lastPosition) {
                if target.precision == .exact, isPaused, lastDuration > .zero, target.position == lastDuration {
                    // mpv can keep the last decoded frame on screen indefinitely while paused.
                    // An explicit seek to the endpoint must retire this item just as natural EOF does.
                    let status = runCommand(["stop", "keep-playlist"])
                    guard status >= 0 else {
                        seeks.cancelWaiter(throwing: MPVPlayerError.seekFailed(code: status, message: mpvErrorMessage(status)))
                        return
                    }

                    finishPlayback(reason: MPV_END_FILE_REASON_EOF)
                } else {
                    completePendingSeek(at: lastPosition)
                }
            }

        case MPV_EVENT_VIDEO_RECONFIG, MPV_EVENT_AUDIO_RECONFIG:
            guard isRequestedPlaylistEntryActive else {
                return
            }

            if !isLoading {
                refreshPropertySnapshot(.tracks)
            }

            if event.event_id == MPV_EVENT_AUDIO_RECONFIG {
                // Audio diagnostics carry a snapshot of the new track selection.
                flushPropertySnapshots()
                refreshEqualizer()
                refreshAudioDiagnostics()
                if hasPlaybackStarted {
                    cancelAudioStartupObservation()
                }
            } else if hasPlaybackStarted {
                // A new video configuration resets native submission counters.
                // Its first sample cannot stand in for the startup sample.
                nativeLoadStart = nil
            }

        case MPV_EVENT_PROPERTY_CHANGE:
            guard let data = event.data else {
                return
            }

            let property = data.assumingMemoryBound(to: mpv_event_property.self).pointee
            if event.reply_userdata == Self.audioStartupObservationID {
                observeAudioClock(MPVNodeValue(copying: property)?.doubleValue)
                return
            }
            let propertyName: String

            if event.reply_userdata > 0, event.reply_userdata <= UInt64(Self.observedProperties.count) {
                propertyName = Self.observedProperties[Int(event.reply_userdata) - 1]
            } else if event.reply_userdata == Self.textSubtitleObservationID {
                propertyName = "sub-text-snapshot"
            } else if let name = property.name {
                propertyName = String(cString: name)
            } else {
                return
            }

            if propertyName == "idle-active", let status = deferredPlaylistEndStatus {
                if MPVNodeValue(copying: property)?.boolValue == true {
                    finishPlayback(reason: status < 0 ? MPV_END_FILE_REASON_ERROR : MPV_END_FILE_REASON_EOF, error: status)
                }

                return
            }

            guard isRequestedPlaylistEntryActive else { return }

            lifecycleDiagnostics.engineActivity.propertyChangeEvents[propertyName, default: 0] &+= 1

            let copiedNode: MPVNodeValue? = switch propertyName {
            case "time-pos", "paused-for-cache", "hwdec-current", "audio-output-waiting",
                 "duration", "seekable", "chapter", "estimated-vf-fps", "container-fps":
                MPVNodeValue(copying: property)
            case "sub-text-snapshot" where isTextSubtitleInterceptionEnabled && !isSeeking:
                MPVNodeValue(copying: property)
            default:
                nil
            }
            handlePropertyChange(propertyName, copiedNode: copiedNode)

        case MPV_EVENT_END_FILE:
            handleEndFile(event)

        case MPV_EVENT_LOG_MESSAGE:
            handleLogMessage(event)

        case MPV_EVENT_QUEUE_OVERFLOW:
            // A property refresh cannot reconstruct START_FILE, FILE_LOADED or
            // the first PLAYBACK_RESTART. Never wait forever or invent readiness.
            if playbackRequestIsActive, !hasPlaybackStarted, isLoading || isFileLoaded {
                failActivePlayback(.eventQueueOverflow)
                return
            }
            cancelAudioStartupObservation()
            nativeLoadStart = nil
            cancelSubtitleQueries()
            seeks.reset(throwing: MPVPlayerError.eventQueueOverflow)
            retireSeekBuffering()
            // Native command replies have reserved queue slots even during overflow.
            cancelExternalTrackRequests()

            publish(
                .error(
                    .eventQueueOverflow,
                    fatal: false
                )
            )

            if playbackRequestIsActive {
                // The last property change for each of these may have been lost.
                refreshPauseState()
                isSeeking = getFlag("seeking") ?? isSeeking
                isIdle = getFlag("idle-active") ?? isIdle
                didReachEnd = getFlag("eof-reached") ?? didReachEnd
                refreshAll()
            }

        case MPV_EVENT_SHUTDOWN:
            // Native quit must retire the same timers, file access, pending
            // work and rendering resources as explicit engine shutdown.
            destroyHandle(preservePlayback: false, alreadyShuttingDown: true)

        default:
            break
        }
    }

    func resetMediaObservations() {
        cancelAudioStartupObservation()
        isWaitingForAudioOutput = false
        isPausedForCache = false
        seeks.retireNative()
        seekUptime = nil
        videoToolboxSessionUsesHardware = nil
        lastContainerFramesPerSecond = nil
        lastEstimatedFramesPerSecond = nil
        seekOffsetAfterStartup = nil
        lastPublishedPaused = nil
        renderingOptionsDirty = true
        publish(.chapter(nil))
        publish(.videoFrame(false))
    }

    func resetPlaylistExpansion() {
        expandedPlaylistEntries.removeAll()
        deferredPlaylistEndStatus = nil
    }

    func endFailedStream() {
        // A paused demuxer can encounter a read-ahead failure long before native EOF.
        finishPlayback(reason: MPV_END_FILE_REASON_ERROR, error: MPV_ERROR_GENERIC.rawValue)
        _ = runCommand(["stop"])
        releasePendingPreload()
    }

    internal func flushPropertySnapshots() {
        let audio = pendingAudioSnapshot
        let buffer = pendingBufferSnapshot
        let media = pendingMediaSnapshot
        let container = pendingContainerSnapshot

        pendingAudioSnapshot = false
        pendingBufferSnapshot = false
        pendingMediaSnapshot = false
        pendingContainerSnapshot = false

        if audio {
            refreshAudioState()
        }
        if buffer {
            refreshBuffer()
        }

        // FILE_LOADED takes a complete snapshot after track selection.
        // A held discovery hook can still receive live selection changes.
        if media, !isLoading || pendingPreloadHookID != nil {
            refreshMediaInformation(reuseContainer: isFileLoaded && !container)
        }
    }

    private func refreshPropertySnapshot(_ snapshot: PropertySnapshot) {
        if isCoalescingPropertySnapshots {
            switch snapshot {
            case .audio: pendingAudioSnapshot = true
            case .buffer: pendingBufferSnapshot = true
            case .tracks: pendingMediaSnapshot = true
            case .media:
                pendingMediaSnapshot = true
                pendingContainerSnapshot = true
            }
        } else {
            switch snapshot {
            case .audio: refreshAudioState()
            case .buffer: refreshBuffer()
            case .tracks: refreshMediaInformation(reuseContainer: isFileLoaded)
            case .media: refreshMediaInformation()
            }
        }
    }

    private func handlePropertyChange(_ name: String, copiedNode: MPVNodeValue? = nil) {
        switch name {
        case "pause", "core-idle", "idle-active", "seeking", "eof-reached",
             "hwdec-current", "sub-text-snapshot":
            // Preserve the snapshot/state ordering around playback, decoder,
            // and semantic-subtitle transitions, even within one native drain.
            flushPropertySnapshots()
        default:
            break
        }

        switch name {
        case "pause":
            refreshPauseState()
            refreshState()

        case "core-idle", "idle-active":
            isIdle = (getFlag("idle-active") ?? getFlag("core-idle")) ?? isIdle
            refreshState()

        case "seeking":
            isSeeking = getFlag(name) ?? isSeeking
            refreshState()

        case "audio-output-waiting":
            let waiting = copiedNode?.boolValue ?? getFlag(name) ?? false
            guard waiting != isWaitingForAudioOutput else { return }

            flushPropertySnapshots()
            isWaitingForAudioOutput = waiting
            refreshState()

        case "paused-for-cache":
            let pausedForCache = copiedNode?.boolValue ?? getFlag(name) ?? isPausedForCache
            // The queued notification may predate a seek. Confirm the live flag before ending its refill.
            completeBufferingIfReady(pausedForCache: getFlag("paused-for-cache"))
            guard pausedForCache != isPausedForCache else { return }

            flushPropertySnapshots()
            isPausedForCache = pausedForCache
            refreshBuffer()
            refreshState()

        case "eof-reached":
            didReachEnd = getFlag(name) ?? didReachEnd
            refreshState()

        case "time-pos":
            lastPosition = (copiedNode?.doubleValue.flatMap(Duration.init(mpvSeconds:)) ?? lastPosition)
                .clampPositiveOrZero

            publishTiming()

        case "seekable":
            lastSeekable = copiedNode?.boolValue ?? getFlag(name) ?? lastSeekable
            publishTiming()

        case "duration":
            lastDuration = (copiedNode?.doubleValue.flatMap(Duration.init(mpvSeconds:)) ?? .zero).clampPositiveOrZero
            publishTiming()

        case "chapter":
            publish(.chapter(copiedNode?.integerValue.flatMap { $0 >= 0 ? Int($0) : nil }))

        case "demuxer-cache-state":
            refreshPropertySnapshot(.buffer)

        case "volume", "mute", "speed":
            // Keep untyped invalidations so even a raw command reversing a
            // just-published setting reconciles the complete audio state.
            refreshPropertySnapshot(.audio)

        case "estimated-vf-fps", "container-fps":
            let previous = lastEstimatedFramesPerSecond ?? lastContainerFramesPerSecond
            let fps = Self.normalizedFrameRate(copiedNode?.doubleValue)

            if name == "container-fps" {
                lastContainerFramesPerSecond = fps
            } else {
                lastEstimatedFramesPerSecond = fps
            }

            let current = lastEstimatedFramesPerSecond ?? lastContainerFramesPerSecond

            if current != previous {
                publish(.frameRate(current))
            }

        case "hwdec-current":
            let selectedDecoder = copiedNode?.stringValue

            if selectedDecoder != playbackDiagnostics.decoder.selectedDecoder {
                // A previous decoder session cannot establish a new selection.
                // A log delivered first already published this same selection.
                videoToolboxSessionUsesHardware = nil
            }

            refreshDecoderDiagnostics(hardwareDecoder: selectedDecoder)
            refreshPropertySnapshot(.tracks)

        case "media-title", "metadata", "chapter-list", "file-format", "file-size":
            refreshPropertySnapshot(.media)

        case "track-list", "video-out-params", "video-params", "video-dec-params", "video-target-params":
            refreshPropertySnapshot(.tracks)
            // Track changes can share the drain's snapshot unless a consumer
            // needs the new selection before the next property or cache update.
            if name == "track-list",
               isTextSubtitleInterceptionEnabled || videoOutput == .nativeSurface || configuration.cache.adaptsHLSBitrate
            {
                flushPropertySnapshots()
                refreshTextSubtitleSnapshot()
                checkAndroidVideoPresentation()
            }

        case "sub-text-snapshot":
            updateTextSubtitleSnapshot(from: copiedNode)

        default:
            break
        }
    }

    private func handleEndFile(_ event: mpv_event) {
        guard playbackRequestIsActive else {
            return
        }
        guard let data = event.data else {
            seeks.reset()
            finishPlayback(reason: MPV_END_FILE_REASON_EOF)
            return
        }

        let endEvent = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
        let entryID = endEvent.playlist_entry_id

        // Commands can outrun callback delivery. Ignore lifecycle events for
        // an entry displaced by a newer typed load instead of publishing a
        // terminal state for the replacement request.
        if let requestedPlaylistEntryID, entryID != requestedPlaylistEntryID {
            if activePlaylistEntryID == entryID {
                activePlaylistEntryID = nil
            }

            return
        }

        if !expandedPlaylistEntries.isEmpty, activePlaylistEntryID != entryID {
            return
        }

        if endEvent.reason == MPV_END_FILE_REASON_REDIRECT {
            seeks.reset()

            let firstID = endEvent.playlist_insert_id
            let count = Int64(endEvent.playlist_insert_num_entries)

            guard firstID > 0, count > 0 else {
                handlePlaylistEntryEnd(status: MPV_ERROR_NOTHING_TO_PLAY.rawValue)
                return
            }

            expandedPlaylistEntries.append(firstID ... firstID + count - 1)
            clearTextSubtitleSnapshot()
            requestedPlaylistEntryID = nil
            activePlaylistEntryID = nil
            isLoading = true
            isFileLoaded = false
            isSeeking = false
            isPausedForCache = false
            isWaitingForAudioOutput = false
            isIdle = false
            publishState(.loading)

            return
        }

        // Typed stop requests publish synchronously after mpv accepts the
        // command, so any STOP that reaches this active-request path belongs
        // to an internal or advanced raw command and must not override state.
        if endEvent.reason == MPV_END_FILE_REASON_STOP {
            return
        }

        if endEvent.reason == MPV_END_FILE_REASON_ERROR || endEvent.reason == MPV_END_FILE_REASON_EOF {
            // The native EOF can race ahead of the queued Swift reader failure.
            if streams.primaryFailure != nil {
                finishPlayback(reason: endEvent.reason, error: endEvent.error)
                return
            }
            for track in externalTracks where track.isLoaded {
                if let message = streams.entry(for: track.url)?.failure, retireFailedExternalTracks(at: track.url, message: message) {
                    return
                }
            }
        }

        if !expandedPlaylistEntries.isEmpty,
           endEvent.reason == MPV_END_FILE_REASON_EOF || endEvent.reason == MPV_END_FILE_REASON_ERROR
        {
            handlePlaylistEntryEnd(status: endEvent.error)
            return
        }

        if endEvent.reason == MPV_END_FILE_REASON_ERROR, videoOutput == .nativeSurface {
            if fallbackFromAndroidNative(reason: "Native surface playback failed; reloaded through GPU output", decoderFailed: true) {
                return
            }

            if usesAndroidOutput {
                publishFatalError(.nativeVideoOutputUnavailable(mpvErrorMessage(endEvent.error)))
                return
            }
        }

        finishPlayback(reason: endEvent.reason, error: endEvent.error)
    }

    private func handlePlaylistEntryEnd(status: Int32) {
        guard !expandedPlaylistEntries.isEmpty else {
            finishPlayback(reason: MPV_END_FILE_REASON_ERROR, error: status)
            return
        }

        // mpv advances past both EOF and unreadable children. The ordered
        // start events and idle observation decide whether playback is done.
        requestedPlaylistEntryID = nil
        activePlaylistEntryID = nil
        deferredPlaylistEndStatus = status
    }

    private func finishPlayback(reason: mpv_end_file_reason, error: Int32 = 0) {
        let failedDuringLoad = !isFileLoaded
        let terminalSeek = seeks.retireNative()
        cancelExternalTrackRequests()

        playbackRequestIsActive = false
        clearTextSubtitleSnapshot()
        requestedPlaylistEntryID = nil
        activePlaylistEntryID = nil
        resetPlaylistExpansion()
        isLoading = false
        isFileLoaded = false
        isSeeking = false
        isPausedForCache = false
        isWaitingForAudioOutput = false
        isIdle = true
        hasPlaybackStarted = false

        // A custom read error can reach libavformat as a short EOF. Keep its diagnostic.
        if reason == MPV_END_FILE_REASON_ERROR || reason == MPV_END_FILE_REASON_EOF,
           let message = streams.primaryFailure
        {
            let code = error < 0 ? error : MPV_ERROR_GENERIC.rawValue
            publishFatalError(failedDuringLoad ? .loadFailed(code: code, message: message) : .playbackFailed(code: code, message: message))
            return
        }

        switch reason {
        case MPV_END_FILE_REASON_EOF:
            seeks.discardExpired()
            if let queued = seeks.queued, lastSeekable {
                reloadCurrentSource(at: queued)
                return
            }
            didReachEnd = true
            lastPosition = lastDuration
            publishTiming()
            publishState(.ended)

            if seeks.reachedEnd(duration: lastDuration, terminal: terminalSeek) {
                completePendingSeek(at: lastPosition)
            } else {
                seeks.reset(throwing: MPVPlayerError.seekUnavailable)
            }

        case MPV_END_FILE_REASON_STOP, MPV_END_FILE_REASON_QUIT:
            seeks.reset()
            publishState(.stopped)

        case MPV_END_FILE_REASON_ERROR:
            publishFatalError(
                failedDuringLoad ? .loadFailed(code: error, message: mpvErrorMessage(error)) :
                    .playbackFailed(code: error, message: mpvErrorMessage(error))
            )

        default:
            break
        }
    }
}
