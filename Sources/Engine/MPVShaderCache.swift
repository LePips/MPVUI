import Foundation

/// Stores compiled `gpu-next` shaders between players and launches.
///
/// Compiling them takes most of the time needed to show the first Metal frame.
/// libmpv writes each file atomically and removes old files above its size limit.
enum MPVShaderCache {

    /// A folder in the app's caches directory, or `nil` when that directory is unavailable.
    /// libmpv creates it when the first player renders.
    static let directory: URL? = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        let owner = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName

        return caches?
            .appendingPathComponent(owner, isDirectory: true)
            .appendingPathComponent("org.mpvui.shaders", isDirectory: true)
    }()
}
