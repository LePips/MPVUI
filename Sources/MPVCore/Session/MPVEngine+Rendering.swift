import CMPV
import Dispatch
import Foundation

// Attaches render surfaces and applies live size and color changes.
package extension MPVSession {

    private static let sdrReferenceWhiteNits = 203.0

    private var isRendererIdleWithoutSource: Bool {
        sourceURL == nil && !needsSourceLoad && !isLoading && !playbackRequestIsActive
    }

    static func colorTargetOptions(for target: MPVRenderTarget) -> [(String, String)] {
        let options = target.colorConfiguration?.options ?? colorTargetOptions(
            usesExtendedDynamicRange: target.usesExtendedDynamicRange,
            outputHeadroom: target.outputHeadroom
        )

        // Linear EDR is an intermediate signal for Apple's compositor, not a
        // display with an assumed SDR contrast. mpv uses 1e-7 nits for `inf`.
        // Apply to explicit color configurations too, and clear it on SDR return.
        return options + [("target-contrast", target.usesExtendedDynamicRange ? "inf" : "auto")]
    }

    static func colorTargetOptions(
        usesExtendedDynamicRange: Bool,
        outputHeadroom: Double
    ) -> [(String, String)] {
        usesExtendedDynamicRange ? [
            ("target-prim", "display-p3"),
            ("target-trc", "linear"),
            ("target-peak", formatTargetPeak(targetPeakNits(forOutputHeadroom: outputHeadroom))),
        ] : [
            ("target-prim", "bt.709"),
            ("target-trc", "srgb"),
            ("target-peak", "auto"),
        ]
    }

    static func targetPeakNits(forOutputHeadroom headroom: Double) -> Double {
        sdrReferenceWhiteNits * (headroom.isFinite ? max(1, headroom) : 1)
    }

    private static func isValidDrawableExtent(width: Int, height: Int) -> Bool {
        width > 1
            && height > 1
            && width <= Int(Int32.max)
            && height <= Int(Int32.max)
    }

    private static func formatTargetPeak(_ nits: Double) -> String {
        guard nits.isFinite else { return String(Int(sdrReferenceWhiteNits)) }

        let boundedNits = clamped(nits, to: sdrReferenceWhiteNits ... 10000)
        return String(Int(boundedNits.rounded()))
    }

    func setVideoShaders(_ sources: [MPVRenderingQuality.ShaderSource]) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            guard self.videoOutput == .metal || self.videoOutput == .gpu else {
                if !sources.isEmpty {
                    self.publishShaderError(MPV_ERROR_UNSUPPORTED.rawValue, message: "Video shaders require GPU output.")
                }
                return
            }

            let chain = MPVRenderingOptions.ShaderChain(sources)
            if let issue = chain.issues.first {
                self.publishShaderError(MPV_ERROR_INVALID_PARAMETER.rawValue, message: issue)
                return
            }
            if let handle = self.handle {
                let status = self.setShaderPaths(chain.paths, on: handle)
                guard status >= 0 else {
                    self.publishShaderError(status, message: self.mpvErrorMessage(status))
                    return
                }

                self.renderingResolution?.shaderChain = chain
            }

            // A previous raw change-list or set may have saved a string for replay.
            // The typed order now owns the list, including after a handle is recreated.
            self.commandMutatedOptions = self.commandMutatedOptions.filter { !MPVOptionOwnership.isShaderList($0) }
            self.desiredProperties = self.desiredProperties.filter { !MPVOptionOwnership.isShaderList($0.key) }
            self.requestedRenderingQuality.shaderSources = sources
            self.renderingOptionsDirty = true
            self.publishGlobally(.videoShaders(sources))
            self.refreshPlaybackDiagnostics()
        }
    }

    func attach(to target: MPVRenderTarget) {
        queue.async { [weak self] in
            guard let self, !self.isClosed, !self.didRejectNativeOutput else {
                return
            }

            if self.usesAndroidOutput {
                if let previous = self.renderTarget, previous.layerAddress == target.layerAddress {
                    self.renderTarget = target
                    self.refreshMediaInformation()
                    return
                }

                if self.handle != nil {
                    self.destroyHandle(preservePlayback: true)
                }

                self.renderTarget = target

                self.videoOutput = self.didFallbackFromAndroidNative ? .gpu : MPVAndroidOutputPolicy.output(
                    self.configuration,
                    display: target.displayCapabilities,
                    renderingQuality: self.requestedRenderingQuality
                )

                self.createHandleForSurface()

                return
            }

            if self.renderTarget == nil, self.handle != nil {
                self.attachVideoOutput(to: target)
                return
            }

            if let currentTarget = self.renderTarget, currentTarget.layerAddress == target.layerAddress {
                if self.handle != nil {
                    self.updateRenderTargetImmediately(target, previous: currentTarget)
                    return
                }

                // A failed initialization remains stable until the surface is
                // explicitly detached/re-activated or its configuration
                // changes. SwiftUI updates must not spin retrying the same
                // failing libmpv context.
                if self.fatalPlaybackError != nil, currentTarget.matchesSurfaceConfiguration(target) {
                    return
                }
            }

            if self.handle != nil {
                self.destroyHandle(preservePlayback: true)
            }

            self.renderTarget = target
            self.outputHeadroom = max(1, target.outputHeadroom)
            self.createHandleForSurface()
        }
    }

    func resizeRenderTargetAndWait(
        width: Int,
        height: Int,
        forLayerAddress layerAddress: Int64,
        force: Bool = false,
        live: Bool = false
    ) async -> Bool {
        guard Self.isValidDrawableExtent(width: width, height: height) else { return false }

        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: false)
                    return
                }

                continuation.resume(
                    returning: self.resizeRenderTargetImmediately(
                        width: width,
                        height: height,
                        forLayerAddress: layerAddress,
                        force: force,
                        live: live
                    )
                )
            }
        }
    }

    /// The native fence stops submissions and drains GPU work before main changes
    /// the layer. Native rendering never synchronously dispatches to main.
    func beginColorUpdate(forLayerAddress address: Int64) -> Bool {
        queue.sync { beginColorUpdateImmediately(forLayerAddress: address) }
    }

    /// Applies the new contract and resumes rendering without blocking the caller.
    /// During playback the renderer answers each native request once per video frame.
    /// The fence stays closed until this finishes, and frames already on screen
    /// keep the color space they were presented with. Later work on the queue,
    /// including another update or a detach, runs after it.
    func finishColorUpdate(target: MPVRenderTarget) {
        queue.async { [weak self] in
            self?.finishColorUpdateImmediately(target: target)
        }
    }

    /// Follows display brightness, which changes neither the layer's drawables nor
    /// its geometry. The current target keeps its size because a queued resize may
    /// already have replaced the one the caller observed.
    func updateBrightness(target: MPVRenderTarget) {
        queue.async { [weak self] in
            guard let self, !self.isClosed, let current = self.renderTarget,
                  current.layerAddress == target.layerAddress else { return }

            let updated = target.replacingDrawableSize(width: current.drawableWidth, height: current.drawableHeight)

            // Without a renderer there is nothing to suspend, and the options apply when it starts.
            if !current.matchesSurfaceConfiguration(updated),
               self.beginColorUpdateImmediately(forLayerAddress: updated.layerAddress)
            {
                self.finishColorUpdateImmediately(target: updated)
            } else {
                self.updateRenderTargetImmediately(updated, previous: current)
            }
        }
    }

    func renderOutputSize() async -> MPVRenderOutputSize? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self,
                      let values = self.getNode("osd-dimensions")?.mapValue,
                      let widthValue = values["w"]?.integerValue,
                      let heightValue = values["h"]?.integerValue,
                      let width = Int(exactly: widthValue),
                      let height = Int(exactly: heightValue),
                      width > 0,
                      height > 0
                else {
                    continuation.resume(returning: nil)
                    return
                }

                continuation.resume(
                    returning: MPVRenderOutputSize(
                        width: width,
                        height: height
                    )
                )
            }
        }
    }

    func detach(fromLayerAddress layerAddress: Int64) {
        queue.async { [weak self] in
            self?.detachImmediately(fromLayerAddress: layerAddress)
        }
    }

    func detachSynchronously(fromLayerAddress layerAddress: Int64) {
        if DispatchQueue.getSpecific(key: queueKey) == queueValue {
            detachImmediately(fromLayerAddress: layerAddress)
        } else {
            queue.sync {
                detachImmediately(fromLayerAddress: layerAddress)
            }
        }
    }

    /// Retires whichever render target is still owned by the engine before a
    /// different surface token is allowed to touch its host layer.
    func detachCurrentRenderTargetSynchronously() {
        if DispatchQueue.getSpecific(key: queueKey) == queueValue {
            detachCurrentRenderTargetImmediately()
        } else {
            queue.sync {
                detachCurrentRenderTargetImmediately()
            }
        }
    }

    private func beginColorUpdateImmediately(forLayerAddress address: Int64) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard colorUpdateLayerAddress == nil, renderTarget?.layerAddress == address else { return false }

        colorUpdateHasNativeFence = false

        // An initialized handle without any current or pending item has no
        // VO/GPU submissions to drain. Preserve its future output contract
        // now; a loading item must acquire the real native fence instead.
        guard handle != nil, !isRendererIdleWithoutSource else {
            colorUpdateLayerAddress = address
            return true
        }
        guard videoOutput == .metal,
              setPropertyImmediately("external-surface-update", to: "yes") >= 0 else { return false }

        colorUpdateLayerAddress = address
        colorUpdateHasNativeFence = true

        return true
    }

    private func finishColorUpdateImmediately(target: MPVRenderTarget) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard colorUpdateLayerAddress == target.layerAddress else { return }

        defer {
            colorUpdateLayerAddress = nil

            let hadNativeFence = colorUpdateHasNativeFence

            colorUpdateHasNativeFence = false

            if hadNativeFence, handle != nil {
                let status = setPropertyImmediately("external-surface-update", to: "no")

                if status < 0 {
                    liveConfigurationFailure = "external-surface-update"
                    publishCommandError(status, context: "Resume color-managed surface")
                }
            }
        }

        guard let previous = renderTarget, previous.layerAddress == target.layerAddress else { return }

        updateRenderTargetImmediately(target, previous: previous)
    }

    private func createHandleForSurface() {
        if needsSourceLoad, !playbackRequestIsActive {
            replayCurrentSource()
        } else {
            createHandle()
        }
    }

    private func publishShaderError(_ code: Int32, message: String) {
        publishGlobally(.error(.commandFailed(context: "Set video shaders", code: code, message: message), fatal: false))
    }

    private func updateRenderTargetImmediately(_ target: MPVRenderTarget, previous: MPVRenderTarget) {
        guard !previous.matches(target) else { return }

        let changedColor = !previous.matchesSurfaceConfiguration(target)

        renderTarget = target
        outputHeadroom = target.outputHeadroom

        // A stopped handle is retired. Save the new surface description for
        // replay without sending properties to an unavailable native client.
        guard handle != nil else { return }

        if videoOutput == .sampleBuffer,
           previous.drawableWidth != target.drawableWidth || previous.drawableHeight != target.drawableHeight
        {
            _ = setPropertyImmediately("avfoundation-osd-display-width", to: String(target.drawableWidth))
            _ = setPropertyImmediately("avfoundation-osd-display-height", to: String(target.drawableHeight))
        }

        if videoOutput == .metal {
            if changedColor {
                liveConfigurationFailure = nil

                let options = Self.colorTargetOptions(for: target)

                for (name, value) in options {
                    let status = setPropertyImmediately(name, to: value)

                    if status < 0 {
                        liveConfigurationFailure = name
                        publishCommandError(status, context: "Update render color target \(name)")
                    }
                }

                lifecycleDiagnostics.liveColorUpdates &+= 1
            }

            if previous.drawableWidth != target.drawableWidth
                || previous.drawableHeight != target.drawableHeight
                || previous.usesExtendedDynamicRange != target.usesExtendedDynamicRange
                || previous.colorConfiguration?.pixelFormat != target.colorConfiguration?.pixelFormat
            {
                // The embedding property synchronously
                // reaches VOCTRL_EXTERNAL_RESIZE, including equal extents when
                // a color-space change needs a fresh swapchain description.
                let resized = resizeRenderTargetImmediately(
                    width: target.drawableWidth,
                    height: target.drawableHeight,
                    forLayerAddress: target.layerAddress,
                    force: true
                )

                if !resized {
                    liveConfigurationFailure = "external-surface-size"
                }
            }
        }

        refreshMediaInformation()
    }

    @discardableResult
    private func resizeRenderTargetImmediately(
        width: Int,
        height: Int,
        forLayerAddress layerAddress: Int64,
        force: Bool = false,
        live: Bool = false
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))

        guard Self.isValidDrawableExtent(width: width, height: height),
              let currentTarget = renderTarget,
              currentTarget.layerAddress == layerAddress
        else { return false }

        if !force,
           currentTarget.drawableWidth == width,
           currentTarget.drawableHeight == height
        {
            return true
        }

        guard handle != nil else {
            // Keep the latest geometry so a subsequently created handle starts
            // with the current drawable dimensions.
            renderTarget = currentTarget.replacingDrawableSize(width: width, height: height)
            return true
        }

        let layer = currentTarget.layerOwner as? any MPVNativeSurfaceOwner

        let status: Int32 = {
            layer?.beginNativeResizeTransaction()
            defer { layer?.endNativeResizeTransaction() }

            return setPropertyImmediately(
                live ? "external-surface-size-live" : "external-surface-size",
                to: "\(width)x\(height)"
            )
        }()

        if status >= 0 {
            renderTarget = currentTarget.replacingDrawableSize(width: width, height: height)
            lifecycleDiagnostics.surfaceResizeCommands &+= 1

            publishRenderSurfaceDiagnostic(
                "mpv resize trigger accepted=\(width)x\(height) "
                    + "lifecycle=\(lifecycleDiagnostics)"
            )

            return true
        }

        publishCommandError(status, context: "Resize Metal render surface")

        return false
    }

    private func detachImmediately(fromLayerAddress layerAddress: Int64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard renderTarget?.layerAddress == layerAddress else { return }

        detachCurrentRenderTargetImmediately()
    }

    private func detachCurrentRenderTargetImmediately() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard renderTarget != nil else { return }

        if videoOutput == .sampleBuffer {
            outputHeadroom = 1
        }

        if isFileLoaded, getInt64("current-tracks/audio/id") == nil {
            // Preserve the position until a view attaches.
            destroyHandle(preservePlayback: true)

            if videoOutput == .sampleBuffer {
                // Keep the video's metadata for reattachment, but drop the
                // display route as soon as the inline renderer is gone.
                var media = latestSnapshot.mediaInformation
                let hdr = media.hdr
                media.hdr = hdrStatus(
                    source: hdr.source,
                    decoded: hdr.decoded,
                    videoOutputInput: hdr.videoOutputInput,
                    output: hdr.output,
                    removingDisplay: true
                )
                publish(.media(media))
            }
            renderTarget = nil
            isLoading = needsSourceLoad
            return
        }

        if handle != nil, playbackRequestIsActive {
            // Release video while keeping audio playback running.
            if let selection = getString("vid") {
                if configuration.cache.adaptsHLSBitrate, latestSnapshot.mediaInformation.container == "hls",
                   requestedVideoSelection == "auto"
                {
                    hlsAdaptation.detachedVideoID = selection
                } else {
                    desiredProperties["vid"] = selection
                }
            }

            var status: Int32 = 0

            withNativeSurfaceRetirement {
                status = setPropertyImmediately("vid", to: "no")

                if status >= 0 {
                    status = setPropertyImmediately("vo", to: "null")
                }
            }

            if status < 0 {
                // Destroy the client before its surface is released.
                destroyHandle(preservePlayback: true)
            }
        } else {
            destroyHandle(preservePlayback: true)
        }

        renderTarget = nil

        if needsSourceLoad, playbackRequestIsActive {
            createHandle()
        }

        refreshMediaInformation()
    }

    private func attachVideoOutput(to target: MPVRenderTarget) {
        dispatchPrecondition(condition: .onQueue(queue))

        // Enabling video replaces mpv's position source. An outstanding seek
        // still owns the destination when we realign audio and video.
        let currentPosition = isRequestedPlaylistEntryActive ? getDouble("time-pos").flatMap(Duration.init(mpvSeconds:)) : nil
        let destination = seeks.pendingDestination()
            ?? .init(position: (currentPosition ?? lastPosition).clampPositiveOrZero, precision: .exact)

        renderTarget = target
        outputHeadroom = target.outputHeadroom

        do {
            // Configure the surface before enabling video.
            try check(setPropertyImmediately("wid", to: String(target.layerAddress)), context: "Attach render surface")

            if videoOutput == .sampleBuffer {
                for (name, value) in [
                    ("avfoundation-osd-layer", target.osdLayerAddress ?? 0),
                    ("avfoundation-osd-display-width", Int64(target.drawableWidth)),
                    ("avfoundation-osd-display-height", Int64(target.drawableHeight)),
                ] {
                    try check(setPropertyImmediately(name, to: String(value)), context: "Attach native subtitle surface")
                }
            }

            if videoOutput == .metal {
                try check(
                    setPropertyImmediately("external-surface-size", to: "\(target.drawableWidth)x\(target.drawableHeight)"),
                    context: "Set render surface size"
                )

                for (name, value) in Self.colorTargetOptions(for: target) {
                    try check(setPropertyImmediately(name, to: value), context: "Set render color target \(name)")
                }
            }

            try check(
                setPropertyImmediately("vo", to: platform.videoOutputName(videoOutput)),
                context: "Enable video output"
            )

            let selection = requestedVideoSelection
            if !needsSourceLoad, selection == "auto", let variant = hlsAdaptation.detachedVideoID {
                try check(setPropertyImmediately("file-local-options/vid", to: variant), context: "Restore HLS video")
            } else {
                try check(setPropertyImmediately("vid", to: selection), context: "Restore video selection")
            }
            hlsAdaptation.detachedVideoID = nil

            if !needsSourceLoad,
               getInt64("current-tracks/video/id") != nil,
               getInt64("current-tracks/audio/id") != nil,
               getFlag("seekable") == true
            {
                // Track selection initializes video without restarting audio.
                // Reset both decoders and clocks together so queued audio cannot
                // run ahead of the newly attached video. FILE_LOADED may still
                // be queued even though native track selection has completed.
                seeks.enqueue(destination)

                if isFileLoaded {
                    applyDeferredSeek()
                }
            }

            continuePreloadIfPossible()
            loadPendingSourceIfPossible()
            refreshMediaInformation()
        } catch {
            failInitialization(error, globally: false)
        }
    }
}
