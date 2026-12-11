"""Start or reuse a loopback-only gg belonging to this workspace and worktree."""
import fcntl
import hashlib
import http.client
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def healthy(url, root, require_live=False, container=None, require_fetch=False, client_build=None):
    match = re.fullmatch(r"http://127\.0\.0\.1:(\d{1,5})(\?view=[a-f0-9]{48})?", url)
    if not match or not 0 < int(match[1]) <= 65535:
        return False
    if bool(match[2]) != bool(container):
        return False
    conn = http.client.HTTPConnection("127.0.0.1", int(match[1]), timeout=1)
    try:
        conn.request("GET", "/api/status" + (match[2] or ""))
        response = conn.getresponse()
        if response.status != 200:
            return False
        status = json.loads(response.read(16384))
        if not isinstance(status, dict):
            return False
        return (status.get("name") == "git-graph" and status.get("root") == root
                and (client_build is None or status.get("clientBuild") == client_build)
                and status.get("container") == container
                and not status.get("initialSnapshot")
                and (not container or (status.get("fullContainerGraph") is True and status.get("containerRepositoryHistory") is True))
                and (not (container or require_fetch) or status.get("fetchOnReload") is True)
                and (not require_live or status.get("liveHistory") is True))
    except (OSError, ValueError, http.client.HTTPException):
        return False
    finally:
        conn.close()


def client_build_id(exe):
    try:
        return hashlib.sha256((Path(exe).parent.parent / "dist/client/index.html").read_bytes()).hexdigest()
    except FileNotFoundError:
        return None


def installed_container_gg(require_history=False, client_build=None):
    directory = Path.home() / ".local/share/cmux-devkit"
    exe = directory / "gg/bin/gg"
    if require_history and not (exe.parent.parent / ".container-repository-history-v1").is_file():
        return None
    if client_build is not None and client_build_id(exe) != client_build:
        return None
    try:
        verified = (directory / "gg-container-build").read_text().strip()
    except FileNotFoundError:
        return None
    return str(exe) if str(exe.resolve()) == verified and os.access(exe, os.X_OK) else None


