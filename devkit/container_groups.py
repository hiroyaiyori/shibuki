"""Mac entry point for the SSH workspace's Docker picker and preview bridge."""
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import uuid

HERE = Path(__file__).resolve().parent

LIST_FILES = """
import json, os, sys
with os.scandir(sys.argv[1]) as entries:
    print(json.dumps([dict(name=e.name, directory=e.is_dir(follow_symlinks=False))
                      for e in entries if not e.name.startswith('.')
                      and (e.is_dir(follow_symlinks=False) or e.is_file(follow_symlinks=False))]))
"""

# Test the path in the selected container. Resolve directory components there
# before returning its identity; normalising ".." on the Mac breaks symlinks.
LOCATE = r"""
for path do
    if [ -d "$path" ]; then
        (cd -P "$path" && printf 'directory\000%s\000' "$PWD") && exit 0
    elif [ -f "$path" ]; then
        if [ -L "$path" ]; then path=$(readlink -f "$path") || continue; fi
        parent=${path%/*}
        (cd -P "${parent:-/}" && printf 'file\000%s/%s\000' "${PWD%/}" "${path##*/}") && exit 0
    fi
done
"""


# Ask the installed bridge to resolve the paths against the guest shell's cwd.
# Its file redirect is distinct from its directory listing and its 404.
RESOLVE_FILE = """
import http.client, json, sys
conn = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=20)
try:
    conn.request("GET", sys.argv[2])
    response = conn.getresponse()
    print(json.dumps(response.getheader("Location") if response.status == 303 else None))
finally:
    conn.close()
"""


PREPARE = """
import json, os, pathlib, subprocess, sys, tempfile
os.umask(0o077)
request = json.load(sys.stdin)
cid, ws = sys.argv[1:]
p = pathlib.Path.home()/'.local/share/cmux-devkit/container-links'
p.mkdir(mode=0o700, parents=True, exist_ok=True)
with tempfile.NamedTemporaryFile(dir=p, delete=False) as f:
    f.write(request['bridge'].encode())
os.replace(f.name, p/'bridge.py')
meta = json.loads(subprocess.check_output(['docker','exec',cid,'python3','-I','-c',
    'import json, os; print(json.dumps([os.getcwd(), os.path.expanduser("~")]))']))
root, home = meta
name = subprocess.check_output(['docker','inspect','--type','container','--format','{{.Name}}',cid], text=True).strip().lstrip('/')
options = dict(container=cid, click_root=root, workspace=ws)
out = subprocess.check_output([sys.executable, str(p/'bridge.py'), '--install', json.dumps(options)],
                              input=request['worker'], text=True)
details = json.loads(out.splitlines()[-1])
print(json.dumps(dict(details, root=root, home=home, name=name)))
"""


# Restore older Python-backed sessions in place. A new minimal image only
# receives one static executable, in its own user's home directory.
GUEST_PROBE = 'if command -v python3 >/dev/null 2>&1; then echo python3; else uname -m; fi'
GUEST_INSTALL = """
set -eu
umask 077
dir="$HOME/.local/share/nmux/guest/$1"
mkdir -p "$dir"
part=$(mktemp "$dir/.install.XXXXXX")
trap 'rm -f "$part"' 0
cat > "$part"
chmod 700 "$part"
mv -f "$part" "$dir/nmux-guest"
printf '%s\n' "$dir/nmux-guest"
"""


