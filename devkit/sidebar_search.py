"""Run the sidebar's literal content search within the selected SSH filesystem."""
import json
import os
import re
import shlex
import signal
import subprocess
import sys


def git_arguments(root, query, excluded):
    # Git also supports arbitrary directories with --no-index. NUL delimiters
    # preserve filenames containing tabs, colons and newlines.
    command = ["git", "-C", root, "--no-pager", "-c", "color.grep=false", "-c", "grep.column=false",
               "-c", "grep.fullName=false", "grep", "--no-index",
               "--no-color", "--exclude-standard", "-I", "-F", "-n", "-z"]
    if query.lower() == query:
        command.append("-i")
    command.extend(["-e", query, "--", "."])
    command.extend(":(exclude,glob)" + pattern[1:] for pattern in excluded)
    return command


def parse_git_matches(stream, root, query):
    buffer = bytearray()
    while True:
        data = stream.read1(65536)
        if not data:
            break
        buffer.extend(data)
        start = 0
        while True:
            path_end = buffer.find(b"\0", start)
            number_end = buffer.find(b"\0", path_end + 1) if path_end >= 0 else -1
            end = buffer.find(b"\n", number_end + 1) if number_end >= 0 else -1
            if end < 0:
                break
            path = os.fsdecode(bytes(buffer[start:path_end]))
            line = buffer[number_end + 1:end].decode("utf-8", "replace")
            emit(os.path.join(root, path), int(buffer[path_end + 1:number_end]), line, query)
            start = end + 1
        del buffer[:start]


def emit(path, number, line, query):
    match = re.search(re.escape(query), line, re.IGNORECASE if query.lower() == query else 0)
    offset = match.start() if match else 0
    # Keep enough surrounding text to show a match deep in a long line.
    preview = line[max(0, offset - 80):offset + len(query) + 220]
    print(json.dumps({"type": "match", "data": {"path": {"text": path},
          "line_number": number, "lines": {"text": preview},
          "submatches": [{"start": len(line[:offset].encode("utf-8"))}]}}), flush=True)


def ssh_command(args, guest, options):
    if len(args) < 2 or args[-2] != "--" or not all(isinstance(a, str) for a in args):
        raise ValueError("SSH 接続設定を確認できません")
    if len(options) < 3 or options[-3] != "--" or not os.path.isabs(options[-1]):
        raise ValueError("検索フォルダを確認できません")
    root, query = options[-1], options[-2]
    excluded = [options[i + 1] for i, item in enumerate(options[:-3]) if item == "--glob"
                and options[i + 1].startswith("!")]
    # The first line selects the decoder on the Mac. User paths and search text
    # are quoted as individual arguments, including inside Docker's shell.
    select = ("if command -v rg >/dev/null 2>&1; then echo rg; exec " + shlex.join(["rg", *options])
              + "; else echo git; exec " + shlex.join(git_arguments(root, query, excluded)) + "; fi")
    remote = ["sh", "-c", select]
    if guest:
        if not re.fullmatch(r"[a-f0-9]{64}", guest):
            raise ValueError("コンテナ ID が不正です")
        remote = ["docker", "exec", guest, *remote]
    return ["/usr/bin/ssh", *args, shlex.join(remote)]


def search(command, root, query):
    with subprocess.Popen(command, stdout=subprocess.PIPE) as process:
        previous = signal.signal(signal.SIGTERM, lambda *_: process.terminate())
        try:
            decoder = process.stdout.readline(16)
            if decoder == b"rg\n":
                while chunk := process.stdout.read1(65536):
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
            elif decoder == b"git\n":
                parse_git_matches(process.stdout, root, query)
            else:
                raise ValueError("SSH 接続先で検索を開始できませんでした")
            return process.wait()
        finally:
            if process.poll() is None:
                process.terminate()
            signal.signal(signal.SIGTERM, previous)


if __name__ == "__main__":
    try:
        options = sys.argv[3:]
        command = ssh_command(json.loads(sys.argv[1]), sys.argv[2], options)
        sys.exit(search(command, options[-1], options[-2]))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
