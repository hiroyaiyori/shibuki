import hashlib
import json
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch
import sys

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
INSTALL = runpy.run_path(str(SCRIPTS / "install-gg"))
sys.path.insert(0, str(SCRIPTS.parent / "devkit"))
import cli


class SSHDistribution(unittest.TestCase):
    def test_platform_selection(self):
        platforms = [("x86_64", True, "bun-linux-x64-baseline"), ("aarch64", True, "bun-linux-aarch64"),
                     ("x86_64", False, "bun-linux-x64-musl-baseline"), ("aarch64", False, "bun-linux-aarch64-musl")]
        for arch, glibc, expected in platforms:
            with self.subTest(target=expected), patch("sys.platform", "linux"), patch("platform.machine", return_value=arch), \
                    patch("os.confstr", return_value="glibc 2.36" if glibc else ""), \
                    patch.object(Path, "glob", return_value=[] if glibc else [Path("/lib/ld-musl.so.1")]):
                self.assertEqual(INSTALL["target"](), expected)
        with patch("sys.platform", "linux"), patch("platform.machine", return_value="riscv64"):
            with self.assertRaises(ValueError):
                INSTALL["target"]()
        for machine, expected in (("arm64", "bun-darwin-aarch64"), ("x86_64", "bun-darwin-x64-baseline")):
            with patch("sys.platform", "darwin"), patch("platform.machine", return_value=machine):
                self.assertEqual(INSTALL["target"](), expected)

    def test_workspace_installs_only_on_explicit_missing_build_and_preserves_ssh_args(self):
        batch = ["-p", "2234", "-i", "/some key", "-o", "ProxyJump=bastion", "--", "dev@fresh"]
        command = ["/usr/bin/ssh", *batch, "graph"]
        def reply(value, code=0):
            return SimpleNamespace(returncode=code, stdout=json.dumps(value), stderr="SSH error")
        ready = {"url": "http://127.0.0.1:8888", "root": "/repo"}
        missing = reply({"needs_gg": True})
        with tempfile.TemporaryDirectory() as temp, patch.object(cli, "CACHE", Path(temp)), patch.object(cli, "report"):
            (Path(temp) / "locks").mkdir()
            for replies, calls in (([reply(ready)], 1), ([missing, reply(ready)], 2),
                                   ([missing, missing, reply(None), reply(ready)], 4)):
                with patch.object(cli.subprocess, "run", side_effect=replies) as run:
                    self.assertEqual(cli.launch_graph(command, {}, ssh_args=batch, updater=Path("update-gg.command")), ready)
                    self.assertEqual(run.call_count, calls)
                    if calls == 4:
                        self.assertEqual(run.call_args_list[2].args[0],
                                         ["/bin/bash", "update-gg.command", "--workspace-ssh", *batch])
            with patch.object(cli.subprocess, "run", return_value=reply(None, 255)) as run:
                with self.assertRaisesRegex(RuntimeError, "SSH error"):
                    cli.launch_graph(command, {}, ssh_args=batch, updater=Path("update-gg.command"))
                run.assert_called_once()

    def test_corruption_keeps_previous_verified_build(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, HOME=directory):
            kit = Path(directory)
            old = kit / "old"
            old.mkdir()
            active = kit / ".local/share/cmux-devkit/gg"
            active.parent.mkdir(parents=True)
            active.symlink_to(old)
            marker = active.parent / "gg-container-build"
            marker.write_text(str(old / "bin/gg"))
            (kit / "gg-dist.tar.gz").write_bytes(b"assets")
            (kit / "runtime.tgz").write_bytes(b"damaged")
            (kit / "release.json").write_text(json.dumps({
                "dist_sha256": hashlib.sha256(b"assets").hexdigest(), "runtimes": {"runtime": "different"}
            }))
            with self.assertRaisesRegex(ValueError, "チェックサム"):
                INSTALL["install"](kit, "runtime")
            self.assertEqual(active.resolve(), old.resolve())
            self.assertEqual(marker.read_text(), str(old / "bin/gg"))
