"""Exercise the same stdin file replacement used by host and Docker SSH sessions."""
import concurrent.futures
from hashlib import sha256
from pathlib import Path
import subprocess
import tempfile
import unittest


class RemoteTextSaveTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source = (Path(__file__).resolve().parents[1] / "native-click/RemoteTextWriter.swift").read_text()
        cls.script = source.split('static let replaceFile = #"""\n', 1)[1].split('\n    """#', 1)[0]

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "日本語 ' note.md"

    def save(self, original, edited, *, payload=None):
        command = ["/bin/sh", "-c", self.script, "nmux-save", str(len(edited)), str(len(original)),
                   sha256(self.path.name.encode()).hexdigest(), str(self.path)]
        return subprocess.run(command, input=edited + original if payload is None else payload, capture_output=True)

    def test_save_preserves_mode_and_exact_bytes(self):
        original = b"before\r\n"
        edited = "更新\r\nfinal".encode()
        self.path.write_bytes(original)
        self.path.chmod(0o750)
        self.assertEqual(self.save(original, edited).returncode, 0)
        self.assertEqual(self.path.read_bytes(), edited)
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o750)
        self.assertEqual(self.save(original, edited).returncode, 0)

    def test_empty_and_utf16_files(self):
        self.path.touch()
        utf16 = "ファイル".encode("utf-16")
        self.assertEqual(self.save(b"", utf16).returncode, 0)
        self.assertEqual(self.path.read_bytes(), utf16)
        self.assertEqual(self.save(utf16, b"").returncode, 0)
        self.assertEqual(self.path.read_bytes(), b"")

    def test_external_update_and_interrupted_upload(self):
        self.path.write_bytes(b"another editor")
        self.assertNotEqual(self.save(b"original", b"draft").returncode, 0)
        self.assertNotEqual(self.save(b"another editor", b"draft", payload=b"dr").returncode, 0)
        self.assertEqual(self.path.read_bytes(), b"another editor")
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_simultaneous_saves_do_not_both_commit(self):
        self.path.write_bytes(b"baseline")
        edits = [b"pane one", b"pane two"]
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda text: self.save(b"baseline", text), edits))
        successes = [edit for edit, result in zip(edits, results) if result.returncode == 0]
        self.assertEqual(len(successes), 1)
        self.assertEqual(self.path.read_bytes(), successes[0])

    def test_symlink_and_removed_file_are_not_replaced(self):
        target = self.path.with_name("target")
        target.write_text("original")
        self.path.symlink_to(target)
        self.assertNotEqual(self.save(b"original", b"draft").returncode, 0)
        self.assertTrue(self.path.is_symlink())
        self.assertEqual(target.read_text(), "original")
        self.path.unlink()
        self.assertNotEqual(self.save(b"original", b"draft").returncode, 0)
        self.assertFalse(self.path.exists())


if __name__ == "__main__":
    unittest.main()
