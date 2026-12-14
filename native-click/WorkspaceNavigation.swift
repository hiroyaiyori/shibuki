
// DevKit navigation uses the same workspace and surface identities as cmux shortcuts.
import SwiftUI
import Bonsplit
import CmuxCloud

enum DevKitNavigation {
    static let defaultEnabled = true
    static let preferenceKey = "devkitVerticalSurfaceTabs"
    static let selectionColor = Color(.sRGB, red: 86.0 / 255, green: 180.0 / 255, blue: 138.0 / 255)

    static func isEnabled(defaults: UserDefaults) -> Bool {
        defaults.object(forKey: preferenceKey) as? Bool ?? defaultEnabled
    }

    // Carry the formerly independent lower-left tool selection into the native right rail once.
    static func migrateSidebarTools(defaults: UserDefaults) {
        guard isEnabled(defaults: defaults), !defaults.bool(forKey: "nmuxSidebarToolsMovedRight") else { return }
        let hiddenKey = RightSidebarTabPreferences.hiddenKey
        if let hidden = defaults.stringArray(forKey: hiddenKey) {
            defaults.set(hidden.filter { $0 != "files" && $0 != "sessions" }, forKey: hiddenKey)
        }
        let toolsWereVisible = defaults.object(forKey: "nmuxFileTreeVisible") as? Bool ?? true
        if toolsWereVisible {
            defaults.set(true, forKey: "fileExplorer.isVisible")
            let previousMode = defaults.string(forKey: "nmuxLowerSidebarTab")
            defaults.set(previousMode == "vault" ? "sessions" : "files", forKey: "rightSidebar.mode")
        }
        defaults.set(true, forKey: "nmuxSidebarToolsMovedRight")
    }

    static func paneTitle(index: Int) -> String {
        String(format: String(localized: "devkit.navigation.pane", defaultValue: "Pane %lld"), index + 1)
    }
}

struct DevKitNavigationToggle: View {
    @AppStorage(DevKitNavigation.preferenceKey) private var enabled = DevKitNavigation.defaultEnabled

    var body: some View {
        Toggle(String(localized: "devkit.navigation.layout", defaultValue: "Workspaces on Top, Tabs on Left"), isOn: $enabled)
    }
}

struct DevKitPinTabCommand: View {
    var body: some View {
        Button("タブのピン留めを切り替える") {
            guard let window = NSApp.keyWindow, window.attachedSheet == nil,
                  let workspace = AppDelegate.shared?.contextForMainWindow(window)?.tabManager.selectedWorkspace,
                  let id = workspace.focusedPanelId else { return }
            DevKitPreviews.shared.togglePin(id, in: workspace)
        }
        .keyboardShortcut("p", modifiers: [.command, .option])
    }
}

