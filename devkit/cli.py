#!/usr/bin/env python3
import argparse
import hashlib
import json
import os
import posixpath
import shlex
import subprocess
import sys
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from cache import Cache, locked
from cmux_api import Cmux, Viewer
from transport import HERE, Transfer, ssh

STATE = Path(os.environ.get("CMUX_DEVKIT_STATE", Path.home() / "Library/Application Support/cmux-devkit"))
CACHE = Path(os.environ.get("CMUX_DEVKIT_CACHE", Path.home() / "Library/Caches/cmux-devkit"))


def report(message):
    print(message, flush=True)


def graph_host(host, hosts):
    # Only connect via a registered spelling. Compare the actual OpenSSH
    # configuration, including identity, proxy and host-key options.
    def profile(alias):
        command = ssh(alias)
        result = subprocess.run([command[0], "-G", *command[1:]], capture_output=True, text=True, timeout=5)
        lines = result.stdout.splitlines()
        if result.returncode or not any(line.startswith("hostname ") for line in lines):
            return None
        ignored = {"host", "serveraliveinterval", "serveralivecountmax"}
        settings = [line for line in lines if line.partition(" ")[0] not in ignored]
        if any("%n" in setting or "%k" in setting for setting in settings):
            return None
        return settings

    candidates = []
    for entry in sorted(hosts.glob("*")):
        if entry.is_file():
            alias = entry.read_text().strip()
            if hashlib.sha256(alias.encode()).hexdigest() == entry.name:
                candidates.append(alias)
    if candidates:
        wanted = profile(host)
        if wanted:
            return next((alias for alias in candidates if profile(alias) == wanted), None)
    return None


def overview_port(surface, *, allow_repo=False):
    if surface["type"] != "browser":
        return None
    try:
        url = urlsplit(surface.get("url") or "")
        if (url.scheme == "http" and url.hostname in ("127.0.0.1", "localhost")
                and url.username is None and url.password is None and url.path in ("", "/")
                and (allow_repo or not parse_qs(url.query).get("repo"))):
            return url.port
    except ValueError:
        pass
    return None


def launch_graph(command, request, *, ssh_args=None, updater=None):
    def launch():
        result = subprocess.run(command, input=json.dumps(request), text=True, capture_output=True, timeout=35)
        if result.returncode:
            raise RuntimeError(result.stderr.strip() or "Git Graph を起動できません")
        return json.loads(result.stdout)

    if updater is None:
        graph = launch()
        if graph == {"needs_gg": True}:
            raise RuntimeError("この Mac の shibuki に SSH 用の Git Graph 更新キットが必要です")
        return graph
    request["can_install_gg"] = True
    graph = launch()
    if graph != {"needs_gg": True}:
        return graph

    # Two panes can open their first graph at once, including on different hosts.
    connection = hashlib.sha256(json.dumps(ssh_args).encode()).hexdigest()
    with locked(CACHE / "locks" / ("gg-install-" + connection)):
        graph = launch()
        if graph != {"needs_gg": True}:
            return graph
        report("この SSH ホストに Git Graph を準備しています…")
        subprocess.run(["/bin/bash", str(updater), "--workspace-ssh", *ssh_args], check=True)
        graph = launch()
        if graph == {"needs_gg": True}:
            raise RuntimeError("転送した Git Graph を SSH ホストで確認できません")
        return graph


