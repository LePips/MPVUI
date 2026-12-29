import CMPV
import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#endif

// Creates, configures, and retires the libmpv handle on the engine queue.
package extension MPVSession {

    private static let wakeupCallback: @convention(c) (UnsafeMutableRawPointer?) -> Void = {
        context in
        guard let context else { return }

        let engine = Unmanaged<WeakBox<MPVSession>>.fromOpaque(context).takeUnretainedValue()
        engine.value?.scheduleEventDrain()
    }

    func shutdown() {
        queue.async { [weak self] in
            self?.closeImmediately()
        }
    }

    /// Retire rendering before the final player owner disappears. Enqueuing a
    /// weak asynchronous shutdown can leave VO work alive through app/test
    /// teardown, after native shader/compiler globals begin destruction.
    func shutdownSynchronously() {
        if DispatchQueue.getSpecific(key: queueKey) == queueValue {
            closeImmediately()
        } else {
            queue.sync { closeImmediately() }
        }
    }

    func createHandle(allowStopped: Bool = false) {
        dispatchPrecondition(condition: .onQueue(queue))

        guard !isClosed, handle == nil, !didRejectNativeOutput, allowStopped || !isStoppedForResourceRelease else { return }

        // Only a replay or a new surface can reactivate a failed load.
        guard !needsSourceLoad || playbackRequestIsActive else { return }

        resetMediaObservations()
        liveConfigurationFailure = nil
        fatalPlaybackError = nil

        guard let newHandle = mpv_create() else {
            failInitialization(.clientCreationFailed, globally: true)
            return
        }

        handle = newHandle

        let contextPointer = Unmanaged.passUnretained(wakeupContext).toOpaque()
        mpv_set_wakeup_callback(newHandle, Self.wakeupCallback, contextPointer)

        // Request diagnostics before initialization so Vulkan/libplacebo's
        // one-time surface enumeration and selected format are observable.
        // Native capability rejection is an internal output contract, even
        // when the host disables public diagnostics. Preserve that preference
        // when forwarding messages below.
        let requestedLogLevel: String =
            if [.none, .fatal, .error, .warning].contains(configuration.logLevel) {
                "info"
            } else {
                configuration.logLevel.rawValue
            }
        _ = mpv_request_log_messages(newHandle, requestedLogLevel)

        do {
            if let renderTarget {
                var windowID = renderTarget.layerAddress

                try check(
                    mpv_set_option(newHandle, "wid", MPV_FORMAT_INT64, &windowID),
                    context: "Set render surface"
                )
            }

            try check(platform.prepareHandle(newHandle), context: "Prepare native session")
            try check(streams.install(on: newHandle), context: "Register seekable media sources")
            try setInitialOption("vo", value: renderTarget == nil ? "null" : platform.videoOutputName(videoOutput))

            for (name, value) in platform.initialOptions(configuration, renderTarget, videoOutput) {
                try setInitialOption(name, value: value)
            }

            for (name, value) in platform.optionalInitialOptions(configuration) {
                let status = mpv_set_option_string(newHandle, name, value)

                if status == MPV_ERROR_OPTION_NOT_FOUND.rawValue {
                    presentationFallbackReason = .unsupportedSubtitleLuminance
                } else {
                    try check(status, context: "Set \(name)")
                }
            }

            try setInitialOption("input-default-bindings", value: "no")
            // mpv expands its window title template on every playback pass, but no window shows it.
            try setInitialOption("title", value: "mpv")
            try setInitialOption("subs-match-os-language", value: "yes")
            try setInitialOption("subs-fallback", value: "yes")

            if configuration.audio.isLevelMeteringEnabled {
                // A native build without metering can still play the media.
                let status = mpv_set_option_string(newHandle, "audio-level-meter", "yes")
                if status != MPV_ERROR_OPTION_NOT_FOUND.rawValue {
                    try check(status, context: "Enable audio level metering")
                }
            }

            // A replacement handle inherits an active PiP presentation.
            // Failure to set this optional route must never fail playback.
            if nativePiPCompositionEnabled {
                _ = mpv_set_option_string(newHandle, "avfoundation-pip-active", "yes")
            }

            if isTextSubtitleInterceptionEnabled {
                try setInitialOption("sub-text-intercept", value: "yes")
            }

            renderingResolution = MPVRenderingOptions.resolve(
                requestedRenderingQuality,
                backend: videoOutput,
                lowPowerMode: platform.lowPowerMode()
            )

            for (name, value) in renderingResolution?.options ?? [:] {
                try setInitialOption(name, value: value)
            }

            if let paths = renderingResolution?.shaderPaths, !paths.isEmpty {
                try check(setShaderPaths(paths, on: newHandle), context: "Set shader paths")
            }

            for (name, value) in MPVRenderingOptions
                .deinterlaceOptions(videoOutput == .nativeSurface ? .init() : configuration.deinterlace)
            {
                try setInitialOption(name, value: value)
            }

            try setInitialOption("cache", value: configuration.cache.mode.rawValue)
            try setInitialOption("demuxer-max-bytes", value: String(configuration.cache.maximumBytes))
            try setInitialOption("demuxer-max-back-bytes", value: String(configuration.cache.maximumBackBytes))

            try setInitialOption(
                "cache-secs",
                value: Self.format(configuration.networkCacheDuration)
            )

            try setInitialOption("cache-pause", value: "yes")

            try setInitialOption(
                "cache-pause-initial",
                value: configuration.initialBufferDuration > .zero ? "yes" : "no"
            )

            try setInitialOption(
                "cache-pause-wait",
                value: Self.format(configuration.initialBufferDuration)
            )

            try setInitialOption("loop-file", value: configuration.isLoopingEnabled ? "inf" : "no")
            try setInitialOption("gapless-audio", value: configuration.audio.gaplessPlayback.rawValue)
            try setInitialOption("prefetch-playlist", value: configuration.audio.prefetchesNextPlaylistEntry ? "yes" : "no")
            try setInitialOption("replaygain", value: configuration.audio.replayGain.rawValue)
            try setInitialOption("volume", value: Self.format(configuration.volume))
            try setInitialOption("speed", value: Self.format(configuration.playbackRate))

            // The Core Animation layer and mpv output descriptions must agree.
            // Extended linear P3 retains EDR values; the sRGB target deliberately
            // makes mpv tone-map HDR on displays where EDR is unavailable.
            if videoOutput == .metal, let renderTarget {
                for (name, value) in Self.colorTargetOptions(for: renderTarget) {
                    try setInitialOption(name, value: value)
                }
            }

            for (name, value) in configuration.additionalOptions
                where !isManagedOption(name) && !(usesAndroidOutput && name == "vd-lavc-o")
            {
                try setInitialOption(name, value: value)
            }

            // Play audio without creating a video window or decoder.
            try setInitialOption("force-window", value: "no")

            if renderTarget == nil {
                try setInitialOption("vid", value: "no")
            }

            try check(mpv_initialize(newHandle), context: "Initialize mpv")
            try check(mpv_hook_add(newHandle, 0, "on_preloaded", 0), context: "Observe available tracks")
            try observeProperties()
        } catch {
            mpv_destroy(newHandle)
            handle = nil
            renderingResolution = nil
            failInitialization(error, globally: true)
            return
        }

        lifecycleDiagnostics.handlesCreated &+= 1

        if let renderTarget {
            publishRenderSurfaceDiagnostic(
                "mpv renderer attached output=\(renderTarget.drawableWidth)x"
                    + "\(renderTarget.drawableHeight) lifecycle=\(lifecycleDiagnostics)"
            )
        }

        startDiagnosticsTimer()
        applyDesiredProperties()
        loadPendingSourceIfPossible()
    }

    /// MoltenVK retires outstanding presentations by briefly assigning 1x1 to
    /// its layer during swapchain destruction. Authorize that native write only
    /// on the retained Metal target while teardown joins the rendering threads.
    @discardableResult
    func withNativeSurfaceRetirement(_ body: () -> Void) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))

        let layer = videoOutput == .metal ? renderTarget?.layerOwner as? any MPVNativeSurfaceOwner : nil
        layer?.beginNativeResizeTransaction()
        defer { layer?.endNativeResizeTransaction() }
        body()

        return layer?.invalidateDrawablePoolAfterNativeTeardown() ?? false
    }

    func destroyHandle(preservePlayback: Bool, alreadyShuttingDown: Bool = false) {
        dispatchPrecondition(condition: .onQueue(queue))
        streams.reset()
        cancelSubtitleQueries()
        cancelExternalTrackRequests(discardingNativeRequest: true)
        for index in externalTracks.indices {
            externalTracks[index].isLoaded = false
        }
        diagnosticsTimer?.cancel()
        diagnosticsTimer = nil
        // Retire an unsent wait before capturing the position for a replacement client.
        if preservePlayback {
            seeks.cancelWaiter()
        } else {
            seeks.reset()
        }

        // A deferred load has no native session to retire. Preserve its
        // pending state across surface changes, but fully clear it on shutdown.
        if handle == nil, preservePlayback {
            return
        }

        if handle != nil, preservePlayback, isFileLoaded || isLoading {
            let destination = seeks.pendingDestination()
                ?? .init(position: getDouble("time-pos").flatMap(Duration.init(mpvSeconds:)) ?? lastPosition, precision: .exact)
            lastPosition = destination.position
            needsSourceLoad = sourceURL != nil
            seeks.prepareLoad(at: destination)

            refreshPauseState()

            snapshotRuntimeProperties()
        }

        if let oldHandle = handle {
            if pendingPreloadHookID != nil {
                // Abort before releasing the hook. Teardown must never start
                // the decoders of an item that was waiting for a surface.
                _ = runCommand(["stop"])
                releasePendingPreload()
            }

            handle = nil
            cancelAudioStartupObservation()
            mpv_set_wakeup_callback(oldHandle, nil, nil)
            mpv_wakeup(oldHandle)

            withNativeSurfaceRetirement {
                if alreadyShuttingDown {
                    mpv_destroy(oldHandle)
                } else {
                    mpv_terminate_destroy(oldHandle)
                }
            }

            lifecycleDiagnostics.handlesDestroyed &+= 1
        }
        equalizer = EqualizerState()
        renderingResolution = nil
        seeks.retireNative()
        seekUptime = nil

        // Canceled async readers may hold security-scoped resources until the
        // native handle has joined its command workers above.
        for url in externalSecurityScopedURLs {
            releaseUnusedExternalAccess(for: url)
        }

        clearTextSubtitleSnapshot()

        isLoading = false
        isFileLoaded = false
        isSeeking = false
        isPausedForCache = false
        isWaitingForAudioOutput = false
        isIdle = true
        hasPlaybackStarted = false
        requestedPlaylistEntryID = nil
        activePlaylistEntryID = nil
        resetPlaylistExpansion()

        if preservePlayback, needsSourceLoad {
            publishState(.loading)
        }

        if !preservePlayback {
            playbackRequestIsActive = false
            isStoppedForResourceRelease = true
            isPaused = true
            shouldAutoPlay = false
            isWaitingForDisplayPreparation = false
            didReachEnd = false
            mediaSource = nil
            sourceArgument = nil
            needsSourceLoad = false
            lastPosition = .zero
            lastDuration = .zero
            lastSeekable = false
            stopSecurityScopedAccess()
            stopExternalSecurityScopedAccess()
            externalTracks.removeAll()
            publishState(.stopped)
        }
    }

    /// libmpv accepts the whole list as a node. This preserves literal path separators and the caller's order.
    func setShaderPaths(_ paths: [String], on handle: OpaquePointer) -> Int32 {
        let strings = paths.map { strdup($0) }
        defer { for pointer in strings {
            free(pointer)
        } }
        guard let count = Int32(exactly: paths.count), !strings.contains(nil) else {
            return MPV_ERROR_NOMEM.rawValue
        }

        var nodes = strings.map { string in
            var node = mpv_node()
            node.format = MPV_FORMAT_STRING
            node.u.string = string
            return node
        }
        return nodes.withUnsafeMutableBufferPointer { buffer in
            var list = mpv_node_list(num: count, values: buffer.baseAddress, keys: nil)
            return withUnsafeMutablePointer(to: &list) { list in
                var node = mpv_node()
                node.format = MPV_FORMAT_NODE_ARRAY
                node.u.list = list
                return mpv_set_property(handle, "glsl-shaders", MPV_FORMAT_NODE, &node)
            }
        }
    }
}