struct DevKitWorkspaceStrip: View {
    @ObservedObject var tabManager: TabManager
    let leftVisible: Bool
    let rightVisible: Bool
    let toggleLeft: () -> Void
    let toggleRight: () -> Void
    let showTerminals: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            DevKitSidebarButton(isLeft: true, isVisible: leftVisible, action: toggleLeft)
            GeometryReader { viewport in
                let inset: CGFloat = 6
                let available = viewport.size.width - 2 * inset
                let width = min(220, max(128, (available / CGFloat(max(1, tabManager.tabs.count))).rounded(.down)))
                ScrollViewReader { scroll in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            ForEach(tabManager.tabs) { workspace in
                                DevKitWorkspaceButton(
                                    workspace: workspace,
                                    width: width,
                                    selected: workspace.id == tabManager.selectedTabId,
                                    select: {
                                        showTerminals()
                                        tabManager.selectWorkspace(workspace)
                                    },
                                    close: { tabManager.closeWorkspaceWithConfirmation(workspace) }
                                )
                                .id(workspace.id)
                            }
                        }
                        .padding(.horizontal, inset)
                    }
                    .onChange(of: tabManager.selectedTabId, initial: true) { _, id in
                        if let id { scroll.scrollTo(id) }
                    }
                }
            }
            Button {
                showTerminals()
                AppDelegate.shared?.performNewWorkspaceAction(tabManager: tabManager, debugSource: "devkit.workspaceStrip")
            } label: {
                Image(systemName: "plus").frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .help(String(localized: "menu.file.newWorkspace", defaultValue: "New Workspace"))
            .accessibilityLabel(String(localized: "menu.file.newWorkspace", defaultValue: "New Workspace"))
            DevKitSidebarButton(isLeft: false, isVisible: rightVisible, action: toggleRight)
        }
        .frame(height: 34)
        .padding(.horizontal, 5)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct DevKitSidebarButton: View {
    let isLeft: Bool
    let isVisible: Bool
    let action: () -> Void

    var body: some View {
        let name = isLeft ? "左サイドバー" : "右サイドバー"
        let label = name + (isVisible ? "を閉じる" : "を開く")
        let shortcut: KeyboardShortcutSettings.Action = isLeft ? .toggleSidebar : .toggleRightSidebar
        Button(action: action) {
            Image(systemName: isLeft ? "sidebar.left" : "sidebar.right")
                .foregroundStyle(isVisible ? DevKitNavigation.selectionColor : Color.secondary)
                .frame(width: 30, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityIdentifier(isLeft ? "nmux.toggleLeftSidebar" : "nmux.toggleRightSidebar")
        .help(shortcut.tooltip(label))
    }
}

private struct DevKitWorkspaceButton: View {
    @ObservedObject var workspace: Workspace
    let width: CGFloat
    let selected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        let title = workspace.customTitle ?? workspace.title
        Button(action: select) {
            HStack(spacing: 5) {
                if workspace.isPinned { Image(systemName: "pin.fill").font(.caption2) }
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 10)
            .frame(width: width, height: 33)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fontWeight(selected ? .semibold : .regular)
        .foregroundStyle(selected ? Color.primary : Color.secondary)
        .background {
            if selected { Rectangle().fill(DevKitNavigation.selectionColor.opacity(0.20)) }
        }
        .overlay(alignment: .bottom) {
            if selected { Rectangle().fill(DevKitNavigation.selectionColor).frame(height: 3) }
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(Color.primary.opacity(0.35))
                .frame(width: 1).padding(.vertical, 4).allowsHitTesting(false)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
        .contextMenu {
            if workspace.remoteConfiguration?.transport == .ssh {
                Button("コンテナを開く…") { select(); DevKitContainerGroups.shared.choose(workspace) }
                Divider()
            }
            Button(String(localized: "menu.file.closeWorkspace", defaultValue: "Close Workspace"), action: close)
        }
    }
}

struct DevKitSurfaceSidebar: View {
    @ObservedObject var workspace: Workspace
    let newTab: () -> Void
    let focus: (UUID) -> Void
    let closeTab: (UUID) -> Void
    @ObservedObject var groups = DevKitContainerGroups.shared
    @ObservedObject private var previews = DevKitPreviews.shared
    @State private var collapsed: Set<DevKitTabGroup.ID> = []
    @State private var lastFocused: [DevKitTabGroup.ID: UUID] = [:]
    @State private var choosingRemoteServer = false

    var body: some View {
        let sections = groups.tabGroups(in: workspace)
        let focused = workspace.focusedPanelId
        let activeGroup = focused.flatMap { id in sections.first { $0.panels.contains(id) }?.id }
        let title = workspace.customTitle ?? workspace.title
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(verbatim: title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
                    .help(title)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 31)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(sections) { group in
                            groupSection(group, active: group.id == activeGroup)
                        }
                    }
                    .padding(6)
                }
                .onChange(of: focused, initial: true) { _, id in
                    if let id, let activeGroup {
                        lastFocused[activeGroup] = id
                        collapsed.remove(activeGroup)
                        scroll.scrollTo(id)
                    }
                }
                .onChange(of: activeGroup) { _, group in
                    if let group, let focused {
                        lastFocused[group] = focused
                        collapsed.remove(group)
                        scroll.scrollTo(focused)
                    }
                }
            }
            Divider()
            if workspace.remoteConfiguration?.transport == .ssh {
                Button { groups.choose(workspace) } label: {
                    Label(groups.busy.contains(workspace.id) ? "コンテナを確認中…" : "コンテナを開く…", systemImage: "shippingbox")
                        .modifier(DevKitConnectionRow())
                }
                .buttonStyle(.plain).disabled(groups.busy.contains(workspace.id))
            } else if workspace.canHostLocalTerminal {
                Button { choosingRemoteServer = true } label: {
                    Label("リモートサーバを開く…", systemImage: "server.rack")
                        .modifier(DevKitConnectionRow())
                }
                .buttonStyle(.plain)
                .disabled(!ManagedRemoteConnectionsPolicy.isEnabled)
                .sheet(isPresented: $choosingRemoteServer) {
                    DevKitRemoteServerSheet { request in
                        CmuxSSHURLProcessLauncher.shared.start(request: request, preferredWindow: workspace.owningTabManager?.window)
                    }
                }
            }
            Button(action: newTab) {
                Label(String(localized: "sidebar.browserStack.newTab", defaultValue: "New Tab"), systemImage: "plus")
                    .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func groupSection(_ group: DevKitTabGroup, active: Bool) -> some View {
        let controller = workspace.bonsplitController
        let panes = controller.allPaneIds
        let closed = collapsed.contains(group.id)
        HStack(spacing: 5) {
            Button {
                if closed { collapsed.remove(group.id) } else { collapsed.insert(group.id) }
            } label: {
                Image(systemName: closed ? "chevron.right" : "chevron.down")
                    .font(.caption2).frame(width: 18, height: 28).contentShape(Rectangle())
            }
            .accessibilityLabel(group.title + (closed ? "を展開" : "を折りたたむ"))
            Button {
                collapsed.remove(group.id)
                let previous = lastFocused[group.id].flatMap { group.panels.contains($0) ? $0 : nil }
                if let id = previous ?? group.panels.first { focus(id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: group.id == .host ? "server.rack" : "shippingbox")
                        .foregroundStyle(active ? DevKitNavigation.selectionColor : Color.secondary)
                    Text(verbatim: group.title).lineLimit(2).help(group.title)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(.isHeader)
            .accessibilityAddTraits(active ? .isSelected : [])
        }
        .font(.system(size: 14, weight: .bold))
        .buttonStyle(.plain)
        .padding(.horizontal, 5)
        .background {
            RoundedRectangle(cornerRadius: 5)
                .fill(active ? DevKitNavigation.selectionColor.opacity(0.20) : Color.primary.opacity(0.07))
        }
        if !closed {
            ForEach(group.panels, id: \.self) { panel in
                if let tab = workspace.surfaceIdFromPanelId(panel), let pane = workspace.paneId(forPanelId: panel) {
                    let visible = controller.selectedTabId(inPane: pane) == tab
                    let paneLabel = visible && panes.count > 1
                        ? panes.firstIndex(of: pane).map { DevKitNavigation.paneTitle(index: $0) } : nil
                    DevKitSurfaceRow(controller: controller, tabID: tab, visible: visible,
                        focused: workspace.focusedPanelId == panel, paneLabel: paneLabel,
                        graph: groups.hasGraphIcon(workspace, panel: panel),
                        temporary: previews.temporary.contains(panel),
                        pin: { previews.pin(panel, in: workspace) },
                        select: { focus(panel) })
                        .padding(.leading, 8)
                        .id(panel)
                        .contextMenu {
                            if previews.temporary.contains(panel) {
                                Button("タブにピン留め") { previews.pin(panel, in: workspace) }
                            }
                            if workspace.layoutMode != .canvas, !workspace.isRemoteTmuxMirror,
                               controller.tabIds(inPane: pane).count > 1 {
                                Button("右に並べて表示") {
                                    _ = workspace.splitPaneMovingTab(pane, orientation: .horizontal, movingTab: tab,
                                        insertFirst: false, focusIntent: .activateMovedTab)
                                }
                                Button("下に並べて表示") {
                                    _ = workspace.splitPaneMovingTab(pane, orientation: .vertical, movingTab: tab,
                                        insertFirst: false, focusIntent: .activateMovedTab)
                                }
                            }
                            Button(String(localized: "menu.file.closeTab", defaultValue: "Close Tab")) { closeTab(panel) }
                        }
                }
            }
        }
    }
}

private struct DevKitConnectionRow: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .contentShape(Rectangle())
    }
}

private struct DevKitRemoteServerSheet: View {
    let connect: (CmuxSSHURLRequest) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var destination = ""
    @FocusState private var inputFocused: Bool

    static func request(for input: String) -> CmuxSSHURLRequest? {
        let target = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let authority = target.lowercased().hasPrefix("ssh://") ? String(target.dropFirst(6)) : target
        let delimiters = CharacterSet(charactersIn: "/?#").union(.whitespacesAndNewlines)
        guard !authority.isEmpty, authority.rangeOfCharacter(from: delimiters) == nil,
              let url = URL(string: "ssh://" + authority),
              case .success(let request) = CmuxSSHURLRequest.parse(url) else { return nil }
        return request
    }

    var body: some View {
        let request = Self.request(for: destination)
        VStack(alignment: .leading, spacing: 12) {
            Text("リモートサーバを開く").font(.headline)
            TextField("SSH の接続名 または user@host", text: $destination)
                .accessibilityLabel("SSH 接続先")
                .focused($inputFocused)
            HStack {
                Spacer()
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("接続") {
                    guard let request, ManagedRemoteConnectionsPolicy.isEnabled else { return }
                    dismiss()
                    connect(request)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(request == nil || !ManagedRemoteConnectionsPolicy.isEnabled)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { inputFocused = true }
    }
}

private struct DevKitSurfaceRow: View {
    let controller: BonsplitController
    let tabID: TabID
    let visible: Bool
    let focused: Bool
    let paneLabel: String?
    let graph: Bool
    let temporary: Bool
    let pin: () -> Void
    let select: () -> Void

    var body: some View {
        if let tab = controller.tab(tabID) {
            HStack(spacing: 2) {
                Button(action: select) {
                    HStack(spacing: 7) {
                        if graph {
                            DevKitBranchGlyph().frame(width: 16, height: 16).accessibilityHidden(true)
                        } else {
                            Image(systemName: temporary ? "eye" : (tab.icon ?? (tab.kind == "browser" ? "globe" : "rectangle.on.rectangle")))
                                .frame(width: 16)
                        }
                        Text(verbatim: tab.title).italic(temporary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        if let paneLabel { Text(verbatim: paneLabel).font(.caption2).foregroundStyle(.secondary) }
                        if tab.isPinned { Image(systemName: "pin.fill").font(.caption2) }
                        if tab.isDirty || tab.showsNotificationBadge {
                            Circle().fill(tab.showsNotificationBadge ? Color.accentColor : Color.secondary)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.callout.weight(focused ? .medium : .regular))
                .background {
                    if focused || visible {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(DevKitNavigation.selectionColor.opacity(focused ? 0.20 : 0.08))
                    }
                }
                .overlay(alignment: .leading) {
                    if focused { Capsule().fill(DevKitNavigation.selectionColor).frame(width: 3, height: 16) }
                }
                .accessibilityAddTraits(visible ? .isSelected : [])
                .help(temporary ? "一時プレビュー · " + tab.title : tab.title)
                if temporary {
                    Button(action: pin) { Image(systemName: "pin") }
                        .buttonStyle(.plain).padding(.trailing, 5)
                        .help("タブにピン留め（⌘⌥P）").accessibilityLabel("タブにピン留め")
                }
            }
        }
    }
}

/// A short commit lane with a fork and three commit nodes.
private struct DevKitBranchGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let scale = min(size.width, size.height) / 16
            ctx.scaleBy(x: scale, y: scale)
            var lanes = Path()
            lanes.move(to: CGPoint(x: 4, y: 4))
            lanes.addLine(to: CGPoint(x: 4, y: 12))
            lanes.move(to: CGPoint(x: 4, y: 11))
            lanes.addQuadCurve(to: CGPoint(x: 12, y: 5), control: CGPoint(x: 12, y: 10))
            ctx.stroke(lanes, with: .foreground, lineWidth: 1.6)
            for (x, y) in [(4, 3), (4, 13), (12, 4)] {
                let dot = Path(ellipseIn: CGRect(x: CGFloat(x) - 1.8, y: CGFloat(y) - 1.8, width: 3.6, height: 3.6))
                ctx.fill(dot, with: .foreground)
            }
        }
    }
}

// Keep File state attached to the actual filesystem while another right-side tab is in front.
private struct DevKitRightFileSlot: View {
    let workspace: Workspace
    let remote: WorkspaceRemoteConfiguration?
    let guest: DevKitContainerTarget?
    let isPresented: Bool
    let showsGit: Bool
    let selectedDirectory: String?
    @State private var query = ""
    @State private var root: String?

    var body: some View {
        if isPresented {
            DevKitRemoteFiles(workspace: workspace, remote: remote, guest: guest, root: $root, query: $query, showsGit: showsGit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: selectedDirectory, initial: true) { _, path in
                    guard let path else { return }
                    query = ""
                    root = path
                }
        }
    }
}

struct DevKitRightSidebarTools<OtherTool: View>: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var state: FileExplorerState
    @ObservedObject private var groups = DevKitContainerGroups.shared
    @ViewBuilder let otherTool: () -> OtherTool

    init(workspace: Workspace, state: FileExplorerState,
         @ViewBuilder otherTool: @escaping () -> OtherTool) {
        self.workspace = workspace
        self.state = state
        self.otherTool = otherTool
    }

    var body: some View {
        let remote = workspace.remoteConfiguration
        let guest = groups.target(workspace, workspace.focusedPanelId)
        let panel = workspace.focusedPanelId.flatMap { workspace.panels[$0] }
        let pane = (DevKitPreviewPlacement.origin(of: panel, in: workspace) ?? workspace.bonsplitController.focusedPaneId)?.id.uuidString ?? ""
        let fileContext = [workspace.id.uuidString, pane, remote?.destination ?? "", remote?.port.map(String.init) ?? "",
                           remote?.identityFile ?? "", guest?.container ?? "", guest?.session ?? ""] + (remote?.sshOptions ?? [])
        let selectedDirectory = (panel as? RightSidebarToolPanel).flatMap { tab -> String? in
            guard let directory = tab.directory, directory.matches(workspace, panel: tab.id) else { return nil }
            return directory.path
        }
        let gitSelected = state.mode == .git
        let fileSelected = state.mode == .files && (remote == nil || remote?.transport == .ssh)
        VStack(alignment: .leading, spacing: 0) {
            DevKitRightFileSlot(workspace: workspace, remote: remote, guest: guest, isPresented: (fileSelected || gitSelected) && state.isVisible, showsGit: gitSelected,
                                selectedDirectory: selectedDirectory)
                .id(fileContext)
            if !fileSelected && !gitSelected {
                otherTool().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
