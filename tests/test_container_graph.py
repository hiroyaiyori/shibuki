import io
import json
import os
from pathlib import Path
import subprocess
import sys
import shutil
import tempfile
import unittest
from unittest.mock import Mock, patch
from types import SimpleNamespace

DEVKIT = Path(__file__).resolve().parents[1] / "devkit"
sys.path.insert(0, str(DEVKIT))
import cli
import remote_graph


class ContainerGraph(unittest.TestCase):
    @unittest.skipUnless(shutil.which("cc"), "A C compiler is required to exercise the guest helper")
    def test_native_guest_uses_the_shell_directory_and_reads_regular_files_without_python(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            helper = root / "nmux-guest"
            subprocess.run(["cc", "-std=c11", "-D_DARWIN_C_SOURCE", DEVKIT.parent / "scripts/nmux-guest.c",
                            "-o", helper], check=True)
            env = dict(os.environ, HOME=str(root), PATH="/no-installed-programs", SHELL="/bin/sh")
            folder = root / "work tree"
            folder.mkdir()
            item = folder / "文 ' 字.txt"
            item.write_bytes(b"test\x00data")
            session = "1" * 32
            def read(*args, data=None):
                return subprocess.check_output([helper, *args], input=data, env=env, cwd=folder, timeout=5)
            with subprocess.Popen([helper, "--terminal", session, "--workdir", root],
                                  env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL) as shell:
                try:
                    shell.stdin.write(b"cd 'work tree' && echo ready\n")
                    shell.stdin.flush()
                    self.assertEqual(shell.stdout.readline(), b"ready\n")
                    expected = folder if sys.platform.startswith("linux") else root
                    self.assertEqual(Path(json.loads(read("--cwd", session))), expected)
                finally:
                    shell.stdin.close()
                    shell.wait(timeout=5)
            self.assertEqual(json.loads(read("--list", folder)), [{"name": item.name, "directory": False}])
            self.assertEqual(read("--download", item), item.read_bytes())
            self.assertEqual(read("--contents", item.name, "3"), b"tes")
            stamps = json.loads(read("--stamps", data=os.fsencode(item.name) + b"\x00missing\x00"))
            self.assertEqual(stamps[0][1], str(item.stat().st_size))
            self.assertIsNone(stamps[1])

    def test_restored_guest_session_uses_the_tab_folder_only_if_its_record_is_missing(self):
        session = "a" * 32
        worker = DEVKIT.parent / "scripts/cmux-link"
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            root = home / "backend"
            other = root / "sub project"
            other.mkdir(parents=True)
            cmd = [sys.executable, "-I", "-c", remote_graph.GUEST_CWD, str(worker), session, str(root)]
            env = dict(os.environ, HOME=tmp)
            self.assertEqual(json.loads(subprocess.check_output(cmd, env=env)), str(root))
            record = home / ".cache/cmux-devkit/container-links" / ("terminal-" + session)
            record.write_text(json.dumps({"pid": 0, "birth": "stopped", "cwd": str(other)}))
            self.assertEqual(json.loads(subprocess.check_output(cmd, env=env)), str(other))
            record.write_text("{")
            self.assertNotEqual(subprocess.run(cmd, env=env, capture_output=True).returncode, 0)
            cmd[-3] = str(home / "missing-worker")
            self.assertNotEqual(subprocess.run(cmd, env=env, capture_output=True).returncode, 0)

    def test_repository_choices_persist_across_launches_and_are_isolated_by_container(self):
        from concurrent.futures import ThreadPoolExecutor
        with tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)):
            first = "a" * 64
            with ThreadPoolExecutor(max_workers=4) as pool:
                files = list(pool.map(lambda path: remote_graph.remember_container_repository(first, path),
                                      ["/a/repo", "/b/repo", "/c #/repo", "/a/repo"]))
            self.assertEqual(len(set(files)), 1)
            self.assertCountEqual(json.loads(files[0].read_text()), ["/a/repo", "/b/repo", "/c #/repo"])
            separate = remote_graph.remember_container_repository("b" * 64, "/a/repo")
            self.assertEqual(json.loads(separate.read_text()), ["/a/repo"])

    def test_missing_container_gg_and_non_repository_fail_without_starting_a_server(self):
        for output, expected in [(SimpleNamespace(returncode=0, stdout="/app"), "gg を更新"),
                                 (SimpleNamespace(returncode=128, stderr="fatal: not a git repository"), "リポジトリに移動")]:
            req = {"workspace": "ws", "cwd": "/app", "guest": "a"*64, "native": True}
            with tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)), \
                    patch.object(sys, "stdin", io.StringIO(json.dumps(req))), \
                    patch.object(remote_graph.subprocess, "run", return_value=output), \
                    patch.object(remote_graph.subprocess, "Popen") as spawn:
                with self.assertRaisesRegex(RuntimeError, expected):
                    remote_graph.main()
                spawn.assert_not_called()

    def test_only_a_full_graph_with_matching_container_root_and_key_can_be_reused(self):
        base = "http://127.0.0.1:4321"
        url = base + "?view=" + "b"*48
        guest = "c"*64
        with patch.object(remote_graph.http.client, "HTTPConnection") as conn:
            response = conn.return_value.getresponse.return_value
            response.status = 200
            response.read.return_value = json.dumps({"name":"git-graph", "root":"/app", "container":guest,
                "fullContainerGraph":True, "containerRepositoryHistory":True, "fetchOnReload":True}).encode()
            self.assertTrue(remote_graph.healthy(url,"/app",container=guest))
            self.assertFalse(remote_graph.healthy(base,"/app",container=guest))
            self.assertFalse(remote_graph.healthy(url,"/other",container=guest))
            self.assertFalse(remote_graph.healthy(url,"/app",container="d"*64))
            self.assertFalse(remote_graph.healthy(url,"/app"))
            response.read.return_value = b'{"name":"git-graph","root":"/app","initialSnapshot":true}'
            self.assertFalse(remote_graph.healthy(base,"/app"))

    def test_full_viewer_replaces_cached_legacy_view(self):
        guest, root = "b" * 64, "/app"
        token = "e" * 48
        old_url = "http://127.0.0.1:4010?view=" + "c" * 48
        with tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)):
            install = Path(tmp) / ".local/share/cmux-devkit"
            exe = install / "gg/bin/gg"
            exe.parent.mkdir(parents=True)
            exe.touch(mode=0o700)
            marker = install / "gg-container-build"
            marker.write_text("/old/gg")
            self.assertIsNone(remote_graph.installed_container_gg())
            marker.write_text(str(exe.resolve()))
            self.assertEqual(remote_graph.installed_container_gg(), str(exe))
            self.assertIsNone(remote_graph.installed_container_gg(require_history=True))
            (exe.parent.parent / ".container-repository-history-v1").touch()
            req = {"workspace": "test", "cwd": root, "guest": guest, "native": True}
            key = remote_graph.hashlib.sha256(json.dumps(["test", root, guest]).encode()).hexdigest()
            state = Path(tmp) / ".cache/cmux-devkit/graphs" / key
            state.mkdir(parents=True)
            (state / "url").write_text(old_url)
            def start(command, cwd, env, stdout, **kwargs):
                self.assertEqual(command, [str(exe), "--no-open", root])
                self.assertEqual((env["GIT_GRAPH_CONTAINER"], env["GIT_GRAPH_VIEW_TOKEN"]), (guest, token))
                self.assertEqual(cwd, state)
                stdout.write("git-graph serving /app on http://127.0.0.1:4041\n")
                stdout.flush()
                return Mock()
            def status(full):
                return json.dumps({"name": "git-graph", "root": root, "container": guest,
                    "liveHistory": True, "fetchOnReload": True, "fullContainerGraph": full, "containerRepositoryHistory": full,
                    "initialSnapshot": not full}).encode()
            with patch.object(remote_graph.subprocess, "run", return_value=SimpleNamespace(returncode=0, stdout=root)), \
                    patch.object(remote_graph.secrets, "token_hex", return_value=token), \
                    patch.object(remote_graph.subprocess, "Popen", side_effect=start) as spawn, \
                    patch.object(remote_graph.http.client, "HTTPConnection") as conn:
                response = conn.return_value.getresponse.return_value
                response.status = 200
                response.read.side_effect = [status(False), status(True), status(True)]
                for _ in range(2):
                    with patch.object(sys, "stdin", io.StringIO(json.dumps(req))), \
                            patch.object(sys, "stdout", new_callable=io.StringIO) as out:
                        remote_graph.main()
                    self.assertEqual(json.loads(out.getvalue()),
                                     {"url": "http://127.0.0.1:4041?view=" + token, "root": root})
                self.assertEqual(spawn.call_count, 1)

    def test_guest_graph_returns_exact_url_and_root_to_native_preview(self):
        wid, terminal = "workspace", "terminal"
        ws = {"id": wid, "panes": [{"id": "pane", "surfaces": [{"id": terminal, "type": "terminal"}]}]}
        api = Mock()
        api.context.return_value = ws, "host", "/repo"
        api.tree.return_value = {}
        graph = {"url": "http://127.0.0.1:4321?view=" + "a" * 48, "root": "/repo"}
        args = SimpleNamespace(command="graph", show=True, nmux=True, workspace=wid, path=None)
        env = {"CMUX_SOCKET_PATH": "/tmp/test", "NMUX_GROUPED": "1", "NMUX_GRAPH_SURFACE": terminal,
               "NMUX_GRAPH_GUEST": "b" * 64, "NMUX_GRAPH_SSH": json.dumps(["--", "host"])}
        with tempfile.TemporaryDirectory() as tmp, patch.object(cli, "CACHE", Path(tmp)), \
                patch.object(cli, "Cmux", return_value=api), patch.object(cli, "report") as report, \
                patch.dict(os.environ, env, clear=True), patch.object(subprocess, "run", return_value=SimpleNamespace(
                    returncode=0, stdout=json.dumps(graph))):
            cli.run(args)
            self.assertEqual(json.loads(report.call_args.args[0]), graph)
            api.call.assert_not_called()

    def test_native_request_only_considers_graph_ports_from_the_invoking_pane(self):
        origin = "backend-terminal"
        def graph(surface_id, port):
            return {"id": surface_id, "title": "git-graph", "type": "browser", "url": f"http://localhost:{port}/?repo="}
        ws = {"id": "ws", "panes": [
            {"id": "host", "surfaces": [graph("host-graph", 4041)]},
            {"id": "guest", "surfaces": [{"id": origin, "type": "terminal"}, graph("guest-graph", 4042)]},
        ]}
        api = Mock()
        api.context.return_value = ws, "demo", "/home/host"
        api.tree.return_value = {"active": {"workspace_id": "ws", "surface_id": "host-graph"}}
        args = SimpleNamespace(command="graph", show=True, nmux=True, workspace="ws", path=None)
        env = {"CMUX_SOCKET_PATH": "/tmp/test", "NMUX_GRAPH_SURFACE": origin, "NMUX_GRAPH_NATIVE_TABS": "1",
               "NMUX_GRAPH_SSH": json.dumps(["--", "demo"]), "NMUX_GRAPH_CWD": "/app/backend",
               "NMUX_GRAPH_GUEST": "a" * 64, "NMUX_GRAPH_SESSION": "c" * 32, "NMUX_GRAPH_PROGRAM": "/bridge"}
        result = {"url": "http://127.0.0.1:4042?view=" + "b" * 48, "root": "/app/backend"}
        with tempfile.TemporaryDirectory() as tmp, patch.object(cli, "CACHE", Path(tmp)), \
                patch.object(cli, "STATE", Path(tmp)), patch.object(cli, "Cmux", return_value=api), \
                patch.object(cli, "report"), patch.dict(os.environ, env, clear=True), \
                patch.object(cli.subprocess, "run", return_value=SimpleNamespace(returncode=0, stdout=json.dumps(result))) as run:
            cli.run(args)
            payload = json.loads(run.call_args.kwargs["input"])
            self.assertEqual((payload["guest"], payload["cwd"], payload["session"]), ("a" * 64, "/app/backend", "c" * 32))
            self.assertEqual(payload["open_ports"], [4042])
            self.assertNotIn("binding", payload)
            self.assertNotIn("home_project", payload)
            api.call.assert_not_called()

    def test_native_dispatch_local_and_unregistered_ssh_preserves_exact_connection(self):
        workspace = {"id": "fb1c5c2e-81d6-45cf-8cd6-75f345c10687", "panes": []}
        api = Mock()
        api.tree.return_value = {}
        api.call.return_value = {"surface_id": "new_graph"}
        args = SimpleNamespace(command="graph", show=True, nmux=True, workspace=workspace["id"], path=None)
        for host in (None, "unregistered"):
            with self.subTest(host=host), tempfile.TemporaryDirectory() as directory:
                state = Path(directory)
                api.context.return_value = workspace, host, "/ignored"
                batch = ["-p", "2202", "-i", "/key with spaces", "-o", "ControlPath=/tmp/socket", "--", host]
                env = {"CMUX_SOCKET_PATH": "/tmp/test", "NMUX_GRAPH_CWD": "/test/cwd"}
                if host:
                    env["NMUX_GRAPH_SSH"] = json.dumps(batch)
                with patch.object(cli, "CACHE", state / "cache"), patch.object(cli, "STATE", state), \
                     patch.object(cli, "report"), patch.object(cli, "Cmux", return_value=api), \
                     patch.dict(os.environ, env, clear=True), patch.object(subprocess, "run") as run:
                    run.return_value = SimpleNamespace(returncode=0, stdout='{"url":"http://127.0.0.1:4321"}')
                    cli.run(args)
                    command = run.call_args.args[0]
                    if host:
                        self.assertEqual(command[:-1], ["/usr/bin/ssh", *batch])
                        self.assertIn("gg-host.mjs", command[-1])
                        self.assertNotIn("python", command[-1])
                    else:
                        self.assertEqual(command, [sys.executable, str(DEVKIT / "remote_graph.py")])
                    self.assertEqual(json.loads(run.call_args.kwargs["input"])["cwd"], "/test/cwd")
                    self.assertFalse((state / "hosts").exists())
                    if host:
                        os.environ["NMUX_GRAPH_SSH"] = json.dumps(["--", "different"])
                        with self.assertRaisesRegex(RuntimeError, "SSH"):
                            cli.run(args)
