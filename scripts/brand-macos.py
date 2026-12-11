"""Apply shibuki branding to a staged macOS app before signing."""
import argparse
import hashlib
import json
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

from shibuki_labels import brand_resources, brand_text

root = Path(__file__).resolve().parents[1]


def update(path, changes):
    data = path.read_bytes()
    contents = plistlib.loads(data)
    if all(contents.get(key) == value for key, value in changes.items()):
        return
    contents.update(changes)
    fmt = plistlib.FMT_BINARY if data.startswith(b"bplist") else plistlib.FMT_XML
    path.write_bytes(plistlib.dumps(contents, fmt=fmt, sort_keys=False))


def install_icon(resources, bundle, source):
    master = root / "macos/Assets/shibuki.png"
    digest = hashlib.sha256(master.read_bytes()).hexdigest()
    if bundle.get("ShibukiIconSHA256") == digest and (resources / "ShibukiIcon.icns").is_file():
        return digest

    if source is None:
        revision = bundle["CMUXCommit"]
        catalogs = list((root / ".build").glob(f"cmux-{revision}*/Assets.xcassets"))
        if len(catalogs) != 1:
            raise SystemExit("Matching cmux assets missing. Run bash scripts/build-cmux --prepare-only.")
        source = catalogs[0]

    with tempfile.TemporaryDirectory() as tmp:
        stage = Path(tmp)
        catalog = stage / "Assets.xcassets"
        shutil.copytree(source, catalog)
        name = "ShibukiIcon"
        app_icons = catalog / f"{name}.appiconset"
        (catalog / "AppIcon-Debug.appiconset").rename(app_icons)
        # ICNS stores each size as a tagged PNG; actool's standalone fallback
        # omits the large sizes that some third-party launchers read directly.
        icon_types = {"16x16": (b"icp4", b"ic11"), "32x32": (b"icp5", b"ic12"),
                      "128x128": (b"ic07", b"ic13"), "256x256": (b"ic08", b"ic14"),
                      "512x512": (b"ic09", b"ic10")}
        chunks = []
        for slot in json.loads((app_icons / "Contents.json").read_text())["images"]:
            pixels = int(slot["size"].split("x")[0]) * int(slot["scale"].removesuffix("x"))
            subprocess.run(
                ["sips", "-z", str(pixels), str(pixels), master, "--out", app_icons / slot["filename"]],
                check=True,
                stdout=subprocess.DEVNULL,
            )
            kind = icon_types[slot["size"]][slot["scale"] == "2x"]
            png = (app_icons / slot["filename"]).read_bytes()
            chunks.append(struct.pack(">4sI", kind, len(png) + 8) + png)
        records = b"".join(chunks)
        (resources / f"{name}.icns").write_bytes(struct.pack(">4sI", b"icns", len(records) + 8) + records)
        # The running app and its Dock plug-in both load these by name.
        for mode in ("AppIconLight", "AppIconDark"):
            shutil.copyfile(master, catalog / f"{mode}.imageset" / f"{mode}.png")

        env = os.environ.copy()
        xcode = "/Applications/Xcode.app/Contents/Developer"
        if Path(xcode).is_dir():
            env.setdefault("DEVELOPER_DIR", xcode)
        compiled = stage / "compiled"
        compiled.mkdir()
        compilation = subprocess.run(
            ["xcrun", "actool", catalog, "--compile", compiled, "--platform", "macosx",
             "--target-device", "mac", "--minimum-deployment-target", bundle["LSMinimumSystemVersion"],
             "--app-icon", name, "--output-partial-info-plist", stage / "Icons.plist",
             "--output-format", "human-readable-text"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        if compilation.returncode:
            raise SystemExit(compilation.stdout)
        shutil.copyfile(compiled / "Assets.car", resources / "Assets.car")
    return digest


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("app", type=Path)
parser.add_argument("catalog", type=Path, nargs="?")
parser.add_argument("--reuse-bundled-tools", action="store_true",
                    help="rebrand an existing distribution with its prebuilt gg and guest binaries")
args = parser.parse_args()
app = args.app / "Contents"
info = app / "Info.plist"
bundle = plistlib.loads(info.read_bytes())
if bundle["CFBundleIdentifier"] != "com.cmuxterm.app.debug.devkit.preview":
    raise SystemExit("Expected the tagged DevKit bundle")

launcher = app / "Resources/bin/sbk"
shutil.copyfile(root / "bin/sbk", launcher)
launcher.chmod(0o755)
(launcher.parent / "nmux").unlink(missing_ok=True)
graph_tools = app / "Resources/devkit"
graph_tools.mkdir(exist_ok=True)
shutil.copyfile(root / "scripts/cmux-link", graph_tools / "cmux-link")
for module in (root / "devkit").glob("*.py"):
    shutil.copyfile(module, graph_tools / module.name)

(graph_tools / "portable_graph.py").unlink(missing_ok=True)
if args.reuse_bundled_tools:
    for name in ("devkit/nmux-guest-linux-aarch64", "devkit/nmux-guest-linux-x86_64",
                 "gg-macos/bin/gg", "gg-macos/bin/bun", "gg-ssh-update/update-gg.command"):
        if not os.access(app / "Resources" / name, os.X_OK):
            raise SystemExit(f"Prebuilt runtime missing: {name}")
    shutil.copyfile(root / "scripts/update-gg-ssh", app / "Resources/gg-ssh-update/update-gg.command")
else:
    subprocess.run([root / "scripts/build-guest-tools", graph_tools], check=True)
    subprocess.run(["bash", root / "scripts/build-gg-macos", app / "Resources/gg-macos"], check=True)
    subprocess.run([sys.executable, root / "scripts/build-gg-ssh", app / "Resources/gg-macos",
                    app / "Resources/gg-ssh-update"], check=True)

# The bundled default dark theme supplies the terminal and surrounding chrome.
theme = app / "Resources/ghostty/themes/Apple System Colors"
if theme.is_file():
    colors = theme.read_text()
    theme.write_text(colors.replace("background = #1e1e1e\n", "background = #1b2026\n"))

names = {"CFBundleName": "shibuki", "CFBundleDisplayName": "shibuki"}
update(info, {**names, "CFBundleIconName": "ShibukiIcon", "CFBundleIconFile": "ShibukiIcon",
              "ShibukiIconSHA256": install_icon(app / "Resources", bundle, args.catalog)})
(app / "Resources/AppIcon-Debug.icns").unlink(missing_ok=True)
brand_resources(app / "Resources", names)
update(info, {key: brand_text(value, "en", key) for key, value in bundle.items()
              if key.endswith("UsageDescription") and isinstance(value, str)})
# Activity Monitor and process prompts use the executable name independently
# of CFBundleDisplayName. The debug dylib retains its linked install name.
binary = app / "MacOS" / bundle["CFBundleExecutable"]
if binary.name != "shibuki":
    binary.rename(binary.with_name("shibuki"))
    update(info, {"CFBundleExecutable": "shibuki"})
for helper in ("cmux Computer Use.app",):
    helper_info = app / "Library" / helper / "Contents/Info.plist"
    if helper_info.is_file():
        meta = plistlib.loads(helper_info.read_bytes())
        labels = {k: brand_text(v, "en", k) for k, v in meta.items() if isinstance(v,str)
                  and (k in names or k.endswith("UsageDescription"))}
        if any(meta[k] != v for k, v in labels.items()):
            update(helper_info, labels)
            subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none",
                            "--preserve-metadata=identifier,entitlements,flags", helper_info.parent.parent], check=True)
guide = (root / "README.md").read_text()
(app / "Resources/shibuki-guide.md").write_text(guide.replace('<img src="macos/Assets/shibuki.png" alt="shibuki" width="96">\n\n', ""))
