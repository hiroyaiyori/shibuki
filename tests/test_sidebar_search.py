import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "devkit"))
import sidebar_search
from container_groups import execute


class SidebarSearch(unittest.TestCase):
    def options(self, root, query):
        return ["--json", "--line-number", "--fixed-strings", "--smart-case",
                "--hidden", "--glob", "!.git/**", "--glob", "!**/node_modules/**",
                "--", query, str(root)]

    def test_remote_routing_keeps_connection_container_and_query_separate(self):
        ssh = ["-p", "2222", "-i", "/path with spaces/key", "--", "demo"]
        query = '試験: $(echo test) "'
        options = self.options("/app/日本 語", query)
        for container in ("", "a" * 64):
            command = sidebar_search.ssh_command(ssh, container, options)
            self.assertEqual(command[:-1], ["/usr/bin/ssh", *ssh])
            remote = shlex.split(command[-1])
            if container:
                self.assertEqual(remote[:3], ["docker", "exec", container])
                remote = remote[3:]
            self.assertEqual(remote[:2], ["sh", "-c"])
            self.assertIn(shlex.join(["rg", *options]), remote[2])
            self.assertNotIn("python3", remote[2])
        with self.assertRaises(ValueError):
            sidebar_search.ssh_command(ssh, "other", options)

    def test_container_directory_uses_selected_terminal_session(self):
        guest, session = "a" * 64, "b" * 32
        args = ["cwd", "demo", guest, "/home/guest/bin/cmux-link", session]
        with patch("container_groups.subprocess.run") as ssh:
            ssh.return_value.returncode = 0
            ssh.return_value.stdout = json.dumps("/work/project")
            env = {"NMUX_GRAPH_SSH": json.dumps(["-p", "2200", "--", "demo"])}
            self.assertEqual(execute(args, env), "/work/project")
            command = ssh.call_args.args[0]
            self.assertEqual(command[:-1], ["/usr/bin/ssh", "-p", "2200", "--", "demo"])
            self.assertEqual(shlex.split(command[-1]),
                             ["docker", "exec", guest, "python3", "-I", args[3], "--cwd", session])
            with self.assertRaises(ValueError):
                execute([*args[:-1], "unregistered-session"], env)
            ssh.assert_called_once()

    def test_real_host_search_with_and_without_ripgrep(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "work tree"
            root.mkdir()
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            name = "文:字\n列.md"
            (root / name).write_text("first\nNeedle. 見つける\nneedle. 2\n")
            (root / ".gitignore").write_text("ignored.log\n")
            (root / "ignored.log").write_text("needle.")
            (root / "binary").write_bytes(b"\0needle.\n")
            folder = root / "lib/node_modules"
            folder.mkdir(parents=True)
            (folder / "skip").write_text("needle.")
            for has_rg in (False, True):
                if has_rg and not shutil.which("rg"):
                    continue
                with self.subTest(rg=has_rg):
                    executables = base / ("rg" if has_rg else "git")
                    executables.mkdir()
                    for exe in (["git", "rg"] if has_rg else ["git"]):
                        (executables / exe).symlink_to(shutil.which(exe))
                    def run(query):
                        command = sidebar_search.ssh_command(["--", "host"], "", self.options(root, query))
                        args = shlex.split(command[-1])
                        runner = ("import sidebar_search, sys; sys.exit(sidebar_search.search("
                                  "['/bin/sh', *sys.argv[1:-2]], sys.argv[-2], sys.argv[-1]))")
                        proc = subprocess.run([sys.executable, "-c", runner, *args[1:], str(root), query],
                                              env=dict(os.environ, PATH=str(executables), PYTHONPATH=str(ROOT / "devkit")),
                                              text=True, capture_output=True, timeout=15)
                        self.assertIn(proc.returncode, [0, 1], proc.stderr)
                        return [(row["data"]["path"]["text"], row["data"]["line_number"])
                                for line in proc.stdout.splitlines() if (row := json.loads(line))["type"] == "match"]
                    self.assertEqual(run("needle."), [(str(root / name), 2), (str(root / name), 3)])
                    self.assertEqual(run("Needle."), [(str(root / name), 2)])
                    self.assertEqual(run("見つける"), [(str(root / name), 2)])
                    self.assertEqual(run("missing"), [])
