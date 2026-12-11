#!/bin/bash
set -euo pipefail
apps=${1:?expected Applications directory}
bindir=${2:-"$HOME/.local/bin"}
if [[ "$apps" == /Applications ]]; then default_helpers="$HOME/Applications"; else default_helpers="$apps"; fi
helpers=${3:-"$default_helpers"}
resources=$(cd -- "$(dirname -- "$0")" && pwd)
hash() {
    /usr/bin/codesign -d --verbose=4 "$1" 2>&1 | /usr/bin/awk -F= '/^CDHash=/{print $2}'
}
install_bundle() (
    set -e
    dir=$1 old="$1/$2" target="$1/$3" name=$3 identifier=$4 archive=$5 expected=$(cat "$resources/$6")
    for path in "$old" "$target"; do
        if [[ -L "$path" ]] || { [[ -e "$path" ]] && [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$path/Contents/Info.plist")" != "$identifier" ]]; }; then
            echo "別のアプリがこのパスを使用しています。 $path" >&2; exit 1
        fi
    done
    if [[ ! -e "$old" && -d "$target" && "$(hash "$target" || true)" == "$expected" ]] &&
        /usr/bin/codesign --verify --deep --strict "$target"; then
        exit 0
    fi
    stage=$(/usr/bin/mktemp -d "$dir/.shibuki-update.XXXXXXXX")
    cleanup() {
        if [[ -e "$stage/keep-backup" ]]; then echo "更新前のアプリの保管先: $stage" >&2
        else /bin/rm -rf "$stage"; fi
    }
    trap cleanup EXIT
    /usr/bin/ditto -x -k "$resources/$archive" "$stage"
    bundle="$stage/$name"
    /usr/bin/codesign --verify --deep --strict "$bundle"
    [[ "$(hash "$bundle")" == "$expected" ]] || { echo "配布物を確認できませんでした。" >&2; exit 1; }
    /usr/bin/xcrun swift "$resources/replace.swift" "$old" "$target" "$bundle"
    lsreg=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    "$lsreg" -f "$target" >/dev/null 2>&1 || true
)
install_bundle "$apps" nmux.app shibuki.app com.cmuxterm.app.debug.devkit.preview shibuki-mac-arm64.zip app.cdhash
"$resources/install-sbk" "$apps/shibuki.app/Contents/Resources/bin/sbk" "$bindir"
if [[ -d "$helpers/cmux DevKit.app" || -d "$helpers/shibuki DevKit.app" ]]; then
    install_bundle "$helpers" "cmux DevKit.app" "shibuki DevKit.app" io.github.hiroyaiyori.cmux-devkit shibuki-devkit.zip helper.cdhash
fi
echo "shibuki をインストールしました。 $apps/shibuki.app"
