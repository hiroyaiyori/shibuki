"""Insert our two actions into JSONC while leaving existing settings and comments intact."""
import fcntl
import json
import os
import re
import sys
import tempfile
from pathlib import Path

TOKEN = re.compile(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/|\s+|[{}\[\],:]|[^\s{}\[\],:/"]+|.', re.S)


def tokens(text):
    return [m for m in TOKEN.finditer(text) if not (m[0].isspace() or m[0].startswith(("//", "/*")))]


def parse(items):
    return json.loads(" ".join(t[0] for i, t in enumerate(items)
                               if not (t[0] == "," and i+1 < len(items) and items[i+1][0] in ("}", "]"))))


def add_defaults(text, path, defaults):
    """Insert missing members at a JSONC object path, retaining existing source text."""
    ts = tokens(text)
    node = parse(ts)
    opening = 0
    for depth, key in enumerate(path):
        if not isinstance(node, dict):
            raise ValueError("Expected a cmux.json object at " + ".".join(path[:depth]))
        if key not in node:
            for part in reversed(path[depth:]):
                defaults = {part: defaults}
            break
        level = 0
        for i in range(opening + 1, len(ts)):
            token = ts[i][0]
            if level == 0 and token.startswith('"') and ts[i+1][0] == ":" and json.loads(token) == key:
                opening = i + 2
                break
            level += int(token in ("{", "[")) - int(token in ("}", "]"))
        node = node[key]
    if not isinstance(node, dict):
        raise ValueError("Expected a cmux.json object at " + ".".join(path))
    new = {key: value for key, value in defaults.items() if key not in node}
    if not new:
        return text
    content = json.dumps(new, ensure_ascii=False, indent=2)[1:-1].rstrip()
    at = ts[opening].end()
    return text[:at] + content + ("," if node else "") + "\n" + text[at:]


def insert_actions(text, client="0"*32):
    actions = {}
    for key, title in (("preview", "キャッシュでプレビュー"), ("graph", "Git Graph")):
        # Run in a separate, short-lived terminal even if the source runs an agent.
        command = ('"$HOME/.local/share/cmux-devkit/action" --client ' + client + ' --palette ' + key
                   + ' && exit')
        actions["cmux-devkit." + key] = {"type": "command", "title": title, "target": "newTabInCurrentPane", "command": command}
    text = add_defaults(text, ("actions",), actions)
    # AppKit dispatches Cmd-G to the DevKit service directly from the active
    # window. A command action would inject shell input into a new remote tab.
    # Retain any alternative Find Next shortcut the user already assigned.
    return add_defaults(text, ("shortcuts", "bindings"), {"findNext": None})


def main(path, client):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink():
        path = path.resolve(strict=True)
    with open(str(path) + ".cmux-write.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        old = path.read_text() if path.exists() else "{}\n"
        # Migrate exactly the signal commands from the initial local build.
        for key in ("graph", "preview"):
            obsolete = 'cmux set-status cmux-devkit-' + key + ' request && cmux clear-status cmux-devkit-' + key + '; exit'
            replacement = '"$HOME/.local/share/cmux-devkit/action" --client ' + client + ' --palette ' + key + ' && exit'
            old_config = parse(tokens(old))
            if old_config.get("actions", {}).get("cmux-devkit." + key, {}).get("command") == obsolete:
                old = old.replace(json.dumps(obsolete), json.dumps(replacement), 1)
        result = insert_actions(old, client)
        if path.exists() and result == path.read_text():
            return
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as tmp:
            tmp.write(result)
        os.chmod(tmp.name, path.stat().st_mode & 0o777 if path.exists() else 0o600)
        os.replace(tmp.name, path)


if __name__ == "__main__":
    main(Path(sys.argv[1]), __import__("uuid").UUID(sys.argv[2]).hex)
