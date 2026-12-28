/// mpv's bundled Lua scripts. Only the macOS native library includes Lua, so
/// other platforms report these options as unknown.
///
/// `load-scripts` covers user scripts only. Each bundled script has its own option,
/// and each loaded script keeps a thread and a Lua interpreter for the client's lifetime.
package enum MPVBuiltInScripts {

    /// Turns off overlays and menus. They open through mpv key bindings, which MPVUI disables.
    package static let withoutInterface = [
        "load-commands": "no",
        "load-console": "no",
        "load-context-menu": "no",
        "load-positioning": "no",
        "load-select": "no",
        "load-stats-overlay": "no",
        "osc": "no",
    ]

    /// Also turns off scripts that resolve web pages or apply conditional profiles.
    package static let none = withoutInterface.merging([
        "load-auto-profiles": "no",
        "ytdl": "no",
    ]) { current, _ in current }
}
