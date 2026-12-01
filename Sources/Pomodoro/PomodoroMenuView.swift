// PomodoroMenuView.swift
//
// The timer face at the top of the pomodoro menu bar item's menu: the time
// left in large digits, a badge for the phase, a progress bar in the
// phase's color (red for focus, green for a break, grey while paused, like
// the launcher's card), what happens next and the cycle so far. Laid out by
// hand at a fixed size; the progress bar and the badge's background are
// drawn, so they follow light and dark mode.

import Cocoa

/// What the timer face shows. No AppKit, so the self-test checks it.
struct PomodoroMenuContent: Equatable {
    /// "18:42".
    var clock: String
    /// "FOCUS 2 OF 4", "SHORT BREAK", "PAUSED".
    var badge: String
    var tint: PomodoroViewContent.Tint
    /// How much of the phase has gone by, 0 to 1.
    var progress: Double
    /// "Ends at 14:32", "Back to focus at 14:40", "Ready when you are",
    /// "Focus 2 of 4, then a 5 min break".
    var subtitle: String
    /// "●●○○": focus sessions done in this cycle.
    var cycle: String

    /// `phaseLength` is the phase's whole length; `endTime` is its end as
    /// shown, while running. nil while idle (the item is gone then).
    init?(
        state: PomodoroState, remaining: TimeInterval, phaseLength: TimeInterval, completedFocusSessions: Int,
        endTime: String?
    ) {
        guard let phase = state.phase else { return nil }
        let total = Config.pomodoroSessionsBeforeLongBreak
        let done = min(max(0, completedFocusSessions), total)
        let session = min(done + 1, total)
        clock = PomodoroTimer.format(remaining)
        cycle = String(repeating: "●", count: done) + String(repeating: "○", count: total - done)
        progress = phaseLength > 0 ? min(max(1 - remaining / phaseLength, 0), 1) : 0

        let phaseBadge = phase == .focus ? "Focus \(session) of \(total)".uppercased() : phase.name.uppercased()
        // What comes after this phase.
        let next: String
        switch phase {
        case .focus:
            let breakPhase: PomodoroPhase = session >= total ? .longBreak : .shortBreak
            next = "Focus \(session) of \(total), then a \(breakPhase.minutes) min \(breakPhase.noun)"
        case .shortBreak: next = "Short break, then focus \(session) of \(total)"
        case .longBreak: next = "Long break, then a new cycle"
        }

        switch state {
        case .idle:
            return nil
        case .running:
            badge = phaseBadge
            tint = phase.isBreak ? .rest : .focus
            let end = endTime ?? ""
            subtitle = phase == .shortBreak ? "Back to focus at \(end)" : "Ends at \(end)"
        case .paused where state.isWaitingBreak:
            // Not dimmed: it's waiting for a click, not stopped.
            badge = phaseBadge
            tint = .rest
            subtitle = "Ready when you are"
        case .paused:
            badge = "PAUSED"
            tint = .neutral
            subtitle = next
        }
    }
}

@MainActor
extension PomodoroViewContent.Tint {
    /// The phase's color, shared by the launcher's card and the menu.
    var color: NSColor {
        switch self {
        case .neutral: return .secondaryLabelColor
        case .focus: return .systemRed
        case .rest: return .systemGreen
        }
    }
}

final class PomodoroMenuView: NSView {
    static let width: CGFloat = 260
    private static let inset: CGFloat = 14
    private static let barHeight: CGFloat = 4
    private static let badgePadding: CGFloat = 6

    private let clockLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField.areaLabel(size: 10, color: .white, weight: .semibold)
    private let subtitleLabel = NSTextField.areaLabel(size: 12, color: .secondaryLabelColor)
    private let cycleLabel = NSTextField.areaLabel(size: 12, color: .secondaryLabelColor)
    private var shown: PomodoroMenuContent?
    private var badgeRect = NSRect.zero
    private var barRect = NSRect.zero

    #if SELFTEST
        var contentForSelfTest: PomodoroMenuContent? { shown }
    #endif

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 90))
        clockLabel.font = .monospacedDigitSystemFont(ofSize: 30, weight: .light)
        for label in [clockLabel, badgeLabel, subtitleLabel, cycleLabel] {
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Called on every timer tick; lays out again only when a text changed
    /// (most ticks change the clock and the bar).
    func show(_ content: PomodoroMenuContent) {
        guard content != shown else { return }
        let old = shown
        shown = content
        if content.clock != old?.clock { clockLabel.stringValue = content.clock }
        clockLabel.textColor = content.tint == .neutral ? .secondaryLabelColor : .labelColor
        if content.badge != old?.badge || content.subtitle != old?.subtitle || content.cycle != old?.cycle
            || content.clock.count != old?.clock.count
        {
            badgeLabel.stringValue = content.badge
            subtitleLabel.stringValue = content.subtitle
            cycleLabel.stringValue = content.cycle
            layout(content)
        }
        needsDisplay = true
    }

    private func layout(_ content: PomodoroMenuContent) {
        let width = Self.width - Self.inset * 2
        clockLabel.sizeToFit()
        clockLabel.frame.origin = NSPoint(x: Self.inset - 2, y: 8)

        badgeLabel.sizeToFit()
        let badgeHeight = badgeLabel.frame.height + 3
        badgeRect = NSRect(
            x: clockLabel.frame.maxX + 8, y: clockLabel.frame.midY - badgeHeight / 2,
            width: badgeLabel.frame.width + Self.badgePadding * 2, height: badgeHeight)
        badgeLabel.frame.origin = NSPoint(x: badgeRect.minX + Self.badgePadding, y: badgeRect.minY + 1.5)

        barRect = NSRect(x: Self.inset, y: clockLabel.frame.maxY + 6, width: width, height: Self.barHeight)

        cycleLabel.sizeToFit()
        subtitleLabel.sizeToFit()
        let lineY = barRect.maxY + 7
        cycleLabel.frame.origin = NSPoint(x: Self.inset + width - cycleLabel.frame.width, y: lineY)
        subtitleLabel.frame = NSRect(
            x: Self.inset, y: lineY, width: max(0, cycleLabel.frame.minX - 8 - Self.inset),
            height: subtitleLabel.frame.height)
        setFrameSize(NSSize(width: Self.width, height: subtitleLabel.frame.maxY + 8))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let shown else { return }
        let color = shown.tint.color
        NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4).fill(with: color)
        let radius = Self.barHeight / 2
        NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius).fill(with: .separatorColor)
        var fill = barRect
        fill.size.width = (barRect.width * shown.progress).rounded()
        if fill.width > 0 {
            fill.size.width = max(fill.width, Self.barHeight)
            NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill(with: color)
        }
    }
}

extension NSBezierPath {
    fileprivate func fill(with color: NSColor) {
        color.setFill()
        fill()
    }
}