def prepare_minimal(ssh_args, cid, host):
    def remote(command, payload=None):
        result = subprocess.run(["/usr/bin/ssh", *ssh_args, shlex.join(command)], input=payload,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        if result.returncode:
            raise RuntimeError(result.stderr.decode(errors="replace").strip() or "Docker 操作に失敗しました")
        return result.stdout.decode()
    # The streaming preview uses Python on both sides. Fall back to the
    # static helper whenever either side lacks it.
    probe = ('if command -v python3 >/dev/null 2>&1; then exec docker "$@"; '
             'else exec docker exec "$2" uname -m; fi')
    arch = remote(["sh", "-c", probe, "nmux", "exec", cid, "sh", "-c", GUEST_PROBE]).strip()
    if arch == "python3":
        return None
    arch = {"arm64": "aarch64", "amd64": "x86_64"}.get(arch, arch)
    if arch not in ("aarch64", "x86_64"):
        raise ValueError("このコンテナの CPU に対応する補助プログラムがありません: " + arch)
    binary = (HERE / ("nmux-guest-linux-" + arch)).read_bytes()
    identity = hashlib.sha256(binary).hexdigest()
    program = remote(["docker", "exec", "-i", cid, "sh", "-c", GUEST_INSTALL, "nmux", identity], binary).rstrip("\n")
    if not os.path.isabs(program) or not program.endswith("/" + identity + "/nmux-guest"):
        raise ValueError("コンテナ用プログラムの配置先を確認できません")
    root, home = json.loads(remote(["docker", "exec", cid, program, "--meta"]))
    name = remote(["docker", "inspect", "--type", "container", "--format", "{{.Name}}", cid]).strip().lstrip("/")
    return dict(host=host, container=cid, program=program, name=name, root=root, home=home, port=0, key="")


def execute(argv, env):
    mode, host = argv[:2]
    args = json.loads(env["NMUX_GRAPH_SSH"])
    if not isinstance(args, list) or args[-2:] != ["--", host] or not all(isinstance(a, str) for a in args):
        raise ValueError("SSH ワークスペースの接続情報が一致しません")
    if mode == "list":
        command = ["docker", "ps", "--no-trunc", "--format", "{{.ID}}\t{{.Names}}\t{{.Image}}"]
        payload = None
    elif mode == "locate":
        cid, *paths = argv[2:]
        if ((cid and not re.fullmatch(r"[a-f0-9]{64}", cid)) or not 1 <= len(paths) <= 12
                or any(not os.path.isabs(path) or "\0" in path or len(os.fsencode(path)) > 4096 for path in paths)):
            raise ValueError("コンテナのパスを確認できません")
        prefix = ["docker", "exec", cid] if cid else []
        command = [*prefix, "sh", "-c", LOCATE, "nmux", *paths]
        payload = None
    elif mode in ("resolve-file", "resolve-ticket"):
        port, ticket = argv[2:]
        if not port.isascii() or not port.isdigit() or not 1 <= int(port) <= 65535 or not re.fullmatch(
            r"/open/v1/[0-9a-f]{32}/[A-Za-z0-9_-]{1,32768}/[0-9a-f]{64}", ticket
        ):
            raise ValueError("Invalid preview ticket")
        command = ["python3", "-I", "-c", RESOLVE_FILE, port, ticket]
        payload = None
    elif mode == "cwd":
        cid, program, session = argv[2:]
        if (not re.fullmatch(r"[0-9a-f]{64}", cid) or not os.path.isabs(program)
                or not re.fullmatch(r"[0-9a-f]{32}", session)):
            raise ValueError("Invalid container session")
        worker = [program] if program.endswith("/nmux-guest") else ["python3", "-I", program]
        command = ["docker", "exec", cid, *worker, "--cwd", session]
        payload = None
    elif mode == "files":
        cid, path = argv[2:4]
        program = argv[4] if len(argv) == 5 else ""
        if not re.fullmatch(r"[0-9a-f]{64}", cid) or not os.path.isabs(path):
            raise ValueError("Invalid container directory")
        if os.path.isabs(program) and program.endswith("/nmux-guest"):
            command = ["docker", "exec", cid, program, "--list", path]
        else:
            command = ["docker", "exec", cid, "python3", "-I", "-c", LIST_FILES, path]
        payload = None
    elif mode == "prepare":
        cid, workspace = argv[2:]
        if not re.fullmatch(r"[0-9a-f]{64}", cid):
            raise ValueError("Invalid container ID")
        minimal = prepare_minimal(args, cid, host)
        if minimal is not None:
            return minimal
        command = ["python3", "-c", PREPARE, cid, uuid.UUID(workspace).hex]
        worker = HERE / "cmux-link"
        if not worker.exists():
            worker = HERE.parent / "scripts/cmux-link"
        payload = json.dumps({"worker": worker.read_text(), "bridge": (HERE / "container_bridge.py").read_text()})
    else:
        raise ValueError("Unknown Docker action")
    result = subprocess.run(["/usr/bin/ssh", *args, shlex.join(command)], input=payload, capture_output=True,
                            text=mode != "locate", timeout=90)
    if result.returncode:
        reason = result.stderr.decode(errors="replace") if isinstance(result.stderr, bytes) else result.stderr
        raise RuntimeError(reason.strip() or "リモートファイル操作に失敗しました")
    if mode == "list":
        rows = []
        for line in result.stdout.splitlines():
            cid, name, image = line.split("\t")
            if not re.fullmatch(r"[0-9a-f]{64}", cid):
                raise ValueError("Invalid container ID in docker ps")
            rows.append(dict(id=cid, name=name, image=image))
        return sorted(rows, key=lambda item: item["name"])
    if mode == "locate":
        if not result.stdout:
            return None
        kind, path, end = result.stdout.decode().split("\0")
        if end or kind not in ("file", "directory") or not os.path.isabs(path):
            raise ValueError("コンテナのパスを確認できません")
        return dict(path=path, directory=kind == "directory")
    if mode in ("resolve-file", "resolve-ticket"):
        location = json.loads(result.stdout)
        if isinstance(location, str) and re.fullmatch(r"/[0-9a-f]{48}/[^/?#\\\s]+(?:\?player=1)?", location):
            return location
        if mode == "resolve-ticket" and isinstance(location, str) and re.fullmatch(r"/d/[0-9a-f]{48}/[^/?#\\\s]+/", location):
            return location
        return None
    if mode in ("cwd", "files"):
        return json.loads(result.stdout)
    details = json.loads(result.stdout)
    details["host"] = host
    return details


if __name__ == "__main__":
    try:
        print(json.dumps(execute(sys.argv[1:], os.environ)))
    except (OSError, ValueError, RuntimeError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
