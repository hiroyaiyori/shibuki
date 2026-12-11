"""Run the modal editor's key events through AppKit's plain-text storage and undo system."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == "darwin", "the file editor uses AppKit")
class FileEditorVimTests(unittest.TestCase):
    def test_editor_keys(self):
        root = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as directory:
            test = Path(directory) / "vim-editor-test"
            subprocess.run([
                "xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(test.parent / "modules"),
                str(root / "native-click/NmuxVimRCFile.swift"), str(root / "native-click/FileEditorVimRC.swift"),
                str(root / "native-click/FileEditorVim.swift"),
                str(root / "tests/native-vim/VimEditorTests.swift"), "-o", str(test),
            ], check=True)
            subprocess.run([str(test)], check=True)
            if shutil.which("vim"):
                fixtures = self.reference_sequences(Path(directory))
                subprocess.run([str(test), str(fixtures)], check=True)

    # These sequences run in both engines. Compare the final text and the caret,
    # converting Vim's UTF-8 byte column to TextKit's UTF-16 offset.
    cases = [
        ("one alpha beta", 0, "ciwX<Esc>w."),
        ('aa "one" bb "longer word" cc', 0, 'ci"日本語<Esc>f".'),
        ('call(a, nested(bc), d)', 15, 'ci(X<Esc>'),
        ('call(a, nested(bc), d)', 15, '2di('),
        ('x [ab] y [xyz] z', 0, 'da[.'),
        ('if (label) { call(x) }', 11, '%'),
        ('call(a(b)c)', 4, 'd%'),
        ('one "two\\"three" four', 6, 'di"'),
        ("let value = 'hello';", 15, "vi'yP"),
        ('alpha foo.bar beta', 0, 'WdWi日<Esc>'),
        ('a:b:c:d', 0, '2f:'),
        ('a:b:c:d', 0, 't:;'),
        ('a:b:c:d', 0, '2f:,'),
        ('a:b:c:d', 6, 'dF:'),
        ('a:b:c:d', 0, 'dt:'),
        ('one,two,end', 0, 'ct,X<Esc>f,l.'),
        ('a1b2c2d', 0, 'df2.'),
        ('alpha beta', 0, '2rXw.'),
        ('abc', 0, '4rX'),
        ('abc', 0, '3iX<Esc>'),
        ('one two three four five', 0, 'dw2.'),
        ('one two three four five', 0, '2dw.'),
        ('foo bar', 0, 'iHello <Esc>w.'),
        ('alpha\nbeta\ngamma', 0, 'A!<Esc>j.'),
        ('alpha\nbeta\ngamma', 0, 'ohello<Esc>j.'),
        ('ab\ncd', 0, 'sZ<Esc>j.'),
        ('zero\none\ntwo', 0, 'Snew<Esc>j.'),
        ('one two three', 0, 'yiww2p'),
        ('a\nb\nc', 0, 'Y2p'),
        ('A😀日 B🚀本', 0, 'f日r語Wl.'),
        ('(\n  one [two]\n)', 0, '%'),
        ('alpha beta gamma', 0, 'ciwX<Esc>w.u'),
        ('x (abc\\n  faa\\n) y', 4, 'di('),
        ('x (\\n  foo\\n  )', 2, 'ci(Q<Esc>'),
        ('f(")", a)', 1, '%'),
        ('f(")", a)', 1, 'di('),
        ('a "(x)" z', 3, '%'),
        ('a b c d e', 0, '"ayiwWdW"aP'),
        ('a b c d e', 0, '"add"aP'),
        ('one two three four', 0, 'yiww"_dwP'),
        ('abc def ghi', 0, '"ayiwW"AyiwW"aP'),
        ('one two three four five six', 0, 'd2w3.'),
        ('alphabeta', 0, 'xx2..'),
        ('hello', 0, '3oX<Esc>'),
        ('hello', 0, '3OX<Esc>'),
        ('head\\nword', 0, '2oX<Esc>.'),
    ]

    def reference_sequences(self, directory: Path) -> Path:
        source = directory / "input.txt"
        script = directory / "reference.vim"
        output = directory / "result.json"
        fixtures = []
        for contents, offset, keys in self.cases:
            source.write_text(contents, encoding="utf-8")
            byte_column = len(contents[:offset].encode("utf-8")) + 1
            command = keys.replace("\\", "\\\\").replace('"', '\\"').replace("<Esc>", "\\<Esc>")
            script.write_text(
                f'call cursor(1, {byte_column})\nexecute "normal! {command}"\n'
                'call writefile([json_encode([getline(1, "$"), line("."), col(".")])], "result.json")\nqa!\n',
                encoding="utf-8",
            )
            subprocess.run(["vim", "-Nu", "NONE", "-i", "NONE", "-n", "-es", source, "-S", script],
                           cwd=directory, check=True)
            lines, row, column = json.loads(output.read_text())
            line_prefix = lines[row - 1].encode("utf-8")[:column - 1].decode("utf-8")
            before_cursor = "\n".join([*lines[:row - 1], line_prefix])
            fixtures.append(dict(source=contents, offset=len(contents[:offset].encode("utf-16-le")) // 2,
                                 keys=keys.replace("<Esc>", "\x1b"), expected="\n".join(lines),
                                 caret=len(before_cursor.encode("utf-16-le")) // 2))
        path = directory / "cases.json"
        path.write_text(json.dumps(fixtures), encoding="utf-8")
        return path


if __name__ == "__main__":
    unittest.main()