def remember_container_repository(container, root):
    directory = Path.home() / ".local/share/cmux-devkit/container-repositories" / container
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    repositories = directory / "repositories.json"
    with (directory / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            paths = json.loads(repositories.read_text())
        except FileNotFoundError:
            paths = []
        if not isinstance(paths, list) or not all(isinstance(p, str) and os.path.isabs(p) for p in paths):
            raise ValueError("コンテナのリポジトリ履歴を読み取れません")
        if root not in paths:
            with tempfile.NamedTemporaryFile(dir=directory, mode="w", delete=False) as tmp:
                try:
                    json.dump([*paths, root], tmp)
                    tmp.flush()
                    os.replace(tmp.name, repositories)
                finally:
                    if os.path.exists(tmp.name):
                        os.unlink(tmp.name)
    return repositories


# Use the container's installed bridge, including versions which raise FileNotFoundError
# for the session record after a restore. Only that missing record uses the tab's fallback.
GUEST_CWD = """
import json, pathlib, runpy, sys
program, session, fallback = sys.argv[1:]
sys.argv = [program, "--cwd", session]
try:
    runpy.run_path(program, run_name="__main__")
except FileNotFoundError as error:
    if not error.filename or pathlib.Path(error.filename).name != "terminal-" + session:
        raise
    print(json.dumps(fallback))
"""


def main():
    request = json.load(sys.stdin)
    cwd = os.path.expanduser(request["cwd"])
    container = request.get("guest")
    script = globals().get("__file__")
    bundled = Path(script).resolve().parent.parent / "gg-macos/bin/gg" if script and not container else None
    if bundled and not os.access(bundled, os.X_OK):
        bundled = None
    client_build = request.get("client_build") or (client_build_id(bundled) if bundled else None)
    full_exe = None
    if container is not None:
        if not re.fullmatch(r"[0-9a-f]{64}", container) or not os.path.isabs(request["cwd"]):
            raise ValueError("Invalid container graph target")
        if request.get("session"):
            if not re.fullmatch(r"[a-f0-9]{32}", request["session"]) or not os.path.isabs(request["program"]):
                raise ValueError("Invalid guest session")
            request["cwd"] = json.loads(subprocess.check_output(["docker", "exec", container, "python3", "-I",
                "-c", GUEST_CWD, request["program"], request["session"], request["cwd"]], text=True, timeout=10))
            if not os.path.isabs(request["cwd"]):
                raise ValueError("Invalid guest cwd")
        result = subprocess.run(["docker", "exec", "-w", request["cwd"], "-e", "LC_ALL=C", container,
                                 "git", "rev-parse", "--show-toplevel"], text=True, capture_output=True, timeout=12)
        if result.returncode and "not a git repository" not in result.stderr:
            raise RuntimeError(result.stderr.strip() or "コンテナで Git を実行できません")
        if result.returncode:
            raise RuntimeError("コンテナ内の Git リポジトリに移動して ⌘G を押してください")
        root = result.stdout.rstrip("\n")
        full_exe = installed_container_gg(require_history=True, client_build=client_build)
        if not os.path.isabs(root):
            raise ValueError("Invalid container working directory")
    else:
        if not shutil.which("git"):
            raise RuntimeError("このマシンに Git が必要です")
        try:
            root = subprocess.check_output(["git", "-C", cwd, "rev-parse", "--show-toplevel"],
                                           text=True, stderr=subprocess.PIPE,
                                           env=dict(os.environ, LC_ALL="C")).rstrip("\n")
        except subprocess.CalledProcessError as error:
            detail = (error.stderr or "").strip()
            if not detail.startswith("fatal: not a git repository"):
                raise RuntimeError(detail or "Git の作業ツリーを確認できません") from error
            if not request.get("native") or not Path(cwd).is_dir():
                raise RuntimeError("Git の作業ツリーに移動して ⌘G を押してください") from error
            # The native repository picker can discover repositories below this directory.
            root = str(Path(cwd).resolve())
    if request.get("can_install_gg") and (sys.platform in ("linux", "darwin") or container):
        if not (full_exe if container else installed_container_gg(client_build=client_build)):
            print(json.dumps({"needs_gg": True}))
            return
    if container and not full_exe:
        raise RuntimeError("SSH ホストの gg を更新してから ⌘G を押してください。")
    registry = remember_container_repository(container, root) if container else None
    key = hashlib.sha256(json.dumps([request["workspace"], root] + ([container] if container else [])).encode()).hexdigest()
    state = Path.home() / ".cache/cmux-devkit/graphs" / key
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    with open(state / "lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        saved = state / "url"
        open_urls = [f"http://127.0.0.1:{port}" for port in request.get("open_ports", [])[:8]
                     if type(port) is int and 0 < port <= 65535]
        require_live = bool(bundled) or (Path.home() / ".local/share/cmux-devkit/gg-live-history").is_file()
        require_fetch = bool(bundled) or (Path.home() / ".local/share/cmux-devkit/gg-fetch-on-reload").is_file()
        previous = saved.read_text() if saved.exists() else ""
        url = next((u for u in dict.fromkeys([*open_urls, previous]) if healthy(u, root, require_live, container, require_fetch, client_build)), "")
        if not url:
            view = None
            if container:
                view = secrets.token_hex(24)
                command = [full_exe, "--no-open", root]
            else:
                candidates = [Path.home() / ".local/share/cmux-devkit/gg/bin/gg",
                              Path.home() / ".local/share/gg-cmux/package/bin/gg",
                              Path.home() / ".nix-profile/bin/bgg", Path("/opt/homebrew/bin/bgg"),
                              Path("/usr/local/bin/bgg")]
                exe = str(bundled) if bundled else (next((str(p) for p in candidates if os.access(p, os.X_OK)), None) or shutil.which("bgg"))
                if not exe:
                    raise RuntimeError("このマシンに通常版 gg が見つかりません。gg をインストールしてから ⌘G を押してください。")
                command = [exe, "--no-open", root]
            with open(state / "server.log", "w") as log:
                env = dict(os.environ, HOST="127.0.0.1")
                for key in ("GIT_GRAPH_REPOSITORIES_FILE", "GIT_GRAPH_CONTAINER", "GIT_GRAPH_VIEW_TOKEN", "GIT_GRAPH_CONTAINER_REPOSITORIES", "GIT_GRAPH_GUEST_EXECUTABLE"):
                    env.pop(key, None)
                if view:
                    env.update(GIT_GRAPH_CONTAINER=container, GIT_GRAPH_VIEW_TOKEN=view,
                               GIT_GRAPH_CONTAINER_REPOSITORIES=str(registry))
                proc = subprocess.Popen(command, cwd=state if container else root, env=env,
                                        stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
            deadline = time.monotonic() + 15
            try:
                while time.monotonic() < deadline:
                    line = (state / "server.log").read_text(errors="replace")
                    candidates = re.findall(r" on (http://127\.0\.0\.1:\d+(?:\?view=[a-f0-9]{48})?)\s", line)
                    candidate = candidates[-1] if candidates else ""
                    if candidate and view:
                        candidate += "?view=" + view
                    if candidate and healthy(candidate, root, require_live, container, require_fetch, client_build):
                        url = candidate
                        break
                    if proc.poll() is not None:
                        raise RuntimeError("gg startup failed: " + line[-500:])
                    time.sleep(.1)
                else:
                    raise RuntimeError("gg が 15 秒以内に起動しませんでした")
            except BaseException:
                if proc.poll() is None:
                    import signal
                    os.killpg(proc.pid, signal.SIGTERM)
                raise
        if url != previous:
            saved.write_text(url)
        print(json.dumps({"url": url, "root": root}))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
