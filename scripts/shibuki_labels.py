"""Apply product copy to display values, keeping lookup keys and protocol data intact."""
import plistlib
import re
import subprocess
from xml.parsers.expat import ExpatError

# Keep external destinations, identifiers and command-line syntax usable. The
# app speaks the upstream protocol even when its UI uses its own product name.
PROTECTED = re.compile(r"https?://[^\s`<>\"（）]+|[\w.+-]+@[\w.-]+\.[a-z]{2,}|"
                       r"(?:\$\{?)?CMUX_[A-Z0-9_]+|(?:com\.|io\.)[\w.-]*cmux[\w.-]*|"
                       r"cmux(?:-dev[\w.-]*)?://[^\s<>]+|(?:github\.com/[^\s`<>\"）]+)", re.I)
COMMAND = re.compile(r"(?<![\w/.-])cmux(?=\s+(?:--[\w-]+|(?:ssh|docs|help|guide|settings|config|reload-config|"
                     r"restore|restore-session|workspace|workspaces|surface|browser|remote|session|sessions|sidebar|"
                     r"cloud|vm|glaeda|vpn|dock|notifications?|keybind|open|login|logout|update|api|run|"
                     r"list-[\w-]+|new-[\w-]+|set-[\w-]+|[\w-]+-panel|[\w-]+-workspace)\b))")
PRODUCT = re.compile(r"(?<![A-Za-z0-9_/.-])cmux(?![A-Za-z0-9_./-])", re.I)
FILE = re.compile(r"(?<![\w/.-])(?:~/.config/cmux/)?cmux\.json\b", re.I)
EXPLICIT_NAMES = {"cmux.app": "shibuki.app", "cmux DevKit": "shibuki DevKit",
                  "cmux-managed": "shibuki-managed", "cmux-owned": "shibuki-owned",
                  "cmux-aware": "shibuki-aware", "cmux’s": "shibuki’s",
                  "~/.config/cmux/sidebars": "sidebars/"}


# These everyday settings describe behavior. Their low-level environment names
# are still available in the engine and diagnostics.
COPY = {
    "settings.automation.port.note": ("Each workspace has its own port range. New terminals inherit it.", "ワークスペースごとにポート範囲を割り当て、新しいターミナルに引き継ぎます。"),
    "settings.automation.portBase.subtitle": ("First port in the workspace range.", "ワークスペースに割り当てる最初のポート番号です。"),
    "settings.automation.socketOverrides.note": ("Environment overrides can change the control socket's availability, mode, and path.", "制御ソケットの有効・無効、モード、パスは環境変数でも指定できます。"),
    "settings.notifications.command.subtitle": ("Run a shell command when a notification arrives. The notification title, subtitle, and body are available to the command.", "通知を受け取るとシェルコマンドを実行します。コマンドには通知のタイトル、サブタイトル、本文が渡されます。"),
    "dock.empty.subtitle": ("Add controls to the project's Dock configuration.", "プロジェクトの Dock 設定でコントロールを追加できます。"),
    "automation.error.engineUnavailable": ("Automation is unavailable. Check the automation settings, then run sbk automation reload.", "自動化を利用できません。設定を確認してから sbk automation reload を実行してください。"),
    "notification.agentChat.serverUnavailable.bodyDefault": ("shibuki couldn't reach %@. Start the agent server or configure agentChat.startCommand in the settings file.", "shibuki から %@ に接続できません。エージェントサーバーを起動するか、設定ファイルで agentChat.startCommand を指定してください。"),
    "debug.tabBarBackdropLab.terminal.prompt": ("lawrence in ~/shibuki", "lawrence in ~/shibuki"),
}


def brand_text(value, locale, key="", settings_label=None):
    if key.startswith("about.licenses.") or key in ("NSHumanReadableCopyright", "NSPrincipalClass"):
        return value
    if key in COPY and locale in ("en", "ja"):
        return COPY[key][locale == "ja"]
    if key == "about.description":
        if locale == "ja":
            return "SSH・コンテナ・Git の作業をひとつのウィンドウにまとめるターミナル。"
        if locale == "en":
            return "A terminal for SSH workspaces, containers, and Git."
        # Translation of the upstream marketing tagline varies by language.
        if "based on cmux" in value:
            return "A terminal for SSH workspaces, containers, and Git."
    if key == "about.appName":
        return "shibuki"
    config = {"ja": "設定ファイル", "en": "settings file"}.get(locale, settings_label or "JSON")
    if key in {"menu.app.openCmuxSettingsFile", "settings.settingsJSON.openFile",
               "settings.app.settingsFile.openButton"} and locale in {"ja", "en"}:
        return "設定ファイルを開く" if locale == "ja" else "Open Settings File"
    if key in {"settings.section.settingsJSON", "command.cmuxConfig.subtitle"}:
        return "設定ファイル" if locale == "ja" else ("Settings File" if locale == "en" else config)
    if key in {"cli.help.usage", "config.validation.cli.pathRequired", "config.validation.cli.scopeRequired"}:
        value = value.replace("cmux ", "sbk ")
    if key.startswith("cli.") and ("Usage: cmux" in value or "`cmux " in value):
        value = value.replace("Usage: cmux ", "Usage: sbk ").replace("`cmux ", "`sbk ")
    def replace_text(part):
        for old,new in EXPLICIT_NAMES.items():
            part = part.replace(old,new)
        part = FILE.sub(config, part)
        def command_name(match):
            prefix = part[:match.start()].rsplit("\n", 1)[-1]
            command_context = (key.startswith(("cli.", "config.validation.cli.")) or
                               not prefix.strip() or prefix.endswith(("`", "Usage: ", "run ", "Run ", " $ ")))
            return "sbk" if command_context else "shibuki"
        part = COMMAND.sub(command_name, part)
        # Sentence-final punctuation and CJK text do not delimit identifiers.
        part = re.sub(r"(?<![\w/.-])cmux(?=\.(?:\s|$))", "shibuki", part, flags=re.I|re.ASCII)
        return PRODUCT.sub("shibuki", part)
    parts = []
    start = 0
    for match in PROTECTED.finditer(value):
        parts += [replace_text(value[start:match.start()]), match.group()]
        start = match.end()
    return "".join(parts) + replace_text(value[start:])


def read_table(path):
    try:
        return plistlib.loads(path.read_bytes())
    except (ValueError, plistlib.InvalidFileException, ExpatError) as error:
        # Swift package bundles can contain Apple's OpenStep/UTF-16 .strings.
        result = subprocess.run(["/usr/bin/plutil", "-convert", "binary1", "-o", "-", str(path)], capture_output=True)
        if result.returncode:
            raise ValueError(f"Cannot read localization at {path}") from error
        return plistlib.loads(result.stdout)


def brand_resources(resources, names):
    roots = [resources]
    roots.extend(resources.glob("*[Cc][Mm][Uu][Xx]*.bundle/Contents/Resources"))
    for root in roots:
        for folder in root.glob("*.lproj"):
            locale = folder.stem
            for table in [*folder.glob("*.strings"), *folder.glob("*.stringsdict")]:
                entries = read_table(table)
                def render(key, value):
                    if isinstance(value, dict):
                        return {k: render(key, v) for k, v in value.items()}
                    if isinstance(value, str):
                        return brand_text(value, locale, key, entries.get("settings.title"))
                    return value
                branded = {k: render(k,v) for k,v in entries.items()}
                if table.name == "InfoPlist.strings" and root == resources:
                    branded.update(names)
                if branded != entries:
                    table.write_bytes(plistlib.dumps(branded, fmt=plistlib.FMT_BINARY, sort_keys=False))
