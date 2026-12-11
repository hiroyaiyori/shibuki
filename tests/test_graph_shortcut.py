import importlib.util
import io
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "devkit"))
import cli
import container_click
import remote_graph

spec = importlib.util.spec_from_file_location("settings", ROOT / "scripts/configure-actions.py")
settings = importlib.util.module_from_spec(spec)
spec.loader.exec_module(settings)

WS = "92204C8A-97A3-41B4-92B0-5A45AA7DBFCF"
HOST = "test-host"


class GraphShortcut(unittest.TestCase):
    def test_alias_only_uses_a_registered_equivalent_ssh_configuration(self):
        with tempfile.TemporaryDirectory() as tmp:
            hosts = Path(tmp)
            (hosts / cli.hashlib.sha256(b"approved").hexdigest()).write_text("approved")
            connections = {"approved": "identityfile key-a", "short": "identityfile key-a"}

            def ssh_config(command, **kwargs):
                alias = command[-1]
                self.assertIn("-G", command)
                text = (f"host {alias}\nhostname server\nuser dev\nport 22\n{connections[alias]}\n"
                        f"serveraliveinterval {30 if alias == 'approved' else 0}\n")
                return SimpleNamespace(returncode=0, stdout=text)

            with patch.object(subprocess, "run", side_effect=ssh_config):
                self.assertEqual(cli.graph_host("short", hosts), "approved")
                connections["short"] = "identityfile key-b"
                self.assertIsNone(cli.graph_host("short", hosts))
                connections["short"] = connections["approved"] = "identityfile ~/.ssh/%n"
                self.assertIsNone(cli.graph_host("short", hosts))

    def test_host_graph_starts_from_its_own_directory(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)):
            home = Path(tmp).resolve()
            repo = home / "nested project"
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            child = repo / "src"
            child.mkdir()
            for cwd, expected in [(home, home), (child, repo)]:
                req = {"workspace": WS, "cwd": str(cwd), "native": True, "open_ports": [4200]}
                with self.subTest(cwd=cwd), patch.object(sys, "stdin", io.StringIO(json.dumps(req))), \
                     patch.object(sys, "stdout", new_callable=io.StringIO) as out, \
                     patch.object(remote_graph, "healthy", return_value=True):
                    remote_graph.main()
                self.assertEqual(json.loads(out.getvalue())["root"], str(expected))

    def test_workspace_never_inherits_another_workspaces_container(self):
        api = Mock()
        api.context.return_value = ({"id": WS, "panes": []}, "short", "/home/dev")
        api.tree.return_value = {}
        api.call.return_value = {"surface_id": "graph"}
        request = SimpleNamespace(command="graph", workspace=WS, show=True, path=None)
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            for other in ("1"*32, "2"*32):
                container_click.bind(state, other, HOST, "c"*64, "/app", 4317, "a"*64)
            with patch.object(cli, "Cmux", return_value=api), patch.object(cli, "STATE", state), \
                 patch.object(cli, "CACHE", state/"cache"), patch.object(cli, "report"), \
                 patch.dict(os.environ, CMUX_SOCKET_PATH="/tmp/test.sock"), \
                 patch.object(cli, "graph_host", return_value=HOST), \
                 patch.object(subprocess, "run", return_value=SimpleNamespace(returncode=0, stdout='{"url":"http://127.0.0.1:4318"}')) as remote:
                cli.run(request)
                self.assertEqual(remote.call_args.args[0][-2], HOST)
                payload = json.loads(remote.call_args.kwargs["input"])
                self.assertNotIn("binding", payload)
                self.assertNotIn("home_project", payload)
                self.assertNotIn("guest", payload)
                self.assertEqual(payload["cwd"], "/home/dev")

    @unittest.skipUnless(sys.platform == "darwin", "macOS shortcut launcher")
    def test_native_launcher_uses_selected_workspace_and_app_socket(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            swift = path / "main.swift"
            probe = path / "probe.py"
            probe.write_text("import json, os, sys\nprint(json.dumps([sys.argv[1:], "
                             "os.environ['CMUX_DEVKIT_CLI'], os.environ['CMUX_SOCKET_PATH'], "
                             "os.environ.get('CMUX_SOCKET')]))")
            swift.write_text("import AppKit\n" + (ROOT / "native-click/GitGraphPreview.swift").read_text()
                             + '''
struct TestPane: Equatable { var id: UUID }
struct Workspace {
    let isRetiredFromOwningTabManager = false
    func paneId(forPanelId: UUID) -> TestPane? { nil }
    func resolvedTerminalStartupWorkingDirectory(requestedWorkingDirectory: String?, sourcePanelId: UUID?, preserveExact: Bool) -> String? { nil }
    var id: UUID; var remoteConfiguration: Remote?; var focusedPanelId: UUID?
    var panelDirectories: [UUID:String] = [:]; var currentDirectory = ""; var panels: [UUID:Any] = [:]
}
struct DevKitPreviews {
    static let shared = Self()
    func directory(for panel: UUID, in workspace: Workspace) -> String? { nil }
}
struct FilePreviewPanel { var filePath: String; var cloudPreviewRemotePath: String? }
struct MarkdownPanel { var filePath: String }
struct DevKitContainerTarget { var container: String; var program: String; var session: String?; var root: String }
struct DevKitContainerGroups {
    static let shared = Self()
    func target(_ ws: Workspace, _ id: UUID?) -> DevKitContainerTarget? { nil }
    func grouped(_ ws: Workspace) -> Bool { false }
    func graphRoot(_ ws: Workspace, panel: UUID) -> String? { nil }
    func isCurrentGraph(_ ws: Workspace, panel: UUID) -> Bool { false }
    func showGraph(_ result: [String:String], target: DevKitContainerTarget?, in ws: Workspace, source: UUID) -> Bool { true }
}
struct Remote {
    enum Transport { case ssh }
    var transport = Transport.ssh; var sshOptions: [String] = []
    func sshProcessEnvironment(inheriting: [String:String]) -> [String:String] { inheriting }
    func batchSSHCommandArguments(command: String, effectiveSSHOptions: [String]) -> [String] { [] }
}
enum SocketControlSettings { static func socketPath() -> String { "" } }
struct TerminalController {
    static let shared = Self()
    func activeSocketPath(preferredPath: String) -> String { preferredPath }
}
class ProcessOutputCollector {
    init(stdout: Pipe, stderr: Pipe) {}
    func start() {}
    func cancel() {}
    func finish() -> String { "" }
}
let args = CommandLine.arguments
precondition(DevKitGitGraph.isManagedAction(id: "cmux-devkit.graph", command: args[3]))
precondition(!DevKitGitGraph.isManagedAction(id: "cmux-devkit.graph", command: "my graph"))
precondition(!DevKitGitGraph.isManagedAction(id: "other.action", command: args[3]))
let task = DevKitGitGraph.process(workspace: UUID(uuidString: args[1])!,
    script: URL(fileURLWithPath: args[2]), cli: URL(fileURLWithPath: "/test/cmux"),
    socket: "/tmp/test-cmux.sock")
try task.run()
task.waitUntilExit()
exit(task.terminationStatus)
''')
            subprocess.run(["xcrun", "swiftc", "-module-cache-path", str(path / "modules"),
                            str(swift), "-o", str(path / "check")], check=True)
            graph = settings.parse(settings.tokens(settings.insert_actions("{}")))["actions"]["cmux-devkit.graph"]
            result = subprocess.check_output([str(path / "check"), WS, str(probe), graph["command"]],
                                             env=dict(os.environ, CMUX_SOCKET="/tmp/wrong.sock",
                                                      CMUX_SOCKET_PATH="/tmp/wrong.sock"), text=True)
            self.assertEqual(json.loads(result), [["--workspace", WS, "graph", "--show", "--nmux"],
                                                  "/test/cmux", "/tmp/test-cmux.sock", None])

    def test_upgrade_existing_jsonc_and_keep_explicit_shortcuts(self):
        old = """{// comment
            "actions": {"cmux-devkit.graph": {"type": "command", "command": "my graph"}},
            "shortcuts": {"bindings":{"newTab": "cmd+t",}},}"""
        updated = settings.insert_actions(old)
        config = settings.parse(settings.tokens(updated))
        self.assertEqual(config["actions"]["cmux-devkit.graph"]["command"], "my graph")
        self.assertNotIn("shortcut", config["actions"]["cmux-devkit.graph"])
        self.assertEqual(config["shortcuts"]["bindings"], {"findNext": None, "newTab": "cmd+t"})
        self.assertIn("// comment", updated)
        self.assertEqual(updated, settings.insert_actions(updated))
        customized = old.replace('"newTab": "cmd+t"', '"findNext": "f3"')
        parsed = settings.parse(settings.tokens(settings.insert_actions(customized)))
        self.assertEqual(parsed["shortcuts"]["bindings"]["findNext"], "f3")

    def test_keyboard_service_accepts_no_selection_only_in_cmux(self):
        services = plistlib.loads((ROOT / "macos/Info.plist").read_bytes())["NSServices"]
        graph, = (item for item in services if item["NSMessage"] == "showGraph")
        self.assertEqual(graph["NSKeyEquivalent"], {"default": "g"})
        self.assertNotIn("NSSendTypes", graph)
        self.assertEqual(set(graph["NSRequiredContext"]["NSApplicationIdentifier"]),
                         {"com.cmuxterm.app", "com.cmuxterm.app.debug.devkit.preview"})

    def test_reuse_a_manually_opened_graph_for_the_current_root(self):
        root = "/worktree/backend"
        request = {"cwd": root, "workspace": WS, "open_ports": [4317, 4329]}
        with tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)), \
             patch.object(sys, "stdin", io.StringIO(json.dumps(request))), \
             patch.object(sys, "stdout", new_callable=io.StringIO) as output, \
             patch.object(subprocess, "check_output", return_value=root + "\n"), \
             patch.object(remote_graph.http.client, "HTTPConnection") as connection, \
             patch.object(subprocess, "Popen") as launch:
            wrong = json.dumps({"name": "git-graph", "root": "/another/repo"}).encode()
            right = json.dumps({"name": "git-graph", "root": root}).encode()
            response = connection.return_value.getresponse.return_value
            response.status = 200
            response.read.side_effect = [wrong, right]
            remote_graph.main()
            url = json.loads(output.getvalue())["url"]
            self.assertEqual(url, "http://127.0.0.1:4329")
            self.assertEqual(next(Path(tmp).rglob("url")).read_text(), url)
            launch.assert_not_called()

    def test_installed_live_viewer_skips_graphs_from_an_older_build(self):
        root = "/worktree/backend"
        with patch.object(remote_graph.http.client, "HTTPConnection") as connection:
            response = connection.return_value.getresponse.return_value
            response.status = 200
            status = {"name": "git-graph", "root": root}
            response.read.return_value = json.dumps(status).encode()
            self.assertTrue(remote_graph.healthy("http://127.0.0.1:4300", root))
            self.assertFalse(remote_graph.healthy("http://127.0.0.1:4300", root, require_live=True))
            status["liveHistory"] = True
            response.read.return_value = json.dumps(status).encode()
            self.assertTrue(remote_graph.healthy("http://127.0.0.1:4300", root, require_live=True))

    def test_recognize_only_the_root_graph_overview(self):
        for url in ("http://localhost:4329/working?repo=", "http://localhost:4329/?repo=child",
                    "http://example.com:4329/", "http://localhost:bad/", "http://user@localhost:4329/"):
            with self.subTest(url=url):
                self.assertIsNone(cli.overview_port({"type": "browser", "url": url}))
        self.assertEqual(cli.overview_port({"type": "browser", "url": "http://localhost:4329/?repo="}), 4329)

    def test_graph_opens_once_and_stays_focused_even_from_graph(self):
        surfaces = [{"id": "herdr", "type": "terminal"}]
        ws = {"id": WS, "panes": [{"surfaces": surfaces}]}
        active = {"workspace_id": WS, "surface_id": "herdr"}
        url = "http://127.0.0.1:3123"
        api = Mock()
        api.context.return_value = ws, HOST, "/home/user"
        api.tree.return_value = {"active": active}
        opens, focuses = [], []

        def call(command, *args, **kwargs):
            if command == "socket-status":
                return {"socket_path": "/tmp/test-cmux.sock"}
            if command == "new-surface":
                opens.append(args)
                surfaces.append({"id": "graph", "type": "browser", "title": "git-graph", "url": "http://localhost:3123/?repo="})
                active["surface_id"] = "graph"
                return {"surface_id": "graph"}
            self.assertEqual(command, "focus-panel")
            focuses.append(args)

        api.call.side_effect = call
        args = SimpleNamespace(command="graph", path=None, show=True, workspace=WS)
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            hosts = state / "hosts"
            hosts.mkdir()
            (hosts / cli.hashlib.sha256(HOST.encode()).hexdigest()).write_text(HOST)
            container_click.bind(state, WS, HOST, "d"*64, "/usr/src/backend", 3210, "a"*64)
            with patch.object(cli, "Cmux", return_value=api), patch.object(cli, "STATE", state), \
                 patch.object(cli, "CACHE", state / "cache"), patch.object(cli, "report"), \
                 patch.object(subprocess, "run", return_value=SimpleNamespace(returncode=0, stdout=json.dumps({"url": url}))) as ssh:
                cli.run(args)
                cli.run(args)
                active["surface_id"] = "herdr"
                cli.run(args)
                request = json.loads(ssh.call_args.kwargs["input"])
                self.assertEqual(request["open_ports"], [3123])
                self.assertEqual(request["guest"], "d" * 64)
                self.assertEqual(request["cwd"], "/usr/src/backend")
                self.assertEqual(len(opens), 1)
                self.assertEqual(focuses, [("--workspace", WS, "--panel", "graph")] * 2)


if __name__ == "__main__":
    unittest.main()
