#!/usr/bin/env python3
"""Package an ad-hoc signed shibuki build for a downloadable macOS preview."""
import argparse
import hashlib
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def clean_loader_paths(binary, signing_target, scratch):
    commands = run("otool", "-l", binary, capture_output=True, text=True).stdout
    paths = re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.+?) \(offset", commands)
    local = [p for p in paths if p.startswith(("/Users/", "/Volumes/", "/private/var/"))]
    if not local:
        return
    signature = run("codesign", "-dvv", signing_target, capture_output=True, text=True).stderr
    identifier = re.search(r"^Identifier=(.+)$", signature, re.MULTILINE).group(1)
    entitlements = run("codesign", "-d", "--entitlements", "-", "--xml", signing_target,
                       capture_output=True).stdout
    run("install_name_tool", *(arg for path in local for arg in ("-delete_rpath", path)), binary)
    sign = ["codesign", "--force", "--sign", "-", "--identifier", identifier]
    if entitlements:
        ent = scratch / "entitlements.plist"
        ent.write_bytes(entitlements)
        sign.extend(["--entitlements", ent, "--generate-entitlement-der"])
    run(*sign, signing_target)


def package(source, destination):
    run("codesign", "--verify", "--deep", "--strict", source)
    with tempfile.TemporaryDirectory(prefix="shibuki-package-") as tmp:
        stage = Path(tmp)
        app = stage / "shibuki.app"
        run("ditto", "--norsrc", "--noextattr", source, app)
        contents = app / "Contents"
        project = Path(__file__).resolve().parents[1]
        shutil.copyfile(project / "scripts/Bun-LICENSE.md", contents / "Resources/Bun-LICENSE.md")
        shutil.copyfile(project / "README.md", contents / "Resources/shibuki-guide.md")
        info = contents / "Info.plist"
        metadata = plistlib.loads(info.read_bytes())
        env = metadata["LSEnvironment"]
        for key in list(env):
            if str(env[key]).startswith(("/Users/", "/Volumes/", "/private/var/")):
                del env[key]
        env.pop("CMUX_REMOTE_DAEMON_ALLOW_LOCAL_BUILD", None)
        env["CMUX_SOCKET_MODE"] = "cmuxOnly"
        metadata["SUEnableAutomaticChecks"] = False
        metadata["SUAutomaticallyUpdate"] = False
        info.write_bytes(plistlib.dumps(metadata))
        for relative in ("Library/SystemExtensions/cmuxTunnel.systemextension",
                         "PlugIns/CmuxDockTilePlugin.plugin"):
            bundle = contents / relative
            bundle_info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
            clean_loader_paths(bundle / "Contents/MacOS" / bundle_info["CFBundleExecutable"], bundle, stage)
        for relative in ("Resources/bin/cmux", "MacOS/cmux DEV.debug.dylib"):
            binary = contents / relative
            clean_loader_paths(binary, binary, stage)
        clean_loader_paths(contents / "MacOS" / metadata["CFBundleExecutable"], app, stage)
        run("codesign", "--force", "--sign", "-", "--preserve-metadata=identifier,entitlements,flags", app)
        run("codesign", "--verify", "--deep", "--strict", app)
        archive = stage / destination.name
        run("ditto", "-c", "-k", "--norsrc", "--noextattr", "--keepParent", app, archive)
        run("unzip", "-tq", archive, stdout=subprocess.DEVNULL)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(archive, destination)
        digest = hashlib.sha256()
        with destination.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        destination.with_suffix(".sha256").write_text(f"{digest.hexdigest()}  {destination.name}\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("zip", type=Path)
    args = parser.parse_args()
    package(args.app.resolve(), args.zip.resolve())
