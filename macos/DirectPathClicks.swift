import AppKit
import ApplicationServices

// Coordinates in this file are in Quartz screen points (top-left origin).
// The point passed to the recognizer is relative to the captured strip.
private struct TerminalClick {
    let element: AXUIElement
    let window: UUID
    let frame: CGRect
    let strip: CGRect  // integer points, relative to the cmux window
    let point: CGPoint
    let stripPoint: CGPoint
    let text: String

    static func at(_ point: CGPoint, pid: pid_t) -> TerminalClick? {
        let system = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        var owner: pid_t = 0
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid,
              attribute(hit, kAXRoleAttribute) as? String == kAXTextAreaRole,
              attribute(hit, kAXHelpAttribute) as? String == "Terminal content area",
              let windowValue = attribute(hit, kAXWindowAttribute),
              CFGetTypeID(windowValue) == AXUIElementGetTypeID() else { return nil }
        let windowElement = windowValue as! AXUIElement
        let prefix = "cmux.main."
        guard let identifier = attribute(windowElement, kAXIdentifierAttribute) as? String,
              identifier.hasPrefix(prefix), let window = UUID(uuidString: String(identifier.dropFirst(prefix.count))),
              let frame = bounds(hit), let windowFrame = bounds(windowElement),
              frame.contains(point), let text = attribute(hit, kAXValueAttribute) as? String else { return nil }
        let strip = frame.intersection(windowFrame).intersection(
            CGRect(x: frame.minX, y: floor(point.y) - 40, width: frame.width, height: 81))
        // Round inwards so the image contains only this terminal.
        let x = ceil(strip.minX - windowFrame.minX), y = ceil(strip.minY - windowFrame.minY)
        let w = floor(strip.maxX - windowFrame.minX) - x, h = floor(strip.maxY - windowFrame.minY) - y
        guard w > 0, h > 0 else { return nil }
        let location = CGPoint(x: (point.x - windowFrame.minX - x) / w,
                               y: (point.y - windowFrame.minY - y) / h)
        return TerminalClick(element: hit, window: window, frame: frame, strip: CGRect(x: x, y: y, width: w, height: h),
                             point: point, stripPoint: location, text: text)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func bounds(_ element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &p),
              AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }
}

final class DirectPathClicks {
    private weak var ui: FeedbackUI?
    private var monitor: Any?
    private var pressed: TerminalClick?
    private var gesture = UUID()
    private let queue = OperationQueue()

    init(ui: FeedbackUI) {
        self.ui = ui
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged]) {
            [weak self] event in self?.handle(event)
        }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

    func requestAccess() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let trusted = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        ui?.show(trusted ? .complete : .interrupted, trusted ? "パスの1クリックは有効です" : "アクセシビリティで shibuki DevKit を許可してください")
    }

    private func handle(_ event: NSEvent) {
        if event.type == .leftMouseDown { gesture = UUID(); pressed = nil; queue.cancelAllOperations() }
        if event.type == .leftMouseDragged { pressed = nil; return }
        guard event.clickCount == 1,
              event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty,
              let app = NSWorkspace.shared.frontmostApplication, ["com.cmuxterm.app", "com.cmuxterm.app.debug.devkit.preview"].contains(app.bundleIdentifier ?? ""),
              let cg = event.cgEvent, AXIsProcessTrusted() else { pressed = nil; return }
        let p = cg.location
        if event.type == .leftMouseDown {
            pressed = TerminalClick.at(p, pid: app.processIdentifier)
            return
        }
        guard let click = pressed else { return }
        pressed = nil
        guard hypot(p.x - click.point.x, p.y - click.point.y) < 3, let script = ui?.worker else { return }
        let id = gesture, pid = app.processIdentifier
        // A second press cancels the pending single click before it starts work.
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval) { [weak self] in
            guard let self, self.gesture == id, self.stillShowing(click, pid: pid) else { return }
            self.queue.addOperation {
                do {
                    guard let (snapshot, path) = try Self.resolve(click, script: script) else { return }
                    DispatchQueue.main.async {
                        guard self.gesture == id, self.stillShowing(click, pid: pid, rows: snapshot.rows) else { return }
                        self.ui?.run(["--workspace", snapshot.workspace, "container-open-path", "--surface", snapshot.surface,
                                      "--binding", snapshot.binding, "--", path])
                    }
                } catch {
                    DispatchQueue.main.async {
                        if self.gesture == id { self.ui?.show(.interrupted, error.localizedDescription) }
                    }
                }
            }
        }
    }

    private func stillShowing(_ click: TerminalClick, pid: pid_t, rows: [TerminalPaths.SourceRow]? = nil) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = TerminalClick.at(click.point, pid: pid),
              CFEqual(click.element, current.element), click.window == current.window,
              click.frame == current.frame, click.strip == current.strip else { return false }
        guard let rows, click.text != current.text else { return true }
        let before = click.text.components(separatedBy: "\n"), after = current.text.components(separatedBy: "\n")
        func sameLine(_ line: String, _ expected: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces) == expected.trimmingCharacters(in: .whitespaces)
        }
        return !rows.isEmpty && rows.allSatisfy { row in
            before.indices.contains(row.index) && after.indices.contains(row.index)
                && sameLine(before[row.index], row.text) && sameLine(after[row.index], row.text)
        }
    }

    private static func resolve(_ click: TerminalClick, script: URL) throws -> (TerminalPaths, String)? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("devkit-hit-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("line.png")
        let box = click.strip
        let region = [box.minX, box.minY, box.width, box.height].map { String(Int($0)) }.joined(separator: ",")
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [script.path, "container-click-frame", click.window.uuidString, region, file.path, String(Double(click.stripPoint.x)), String(Double(click.stripPoint.y))]
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            throw NSError(domain: "DevKit", code: Int(task.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        guard !data.isEmpty else { return nil }
        let snapshot = try JSONDecoder().decode(TerminalPaths.self, from: data)
        guard snapshot.paths.count == 1, let path = snapshot.paths.first else { return nil }
        return (snapshot, path)
    }
}