def run(args):
    os.umask(0o077)
    api = Cmux()
    if args.command == "graph" and args.show and not os.environ.get("CMUX_SOCKET_PATH"):
        api.socket_path = api.call("socket-status")["socket_path"]
    if args.command == "container-click-frame":
        from container_click import path_menu, path_spans
        snapshot = path_menu(api, STATE, args.window)
        if snapshot and snapshot["paths"]:
            from click_hit import read_hit
            shot = api.call("shot", "--window", args.window, "--region", args.region, "--out", args.image)
            screen = snapshot.pop("screen")
            path = read_hit(args.image, args.x * shot["width"], args.y * shot["height"], screen)
            if path:
                snapshot["paths"] = [path]
                snapshot["rows"] = [dict(index=i, text=line.rstrip()) for i, line in enumerate(screen.splitlines())
                                    if any(p == path for _, _, p in path_spans(line))]
                print(json.dumps(snapshot))
        return
    if args.command == "container-path-menu":
        from container_click import path_menu
        print(json.dumps(path_menu(api, STATE)))
        return
    if args.command == "container-open-path":
        from container_click import open_picked
        open_picked(api, STATE, args.workspace, args.surface, args.binding, args.path, report)
        return
    if args.command == "container-selection":
        from container_click import open_selection
        open_selection(api, STATE, report)
        return
    if args.command == "client":
        import uuid
        STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
        from cache import locked
        with locked(STATE / "client.lock"):
            ident = STATE / "client"
            if not ident.exists():
                ident.write_text(uuid.uuid4().hex)
            print(uuid.UUID(ident.read_text().strip()).hex)
        return
    if args.command == "allow":
        ssh(args.host)  # validates the alias before saving
        hosts = STATE / "hosts"
        hosts.mkdir(parents=True, exist_ok=True)
        (hosts / hashlib.sha256(args.host.encode()).hexdigest()).write_text(args.host)
        return
    cache = Cache(CACHE)
    try:
        if args.command == "clean":
            used = cache.clean(api.tabs)
            if not args.quiet:
                report(f"キャッシュ {used/1e9:.2f} GB")
            return
        native = args.command == "graph" and args.show and getattr(args, "nmux", False)
        context_options = {"native_graph": True} if native else {}
        ws, host, cwd = api.context(args.workspace, **context_options)
        workspace_host = host
        if native:
            cwd = os.environ.get("NMUX_GRAPH_CWD") or cwd
            ssh_args = json.loads(os.environ.get("NMUX_GRAPH_SSH", "null"))
            if host is None:
                if ssh_args is not None:
                    raise RuntimeError("ワークスペースの接続先が変わりました。もう一度 ⌘G を押してください")
            elif not (isinstance(ssh_args, list) and all(isinstance(x, str) for x in ssh_args)
                      and ssh_args[-2:] == ["--", host]):
                raise RuntimeError("現在の SSH 接続設定を取得できません。もう一度 ⌘G を押してください")
        grouped = native and os.environ.get("NMUX_GROUPED") == "1"
        if host and not native:
            approved = STATE / "hosts" / hashlib.sha256(host.encode()).hexdigest()
            if not approved.is_file() or approved.read_text() != host:
                alias = graph_host(host, approved.parent) if args.command == "graph" and args.show else None
                if not alias:
                    raise RuntimeError(f"SSH 接続先 {workspace_host} は未登録です。Mac で ./setup {shlex.quote(workspace_host)} を実行してください")
                host = alias or host
        if args.command == "context":
            print(json.dumps({"workspace": ws["id"], "host": host, "cwd": cwd}))
            return
        target = args.path or ((cwd or "~") if args.command == "graph" else None)
        if not target:
            raise ValueError("対象の SSH パスを指定してください")
        if not target.startswith(("/", "~/")) and target != "~":
            if not cwd or not cwd.startswith("/"):
                raise ValueError("作業ディレクトリが取得できません。絶対パスを指定してください")
            target = posixpath.join(cwd, target)
        if args.command == "preview":
            allowed = {".mp4", ".mov", ".m4v", ".webm", ".mp3", ".m4a", ".wav", ".ogg",
                       ".jpg", ".jpeg", ".png", ".gif", ".webp", ".heic", ".avif", ".tif", ".tiff", ".bmp", ".pdf"}
            if Path(target).suffix.lower() not in allowed:
                raise ValueError("画像・動画・音声・PDF のパスを指定してください")
            cache.preview([host, target], Transfer(host, target), Viewer(api, ws["id"]), report, args.refresh)
            cache.clean(api.tabs)
            return
        report("Git Graph を確認中…")
        cache.db.execute("""CREATE TABLE IF NOT EXISTS graph_surface(
            ws TEXT, tab TEXT, url TEXT, origin TEXT, PRIMARY KEY(ws,tab))""")
        focused = api.tree().get("active") or {}
        origin = focused.get("surface_id") if focused.get("workspace_id") == ws["id"] else None
        if native and os.environ.get("NMUX_GRAPH_SURFACE"):
            origin = os.environ["NMUX_GRAPH_SURFACE"]
            if not any(s["id"].lower() == origin.lower() for pane in ws["panes"] for s in pane["surfaces"]):
                raise RuntimeError("操作元のタブが閉じています")
        if origin and not args.path and not args.show:
            old = cache.db.execute("SELECT origin FROM graph_surface WHERE ws=? AND tab=?",
                                   (ws["id"], origin)).fetchone()
            if old and old[0] in (api.tabs() or set()):
                api.call("focus-panel", "--workspace", ws["id"], "--panel", old[0], raw=True)
                report("元のターミナルを表示")
                return
        request = {"workspace": ws["id"], "cwd": target}
        if args.show:
            # A graph opened by hand has no DevKit cache entry yet.
            ports = []
            for pane in ws["panes"]:
                if native and origin and not any(s["id"].lower() == origin.lower() for s in pane["surfaces"]):
                    continue
                for surface in pane["surfaces"]:
                    title = (surface.get("title") or "").lower()
                    if title == "git-graph" or title.startswith("git graph"):
                        port = overview_port(surface, allow_repo=native)
                        if port and port not in ports:
                            ports.append(port)
            request["open_ports"] = ports
        if native and os.environ.get("NMUX_GRAPH_GUEST"):
            if not host:
                raise RuntimeError("コンテナの SSH 接続先を確認できません")
            request.update(guest=os.environ["NMUX_GRAPH_GUEST"], session=os.environ.get("NMUX_GRAPH_SESSION"),
                           program=os.environ.get("NMUX_GRAPH_PROGRAM"))
        if not native and host and not args.path and args.show:
            from container_click import binding_file
            path = binding_file(STATE, ws["id"])
            if path.is_file():
                binding = json.loads(path.read_text())
                if binding["host"] in (host, workspace_host):
                    request.update(guest=binding["container"], cwd=binding["root"])
        updater = HERE.parent / "gg-ssh-update/update-gg.command" if native and host else None
        if updater and updater.is_file():
            client_index = HERE.parent / "gg-macos/dist/client/index.html"
            if client_index.is_file():
                request["client_build"] = hashlib.sha256(client_index.read_bytes()).hexdigest()
        if native and host and (not request.get("guest") or (request.get("program") or "").endswith("/nmux-guest")):
            # First use is bootstrapped over POSIX sh; the runtime travels with gg.
            probe = ('p="$HOME/.local/share/cmux-devkit/gg"; '
                     'if [ -x "$p/bin/bun" ] && [ -r "$p/bin/gg-host.mjs" ]; then '
                     'exec "$p/bin/bun" "$p/bin/gg-host.mjs"; fi; '
                     """printf '%s\\n' '{"needs_gg":true}'""")
            if updater and updater.is_file():
                request["host_launcher"] = hashlib.sha256((updater.parent / "scripts/gg-host.mjs").read_bytes()).hexdigest()
            command = ["/usr/bin/ssh", *ssh_args, probe]
        elif not host and native:
            command = [sys.executable, str(HERE / "remote_graph.py")]
        else:
            source = (HERE / "remote_graph.py").read_text()
            prefix = ["/usr/bin/ssh", *ssh_args] if native else ssh(host)
            command = [*prefix, "python3 -c " + shlex.quote(source)]
        if native:
            request["native"] = True
        result_graph = launch_graph(command, request, ssh_args=ssh_args if native else None,
                                    updater=updater if updater and updater.is_file() else None)
        url = result_graph["url"]
        parsed = urlsplit(url)
        if (parsed.scheme != "http" or parsed.hostname != "127.0.0.1" or not parsed.port
                or parsed.username is not None or parsed.password is not None or parsed.path not in ("", "/")):
            raise RuntimeError("Git Graph が無効な URL を返しました")
        with cache.global_lock():
            ws, current_host, _ = api.context(ws["id"], **context_options)
            if current_host != workspace_host:
                raise RuntimeError("ワークスペースの接続先が変わりました。もう一度 ⌘G を押してください")
            if (native and os.environ.get("NMUX_GRAPH_NATIVE_TABS") == "1") or (grouped and request.get("guest")):
                # Use the same native SSH browser route as file previews. A generic
                # cloud port surface may discard the private URL query on restoration.
                if not posixpath.isabs(result_graph["root"]) or (request.get("guest") and not parse_qs(parsed.query).get("view")):
                    raise RuntimeError("Git Graph の URL とリポジトリを確認できません")
                report(json.dumps({"url": url, "root": result_graph["root"]}))
                return
            remembered = {r[0] for r in cache.db.execute("SELECT tab FROM graph_surface WHERE ws=? AND url=?",
                                                         (ws["id"], url))}
            for pane in ws["panes"]:
                for surface in pane["surfaces"]:
                    shown = surface.get("url")
                    if args.show:
                        same_server = (overview_port(surface) == parsed.port
                                       and parse_qs(urlsplit(shown or "").query).get("view") == parse_qs(parsed.query).get("view"))
                    else:
                        location = urlsplit(shown or "")
                        same_server = (location.scheme == "http" and location.hostname in ("localhost", "127.0.0.1")
                                       and location.port == urlsplit(url).port)
                    if surface["type"] == "browser" and (same_server or (not shown and surface["id"] in remembered)):
                        api.call("focus-panel", "--workspace", ws["id"], "--panel", surface["id"], raw=True)
                        if origin and origin != surface["id"]:
                            with cache.db:
                                cache.db.execute("INSERT OR REPLACE INTO graph_surface VALUES (?,?,?,?)",
                                                 (ws["id"], surface["id"], url, origin))
                        report(json.dumps({"surface": surface["id"]}) if grouped else "Git Graph を表示")
                        return
            parent_pane = next((p["id"] for p in ws["panes"] if grouped and any(s["id"].lower() == (origin or "").lower() for s in p["surfaces"])), None)
            pane_flags = ["--pane", parent_pane] if parent_pane else []
            created = api.call("new-surface", *pane_flags, "--type", "browser", "--workspace", ws["id"], "--url", url, "--focus", "true")
            if created.get("surface_id"):
                with cache.db:
                    cache.db.execute("INSERT OR REPLACE INTO graph_surface VALUES (?,?,?,?)",
                                     (ws["id"], created["surface_id"], url, origin))
        report(json.dumps({"surface": created["surface_id"]}) if grouped else "Git Graph を表示")
    finally:
        cache.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--workspace", help="shibuki workspace UUID (default: active remote workspace)")
    subs = parser.add_subparsers(dest="command", required=True)
    preview = subs.add_parser("preview")
    preview.add_argument("path")
    preview.add_argument("--refresh", action="store_true")
    graph = subs.add_parser("graph")
    graph.add_argument("--show", action="store_true", help="open or focus the graph, including from its own tab")
    graph.add_argument("--nmux", action="store_true", help=argparse.SUPPRESS)
    graph.add_argument("path", nargs="?")
    subs.add_parser("context")
    subs.add_parser("container-selection")
    subs.add_parser("container-path-menu")
    frame = subs.add_parser("container-click-frame")
    frame.add_argument("window")
    frame.add_argument("region")
    frame.add_argument("image")
    frame.add_argument("x", type=float)
    frame.add_argument("y", type=float)
    pick = subs.add_parser("container-open-path")
    pick.add_argument("--surface", required=True)
    pick.add_argument("--binding", required=True)
    pick.add_argument("path")
    subs.add_parser("client")
    subs.add_parser("clean").add_argument("--quiet", action="store_true")
    subs.add_parser("allow").add_argument("host")
    try:
        run(parser.parse_args())
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as exc:
        # Keep the last error locally so failures from a menu action can be read
        # after its brief on-screen feedback disappears.
        if str(exc):
            try:
                os.umask(0o077)
                STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
                (STATE / "last-error.txt").write_text(str(exc)[:4000] + "\n")
            except OSError:
                pass
        sys.exit(str(exc))


if __name__ == "__main__":
    main()
