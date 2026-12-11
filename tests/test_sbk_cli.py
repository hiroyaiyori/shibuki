import json
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

LAUNCHER = Path(__file__).resolve().parents[1] / "bin/sbk"


@unittest.skipUnless(sys.platform == "darwin", "uses the macOS bundle and plutil")
class ShibukiCLI(unittest.TestCase):
    def test_forwards_arguments_and_uses_only_the_target_apps_context(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "Test shibuki.app"
            cli = app / "Contents/Resources/bin/cmux"
            cli.parent.mkdir(parents=True)
            socket = "/tmp/nmux-test.sock"
            info = {"CFBundleIdentifier": "test.nmux", "LSEnvironment": {"CMUX_SOCKET_PATH": socket}}
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
            cli.write_text(
                "#!/usr/bin/python3\n"
                "import json, os, sys\n"
                "keys = ['CMUX_BUNDLE_ID', 'CMUX_SOCKET_PATH', 'CMUX_SOCKET', "
                "'CMUX_WORKSPACE_ID', 'CMUX_SOCKET_CAPABILITY']\n"
                "print(json.dumps([sys.argv[1:], [os.getenv(k) for k in keys]]))\n"
                "sys.exit(23)\n"
            )
            cli.chmod(0o755)
            args = ["ssh", "dev", "--name", "work tree", "--identity", "/key with spaces", "--", "echo", "a b"]
            for caller in [socket, "/tmp/cmux-official.sock"]:
                with self.subTest(caller=caller):
                    env = dict(os.environ, SHIBUKI_APP=str(app), CMUX_SOCKET_PATH=caller,
                               CMUX_SOCKET=caller, CMUX_WORKSPACE_ID="workspace", CMUX_SOCKET_CAPABILITY="cap")
                    run = subprocess.run([LAUNCHER, *args], env=env, capture_output=True, text=True)
                    self.assertEqual(run.returncode, 23, run.stderr)
                    context = ["workspace", "cap"] if caller == socket else [None, None]
                    self.assertEqual(json.loads(run.stdout), [args, ["test.nmux", socket, None, *context]])
