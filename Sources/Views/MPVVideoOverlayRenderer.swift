import Combine
import MPVCore
import SwiftUI

/// Rasterizes only the overlay. mpv continues to decode and schedule video.
/// Keeps at most one submission in flight and combines intermediate invalidations.
@MainActor
final class MPVVideoOverlayRenderer {

    @MPVMainActorResource
    private var renderer: ImageRenderer<AnyView>
    @MPVMainActorResource
    private var content: AnyView
    private let submit: @MainActor (MPVVideoOverlayBitmap?) async -> Bool
    private let availabilityChanged: @MainActor (Bool) -> Void
    @MPVMainActorResource
    private var observation: AnyCancellable?
    private var renderTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var isDirty = false
    private var isInvalidated = false
    private var contentNeedsUpdate = true
    private var isConfiguringRenderer = false
    private var size: CGSize = .zero
    private var displayScale: CGFloat = 1
    private var rasterScale: CGFloat = 1

    init(
        content: AnyView,
        submit: @escaping @MainActor (MPVVideoOverlayBitmap?) async -> Bool,
        availabilityChanged: @escaping @MainActor (Bool) -> Void
    ) {
        let renderer = ImageRenderer(content: content)
        renderer.isOpaque = false
        self.renderer = renderer
        self.content = content
        self.submit = submit
        self.availabilityChanged = availabilityChanged

        observation = renderer.objectWillChange.sink { [weak self] in
            // ImageRenderer is main-actor isolated and sends synchronously.
            // Our own configuration changes already belong to this render.
            MainActor.assumeIsolated {
                guard let self, !self.isConfiguringRenderer else { return }

                self.setNeedsRender()
            }
        }
    }

    nonisolated deinit {
        renderTask?.cancel()
        retryTask?.cancel()
        performMainActorCleanup { [_observation, _renderer, _content] in
            _observation.release()
            _renderer.release()
            _content.release()
        }
    }

    func updateContent(_ content: AnyView) {
        self.content = content
        contentNeedsUpdate = true
        setNeedsRender()
    }

    func updateSize(_ proposedSize: CGSize, displayScale: CGFloat = 2, rasterSize: CGSize? = nil) {
        guard proposedSize.width.isFinite,
              proposedSize.height.isFinite,
              proposedSize.width > 0,
              proposedSize.height > 0,
              displayScale.isFinite,
              displayScale > 0
        else {
            return
        }

        // Supersample the overlay for cleaner text after native composition and
        // PiP downscaling. Match the bitmap's 2048-pixel allocation limit.
        let supersampling: CGFloat = 2
        var scale = min(displayScale * supersampling, 2048 / max(proposedSize.width, proposedSize.height))

        if let rasterSize,
           rasterSize.width.isFinite,
           rasterSize.height.isFinite,
           rasterSize.width > 0,
           rasterSize.height > 0
        {
            scale = min(
                scale,
                supersampling * max(
                    rasterSize.width / proposedSize.width,
                    rasterSize.height / proposedSize.height
                )
            )
        }

        guard proposedSize != size || displayScale != self.displayScale || scale != rasterScale else {
            return
        }

        if proposedSize != size {
            size = proposedSize
            contentNeedsUpdate = true
        }

        // Keep SwiftUI's layout pixel grid stable as PiP resolution changes.
        self.displayScale = displayScale
        rasterScale = scale
        setNeedsRender()
    }

    func invalidate() {
        isInvalidated = true
        observation = nil
        renderTask?.cancel()
        retryTask?.cancel()
        renderTask = nil
    }

    private func updateRendererConfiguration() {
        isConfiguringRenderer = true
        defer { isConfiguringRenderer = false }

        if renderer.proposedSize.width != size.width || renderer.proposedSize.height != size.height {
            renderer.proposedSize = ProposedViewSize(size)
        }
        if renderer.scale != displayScale {
            renderer.scale = displayScale
        }

        guard contentNeedsUpdate else { return }

        contentNeedsUpdate = false
        // A proposal alone lets intrinsic-size content shrink the bitmap, which
        // mpv would then stretch across the entire video frame.
        renderer.content = AnyView(content.frame(width: size.width, height: size.height))
    }

    private func setNeedsRender() {
        guard !isInvalidated, size.width > 0, size.height > 0 else {
            return
        }

        retryTask?.cancel()
        retryTask = nil
        isDirty = true
        guard renderTask == nil else {
            return
        }

        renderTask = Task { @MainActor [weak self] in
            // Deferring lets SwiftUI settle the change that invalidated the image.
            await Task.yield()

            // Submissions are serial. Reuse their pixel storage within a burst
            // and release it as soon as this task goes idle.
            var storage = Data()
            while let self,
                  !self.isInvalidated,
                  !Task.isCancelled,
                  self
                      .isDirty
            {
                self.isDirty = false
                // A burst replaces only the pending value. Rebuild SwiftUI's
                // render tree once, after the latest content and size settle.
                self.updateRendererConfiguration()

                // Draw directly into CPU-owned storage. This does not depend
                // on a visible UIKit view or a foreground window snapshot.
                var bitmap: MPVVideoOverlayBitmap?

                self.renderer
                    .render(rasterizationScale: self.rasterScale) { size, draw in
                        bitmap = MPVVideoOverlayBitmap(size: size, scale: self.rasterScale, storage: &storage, draw: draw)
                    }

                let accepted = await self
                    .submit(bitmap)

                guard !self.isInvalidated, !Task.isCancelled else {
                    return
                }

                let available = bitmap != nil && accepted
                self.availabilityChanged(available)

                // The VO may be between items, temporarily out of buffers, or
                // waiting for geometry. A static overlay has no future change
                // notification to trigger another attempt.
                if !available, !self.isDirty, !self.isInvalidated {
                    self.retryTask = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                        self?.retryTask = nil
                        self?.setNeedsRender()
                    }
                }

                // Bound rapidly changing overlays to 30 updates/sec. Video is
                // still scheduled independently at its original frame rate.
                do {
                    try await Task.sleep(for: .milliseconds(34))
                } catch {
                    return
                }
            }

            self?.renderTask = nil
        }
    }
}
