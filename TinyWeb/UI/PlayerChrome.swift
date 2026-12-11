import Foundation

// MARK: - Player chrome state (pure)

/// View-local chrome state for the shared TV player: visibility,
/// lock mode, chat overlay and the auto-hide clock. Kept pure so
/// the auto-hide/lock rules are unit-testable without a view.
struct PlayerChromeState: Equatable {
    /// Seconds of no interaction before chrome fades while playing.
    static let autoHideDelay: TimeInterval = 4

    var isLocked = false
    var isChromeVisible = true
    var isChatOpen = false
    var lastInteraction: Date

    init(now: Date = Date()) {
        lastInteraction = now
    }

    mutating func noteInteraction(now: Date = Date()) {
        lastInteraction = now
        if !isLocked { isChromeVisible = true }
    }

    mutating func toggleChrome(now: Date = Date()) {
        guard !isLocked else { return }
        isChromeVisible.toggle()
        // A tap that shows the chrome is an interaction: restart
        // the auto-hide clock, or the (already stale) clock would
        // re-hide the chrome on the auto-hide loop's next tick.
        if isChromeVisible { lastInteraction = now }
    }

    mutating func setLocked(_ locked: Bool, now: Date = Date()) {
        isLocked = locked
        isChromeVisible = !locked
        if !locked { lastInteraction = now }
    }

    /// Chrome fades only while playing, unlocked, chat closed and
    /// not scrubbing, after `autoHideDelay` without interaction.
    /// Paused / standing-by chrome never auto-hides (callers pass
    /// `isPlaying == false` for those states).
    func shouldAutoHide(isPlaying: Bool, isSeeking: Bool, now: Date) -> Bool {
        guard isChromeVisible, isPlaying, !isLocked, !isChatOpen, !isSeeking else { return false }
        return now.timeIntervalSince(lastInteraction) >= Self.autoHideDelay
    }
}

// MARK: - Player start watchdog (pure)

/// Readiness of an `AVPlayerItem`, mirrored without AVFoundation
/// so the not-ready rule stays unit-testable.
enum PlayerItemReadiness: Equatable {
    case unknown
    case readyToPlay
    case failed
}

/// A stream the server accepted can sit in `.unknown` forever:
/// the player never becomes ready, never fails, and the screen
/// stays black with no error. After `timeout` still not ready
/// is a failure the viewer must see, not a silent black screen.
enum PlayerStartWatchdog {
    static let timeout: TimeInterval = 5
    static let notReadyMessage = "Playback never started — the stream did not answer"

    /// True only for the stuck case: not ready, not already
    /// failed (that path reports itself), at or past `timeout`.
    static func shouldReportNotReady(readiness: PlayerItemReadiness, elapsed: TimeInterval) -> Bool {
        readiness == .unknown && elapsed >= timeout
    }

    static func shouldReportNotReady(readiness: PlayerItemReadiness, startedAt: Date, now: Date) -> Bool {
        shouldReportNotReady(readiness: readiness, elapsed: now.timeIntervalSince(startedAt))
    }

    /// One log line naming the broken hop: the error's domain
    /// and code plus the failing URL's path (never the full URL,
    /// which carries the stream token).
    static func failureLog(domain: String, code: Int, urlPath: String) -> String {
        "TV player item error domain=\(domain) code=\(code) path=\(urlPath.isEmpty ? "/" : urlPath)"
    }
}

// MARK: - Skip math (pure)

/// Skip/seek clamping for the ±10s/+30s transport and scrub paths.
enum PlayerSeekMath {
    /// `current + delta` clamped to [0, runtime]; a non-positive or
    /// non-finite runtime clamps only at 0.
    static func clampedSkip(current: Double, delta: Double, runtime: Double) -> Double {
        guard current.isFinite else { return 0 }
        let target = current + delta
        guard runtime.isFinite, runtime > 0 else { return max(target, 0) }
        return min(max(target, 0), runtime)
    }

    /// Same clamp over whole seconds for the published position.
    static func clampedSkip(current: UInt64, delta: Int64, runtime: UInt64) -> UInt64 {
        let target = Int64(current) + delta
        if target <= 0 { return 0 }
        if runtime > 0, UInt64(target) > runtime { return runtime }
        return UInt64(target)
    }
}

// MARK: - Track menu model (pure)

/// One row of a captions/audio menu. `optionIndex == nil` is the
/// captions-only "Off" row (selecting it selects no option).
struct TrackMenuEntry: Equatable, Identifiable {
    var title: String
    var isSelected: Bool
    var optionIndex: Int?

    var id: String { optionIndex.map { "opt-\($0)" } ?? "off" }
}

enum TrackMenuKind {
    case captions // offers an extra "Off" row
    case audio    // no "Off" row
}

/// Builds menu rows from a media selection group's display names
/// and maps a chosen row back to a group option index (nil = Off).
enum TrackMenuModel {
    static func entries(kind: TrackMenuKind, optionNames: [String], selectedIndex: Int?) -> [TrackMenuEntry] {
        var rows: [TrackMenuEntry] = []
        if kind == .captions {
            rows.append(TrackMenuEntry(title: "Off", isSelected: selectedIndex == nil, optionIndex: nil))
        }
        for (index, name) in optionNames.enumerated() {
            rows.append(TrackMenuEntry(title: name, isSelected: selectedIndex == index, optionIndex: index))
        }
        return rows
    }

    /// The group option index to select for `entry`; nil means
    /// "select nothing" (captions Off).
    static func selection(for entry: TrackMenuEntry) -> Int? {
        entry.optionIndex
    }
}
