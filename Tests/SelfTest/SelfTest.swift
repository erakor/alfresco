// SelfTest.swift
//
// A runtime self-test, compiled in only with -D SELFTEST (see
// Tests/run-self-tests.sh). `Launcher --self-test <suite>` runs the suite
// inside a real NSApplication, prints a PASS or FAIL line per check and
// exits 0 when everything passed. Release builds contain none of this.
//
// ALFRESCO_SUPPORT_DIR must point at a scratch folder: the self-test build
// uses it instead of ~/Library/Application Support/Launcher, so a run never
// touches the real clipboard history or pomodoro state.

import Cocoa

@MainActor
enum SelfTest {
    private static var passed = 0
    private static var failed = 0

    static func main(suite: String) -> Never {
        guard let directory = ProcessInfo.processInfo.environment["ALFRESCO_SUPPORT_DIR"], !directory.isEmpty else {
            FileHandle.standardError.write(Data("--self-test needs ALFRESCO_SUPPORT_DIR (a scratch folder)\n".utf8))
            exit(2)
        }
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        // Keeps WorkflowStore from creating ~/.config/alfresco/workflows.json.
        if ProcessInfo.processInfo.environment["ALFRESCO_WORKFLOWS"] == nil {
            setenv("ALFRESCO_WORKFLOWS", (directory as NSString).appendingPathComponent("workflows.json"), 1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let runner = SelfTestRunner(suite: suite)
        app.delegate = runner
        withExtendedLifetime(runner) {
            app.run()
        }
        exit(1)
    }

    static func log(_ line: String) {
        // Unbuffered, so a run killed by its timeout still shows its lines.
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        if condition {
            passed += 1
            log("PASS \(name)")
        } else {
            failed += 1
            let detail = detail()
            log("FAIL \(name)" + (detail.isEmpty ? "" : ": \(detail)"))
        }
    }

    static func finish() -> Never {
        log("\(passed) passed, \(failed) failed")
        exit(failed == 0 && passed > 0 ? 0 : 1)
    }

    /// A date from an ISO 8601 string ("2026-01-01T12:00:00Z").
    static func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    /// The Gregorian calendar in Paris, where daylight saving changes on
    /// known days (29 March and 25 October 2026).
    static var paris: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Paris")!
        return calendar
    }

    /// `image` drawn into a bitmap at 2x, like a Retina menu bar. Read it
    /// with `alpha(in:_:_:)`, in points from the top left.
    static func drawAt2x(_ image: NSImage) -> NSBitmapImageRep? {
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * 2), pixelsHigh: Int(image.size.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )
        else { return nil }
        // Two pixels a point; without this the bitmap is twice the size in
        // points and the image fills only a quarter of it. Set before the
        // context is made from the bitmap, which keeps the size it sees then.
        bitmap.size = image.size
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    /// The alpha of a bitmap from `drawAt2x` at (x, y) points from the top
    /// left, -1 outside it.
    static func alpha(in bitmap: NSBitmapImageRep, _ x: Double, _ y: Double) -> Double {
        Double(bitmap.colorAt(x: Int(x * 2), y: Int(y * 2))?.alphaComponent ?? -1)
    }

    /// A file in the scratch folder no other check uses.
    static func scratchFile(_ name: String) -> URL {
        let directory = ClipboardStore.directory.appendingPathComponent("unit", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(name)-\(UUID().uuidString).json")
    }

    /// The same for a view drawn on its own (a menu's custom view).
    static func render(_ view: NSView, as name: String) {
        render(as: name) { view.renderForSelfTest(appearance: $0) }
    }

    /// Writes <name>-light.png and <name>-dark.png in SELFTEST_RENDER_DIR,
    /// when it is set (CI uploads them).
    static func render(as name: String, png: (NSAppearance.Name) -> Data?) {
        guard let folder = ProcessInfo.processInfo.environment["SELFTEST_RENDER_DIR"], !folder.isEmpty else { return }
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let file = URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(suffix).png")
            guard let data = png(appearance) else {
                check("\(name) renders in \(suffix) mode", false)
                continue
            }
            do {
                try data.write(to: file)
                check("\(name) renders in \(suffix) mode", true)
            } catch {
                check("\(name) renders in \(suffix) mode", false, error.localizedDescription)
            }
        }
    }
}

@MainActor
private final class SelfTestRunner: NSObject, NSApplicationDelegate {
    private let suite: String

    init(suite: String) {
        self.suite = suite
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let mode = PomodoroAlert.notificationsAvailableForSelfTest ? "app bundle" : "plain binary"
        SelfTest.log("Self-test \(suite) (\(mode))")
        switch suite {
        case "unit":
            SecurityTests.run()
            PomodoroTests.run()
            PomodoroViewTests.run()
            SystemCommandTests.run()
            LoginItemTests.run()
            MenuBarIconTests.run()
            UsageStatsTests.run()
            StatsTests.run()
            TypedAppPicksTests.run()
            BuiltInTests.run()
            CalendarTests.run()
            TransitTests.run()
            WorkflowCheckTests.run()
            CommandPrefixTests.run()
            WorkflowCardTests.run()
            SuggestionListTests.run()
            SettingsPaneTests.run()
            ClipboardTests.run()
            SnippetTests.run()
            ClipboardSpeedTests.run()
            // These wait for decodes in the background, so the suite
            // finishes once they are done.
            Task {
                await ThumbnailTests.run()
                SelfTest.finish()
            }
            return
        case "perf":
            // Timings only (see PerfTests); finishes once they are printed.
            guard #available(macOS 13, *) else {
                SelfTest.log("The perf suite needs macOS 13 or later (ContinuousClock)")
                exit(2)
            }
            Task {
                await PerfTests.run()
                SelfTest.finish()
            }
            return
        case "relaunch-write":
            PomodoroTests.relaunchWrite()
        case "relaunch-read":
            PomodoroTests.relaunchRead()
        case "menubar-hold":
            // Keeps running so a screenshot can be taken, then exits.
            PomodoroTests.menuBarHold()
            return
        default:
            SelfTest.log("Unknown suite \(suite); use unit, perf, relaunch-write, relaunch-read or menubar-hold")
            exit(2)
        }
        SelfTest.finish()
    }
}

@MainActor
func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    SelfTest.check(name, condition, detail())
}
