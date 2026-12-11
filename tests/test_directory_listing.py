"""Exercise the command that executes inside a Docker guest, without a daemon."""
import json
import os
import shlex
import sqlite3
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'devkit'))
from container_groups import LIST_FILES, execute


class DirectoryListing(unittest.TestCase):
    def test_double_click_only_opens_files_confirmed_by_the_guest(self):
        file = "/" + "1" * 48 + "/"
        ticket = "/open/v1/" + "2" * 32 + "/YWJj/" + "3" * 64
        env = {"NMUX_GRAPH_SSH": json.dumps(["--", "demo"])}
        args = ["resolve-file", "demo", "43213", ticket]
        with patch("container_groups.subprocess.run") as ssh:
            ssh.return_value.returncode = 0
            for location, expected in (
                (file + "README.md", file + "README.md"),
                (file + "movie.mp4?player=1", file + "movie.mp4?player=1"),
                (file + "GB%20%E6%97%A5%E6%9C%AC.txt", file + "GB%20%E6%97%A5%E6%9C%AC.txt"),
                (None, None),
                ("/d" + file + "src/", None),
                ("https://example.org/file", None),
                (file + "entry?unexpected=1", None),
            ):
                with self.subTest(location=location):
                    ssh.return_value.stdout = json.dumps(location)
                    self.assertEqual(execute(args, env), expected)
            self.assertEqual(ssh.call_args.args[0][:3], ["/usr/bin/ssh", "--", "demo"])
            ssh.reset_mock()
            with self.assertRaises(ValueError):
                execute([*args[:3], "/another/path"], env)
            ssh.assert_not_called()

    def test_terminal_and_tree_paths_identify_the_same_file_on_host_and_guest(self):
        actual_run = subprocess.run
        env = {"NMUX_GRAPH_SSH": json.dumps(["-p", "2022", "--", "test-server"])}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            tree = root / "repo #'日本"
            tree.mkdir()
            (tree / "sub").mkdir()
            other = root / "other"
            other.mkdir()
            db = tree / "celerybeat-schedule.db"
            with sqlite3.connect(db) as conn:
                conn.execute("create table sample(value)")
            (other / db.name).write_bytes(b"another repo")
            (root / "shortcut").symlink_to(tree / "sub")
            link = tree / "linked.db"
            link.symlink_to(db)
            pipe = tree / "fifo"
            os.mkfifo(pipe)
            for container in ("", "a"*64):
                def transport(argv, **kwargs):
                    self.assertEqual(argv[:-1], ["/usr/bin/ssh", "-p", "2022", "--", "test-server"])
                    remote = shlex.split(argv[-1])
                    if container:
                        self.assertEqual(remote[:3], ["docker", "exec", container])
                        remote = remote[3:]
                    return actual_run(remote, **kwargs)
                with self.subTest(container=container), patch("container_groups.subprocess.run", side_effect=transport):
                    def locate(*paths):
                        return execute(["locate", "test-server", container, *map(str, paths)], env)
                    expected = {"path": str(db), "directory": False}
                    self.assertEqual(locate(db), expected)
                    self.assertEqual(locate(str(tree) + "/./" + db.name), expected)
                    self.assertEqual(locate(root / "shortcut" / ".." / db.name), expected)
                    self.assertEqual(locate(link), expected)
                    self.assertEqual(locate(tree / "missing", db), expected)
                    self.assertEqual(locate(other / db.name)["path"], str(other / db.name))
                    self.assertEqual(locate(tree), {"path": str(tree), "directory": True})
                    self.assertIsNone(locate(other / "missing", pipe))

    def test_cmd_click_can_resolve_a_directory_without_opening_the_intermediate_ticket(self):
        ticket = "/open/v1/" + "2" * 32 + "/YWJj/" + "3" * 64
        env = {"NMUX_GRAPH_SSH": json.dumps(["--", "test-server"])}
        valid = "/d/" + "1" * 48 + "/a%20directory/"
        with patch("container_groups.subprocess.run") as ssh:
            ssh.return_value.returncode = 0
            for location, expected in [(valid, valid), ("//external.invalid" + valid, None), (None, None)]:
                ssh.return_value.stdout = json.dumps(location)
                self.assertEqual(execute(["resolve-ticket", "test-server", "43213", ticket], env), expected)

    def test_clickable_names_and_subdirectories(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'GB、日本語').mkdir()
            (root / 'report (1).md').write_text('record')
            (root / '.hidden').touch()
            (root / 'cycle').symlink_to(root, target_is_directory=True)
            result = subprocess.check_output([sys.executable, '-I', '-c', LIST_FILES, str(root)])
            self.assertEqual({item['name']: item['directory'] for item in json.loads(result)},
                             {'GB、日本語': True, 'report (1).md': False})
