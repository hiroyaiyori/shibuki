import AppKit

struct TerminalPaths: Decodable {
    struct SourceRow: Decodable {
        let index: Int
        let text: String
    }
    let workspace: String
    let surface: String
    let binding: String
    let paths: [String]
    let rows: [SourceRow]?
}

extension FeedbackUI {
    @objc func pickContainerPath() {
        requestContainerPaths(at: NSEvent.mouseLocation)
    }

    func requestContainerPaths(at point: NSPoint) {
        let request = UUID()
        pathMenuRequest = request
        let script = worker
        show(.waiting, "端末に表示中のパスを確認中…")
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            task.arguments = [script.path, "container-path-menu"]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = pipe
            do {
                try task.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                guard task.terminationStatus == 0 else {
                    let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw NSError(domain: "DevKit", code: Int(task.terminationStatus),
                                  userInfo: [NSLocalizedDescriptionKey: message])
                }
                let snapshot = try JSONDecoder().decode(TerminalPaths.self, from: data)
                DispatchQueue.main.async {
                    guard self.pathMenuRequest == request else { return }
                    self.panel.orderOut(nil)
                    self.choosePath(snapshot, at: point)
                }
            } catch {
                DispatchQueue.main.async {
                    if self.pathMenuRequest == request { self.show(.interrupted, error.localizedDescription) }
                }
            }
        }
    }

    private func choosePath(_ snapshot: TerminalPaths, at point: NSPoint) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = snapshot.paths.isEmpty ? "画面にパス候補がありません" : "コンテナで開くパス"
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        for path in snapshot.paths {
            let item = menu.addItem(withTitle: path, action: #selector(choseContainerPath(_:)), keyEquivalent: "")
            item.toolTip = path
            item.target = self
            item.representedObject = [snapshot.workspace, snapshot.surface, snapshot.binding, path]
        }
        menu.addItem(.separator())
        let manual = menu.addItem(withTitle: "パスを入力…", action: #selector(choseContainerPath(_:)), keyEquivalent: "")
        manual.target = self
        manual.representedObject = [snapshot.workspace, snapshot.surface, snapshot.binding]
        menu.popUp(positioning: nil, at: point, in: nil)
    }

    @objc private func choseContainerPath(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? [String], target.count >= 3 else { return }
        let path: String
        if target.count == 4 {
            path = target[3]
        } else {
            let alert = NSAlert()
            alert.messageText = "コンテナで開くパス"
            alert.informativeText = "絶対パス、または登録ディレクトリからの相対パス"
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 450, height: 24))
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: "開く")
            alert.addButton(withTitle: "キャンセル")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            path = field.stringValue
        }
        run(["--workspace", target[0], "container-open-path", "--surface", target[1],
             "--binding", target[2], "--", path])
    }
}
