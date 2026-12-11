import base64
import hashlib
import hmac
import io
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
import uuid
from unittest.mock import patch
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'devkit'))
from container_bridge import Handler
from container_click import bind


class HTTPStream:
    def __init__(self, request):
        self.request = io.BytesIO(request)
        self.response = bytearray()

    def makefile(self, *args):
        return self.request

    def sendall(self, data):
        self.response.extend(data)


class NativeClick(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.key = secrets.token_bytes(32)
        self.workspace = uuid.uuid4()
        (self.home / self.workspace.hex).write_bytes(self.key)
        state = self.home / '.cache/cmux-devkit/container-links'
        state.mkdir(mode=0o700, parents=True)
        (state / 'port').write_text('4567')
        self.report = self.home / '日本のレポート.md'
        self.report.write_text('report')
        self.video = self.home / 'full_vid.mp4'
        self.video.write_bytes(bytes(range(64)))
        worker = [sys.executable, str(ROOT / 'scripts/cmux-link')]
        self.server = SimpleNamespace(click_keys=self.home, slots=threading.BoundedSemaphore(1),
                                      publisher=[*worker, '--publish-candidates'],
                                      reader=[*worker, '--read-request'], server_port=4567)

    def ticket(self, paths, expiry=None):
        exp = int(time.time()) + 120 if expiry is None else expiry
        data = json.dumps(dict(paths=list(map(str, paths)), expires=exp)).encode()
        payload = base64.urlsafe_b64encode(data).decode().rstrip('=')
        signature = hmac.new(self.key, payload.encode(), hashlib.sha256).hexdigest()
        return f'/open/v1/{self.workspace.hex}/{payload}/{signature}'

    def request(self, path, host='localhost:55555', extra=''):
        wire = HTTPStream(f'GET {path} HTTP/1.0\r\nHost: {host}\r\n{extra}\r\n'.encode())
        with patch.dict(os.environ, HOME=str(self.home)):
            Handler(wire, ('127.0.0.1', 12345), self.server)
        header, body = bytes(wire.response).split(b'\r\n\r\n', 1)
        lines = header.decode().split('\r\n')
        return int(lines[0].split()[1]), dict(line.split(': ', 1) for line in lines[1:]), body

    def test_markdown_folder_media_and_missing(self):
        for path, expected in ((self.report, b'report'), (self.home, b'full_vid.mp4?player=1'), (self.video, b'<video controls')):
            status, headers, _ = self.request(self.ticket([self.home / 'missing', path]))
            self.assertEqual(status, 303)
            self.assertTrue(headers['Location'].startswith('/'))
            location = headers['Location']
            status, page_headers, body = self.request(location)
            self.assertEqual(status, 200)
            self.assertIn(expected, body)
            if path == self.video:
                self.assertTrue(location.endswith('?player=1'))
                self.assertIn("media-src 'self'", page_headers['Content-Security-Policy'])
                self.assertIn("connect-src 'self'", page_headers['Content-Security-Policy'])
                self.assertIn(b'URL.createObjectURL', body)
                self.assertIn(b'data-size="64"', body)
                raw = urlsplit(location).path
                self.assertIn(f'src="{raw}"'.encode(), body)
                self.assertIn(b'<video controls', self.request(raw, extra='Sec-Fetch-Dest: document\r\n')[2])
                status, _, body = self.request(raw, extra='Range: bytes=3-8\r\nSec-Fetch-Dest: video\r\n')
                self.assertEqual((status, body), (206, bytes(range(3, 9))))
                self.assertEqual(self.request('/' + '0' * 48 + '/full_vid.mp4?player=1')[0], 404)
                with self.video.open("r+b") as movie:
                    movie.truncate(32 * 1024 * 1024)
                _, headers, large = self.request(location)
                self.assertNotIn("connect-src", headers['Content-Security-Policy'])
                self.assertNotIn(b'URL.createObjectURL', large)
                self.assertIn(f' src="{raw}"'.encode(), large)
        self.assertEqual(self.request(self.ticket([self.home / 'missing']))[0], 404)

    def test_dotted_directory_extensionless_source_and_inert_html(self):
        folder = self.home / "project.v2"
        folder.mkdir()
        for name in ("Dockerfile", "index.html", "script.swift"):
            body = "<script>alert(1)</script>".encode()
            (folder / name).write_bytes(body)
            status, headers, _ = self.request(self.ticket([folder / name]))
            self.assertEqual(status, 303)
            status, headers, data = self.request(headers["Location"])
            self.assertEqual((status, data), (200, body))
            self.assertTrue(headers["Content-Type"].startswith("text/plain"))
        (folder / "asset.bin").write_bytes(b"\xff\x00")
        status, headers, _ = self.request(self.ticket([folder]))
        self.assertEqual(status, 303)
        status, _, listing = self.request(headers["Location"])
        self.assertTrue(all(name in listing for name in (b"Dockerfile", b"asset.bin", b"index.html")))
        status, hdr, data = self.request(headers["Location"] + "asset.bin")
        self.assertEqual((status, hdr["Content-Type"], data), (200, "application/octet-stream", b"\xff\x00"))

    def test_relative_click_is_bound_to_the_guest_shell_session(self):
        def signed(session):
            data = json.dumps(dict(paths=["./same.txt"], session=session, expires=int(time.time()) + 60)).encode()
            ticket = base64.urlsafe_b64encode(data).rstrip(b"=").decode()
            sig = hmac.new(self.key, ticket.encode(), hashlib.sha256).hexdigest()
            return f"/open/v1/{self.workspace.hex}/{ticket}/{sig}"

        for dirname in ("backend", "frontend"):
            session = uuid.uuid4().hex
            folder = self.home / dirname
            folder.mkdir()
            (folder / "same.txt").write_text(dirname)
            state = self.home / ".cache/cmux-devkit/container-links"
            (state / ("terminal-" + session)).write_text(json.dumps(dict(pid=999999, birth="0", cwd=str(folder))))
            status, headers, _ = self.request(signed(session))
            self.assertEqual(status, 303)
            self.assertEqual(self.request(headers["Location"])[2].decode(), dirname)
        self.assertEqual(self.request(signed("../other"))[0], 403)

    def test_only_valid_registered_clicks_can_publish(self):
        url = self.ticket([self.report])
        tampered = url[:-1] + ('1' if url.endswith('0') else '0')
        with patch('container_bridge.subprocess.run') as run:
            for path in (tampered, url.replace(self.workspace.hex, uuid.uuid4().hex),
                         self.ticket([self.report], int(time.time()) - 10), self.ticket(['relative'])):
                self.assertEqual(self.request(path)[0], 403)
            self.assertEqual(self.request(url, host='example.org')[0], 403)
            run.assert_not_called()

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS Swift and Ghostty')
    def test_clicks_after_wide_text_and_across_soft_wraps(self):
        pin = '12023d89feb5425c766ba05e8d8e4cfc176e3991'
        repo = ROOT / '.build' / ('cmux-' + pin)
        headers = repo / 'ghostty/include'
        if not (headers / 'ghostty.h').is_file():
            self.skipTest('requires the local cmux source and Ghostty submodule from scripts/build-cmux')
        fixture = ROOT / 'tests/native-grid'
        core = repo / 'Packages/macOS/CmuxTerminalCore/Sources/CmuxTerminalCore'
        tokens = core / 'PathResolution/String+TerminalPathTokens.swift'
        obj, binary = self.home / 'fixture.o', self.home / 'grid-test'
        subprocess.run(['xcrun', 'clang', '-I', str(headers), '-c', str(fixture / 'GridFixture.c'),
                        '-o', str(obj)], check=True)
        subprocess.run(['xcrun', 'swiftc', '-module-cache-path', str(self.home / 'modules'),
                        '-import-objc-header', str(fixture / 'GridFixture.h'), '-Xcc', '-iquote', '-Xcc', str(headers),
                        str(ROOT / 'native-click/TerminalGridPath.swift'), str(tokens),
                        str(core / 'PathResolution/RemoteTerminalPathResolver.swift'),
                        str(fixture / 'main.swift'), str(obj), '-o', str(binary)], check=True)
        subprocess.run([str(binary)], check=True)

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS CryptoKit')
    def test_native_swift_url_opens_at_the_bridge(self):
        main = self.home / 'main.swift'
        main.write_text('''import Foundation
let args = CommandLine.arguments
let home = URL(fileURLWithPath: args[1])
let workspace = UUID(uuidString: args[2])!
precondition(WorkspacePathPreview.load(workspace: UUID(), destination: "test", home: home) == nil)
precondition(WorkspacePathPreview.load(workspace: workspace, destination: "other", home: home) == nil)
let config = WorkspacePathPreview.load(workspace: workspace, destination: "test", home: home)!
precondition(config.url(workspace: workspace, paths: ["/project/code.swift"]) != nil)
print(config.url(workspace: workspace, paths: [config.root + "/" + args[3]])!.absoluteString)
''')
        bind(self.home / 'Library/Application Support/cmux-devkit', str(self.workspace),
             'test', 'a' * 64, str(self.home), 4567, self.key.hex())
        binary = self.home / 'click'
        subprocess.run(['xcrun', 'swiftc', '-module-cache-path', str(self.home / 'modules'),
                        str(ROOT / 'native-click/WorkspacePathPreview.swift'), str(main), '-o', str(binary)], check=True)
        url = subprocess.check_output([str(binary), str(self.home), str(self.workspace), self.report.name], text=True)
        parts = urlsplit(url.strip())
        self.assertEqual(parts.netloc, 'localhost:4567')
        self.assertEqual(self.request(parts.path)[0], 303)
