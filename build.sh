#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

CACHE="${SESSION_DESK_CACHE_DIR:-$PWD/.build-cache}"
MODULE_CACHE="${SESSION_DESK_MODULE_CACHE:-${TMPDIR:-/tmp}/sessiondesk-module-cache}"
locked=0
if [[ "${1:-}" == "--locked-build" ]]; then
    locked=1
    shift
fi

mode=release
case "${1:-}" in
    "") ;;
    --dev) mode=dev ;;
    *) echo "Usage: ./build.sh [--dev]" >&2; exit 2 ;;
esac

default_app="Session Desk.app"
if [[ "$mode" == dev ]]; then
    default_app="$CACHE/Session Desk Dev.app"
fi
APP_BUNDLE="${SESSION_DESK_APP_DIR:-$default_app}"
APP="$APP_BUNDLE/Contents"
mkdir -p "$CACHE" "$MODULE_CACHE" "$APP/MacOS" "$APP/Resources"
bundle_id="$(cd "$APP_BUNDLE" && pwd -P | /usr/bin/shasum -a 256 | cut -d ' ' -f 1)"

# Serialize packaging of the same bundle, including the final signature.
if [[ "$locked" == 0 ]]; then
    exec /usr/bin/lockf -k "$CACHE/$bundle_id.app-build.lock" /bin/bash "$PWD/build.sh" --locked-build "$@"
fi

target="$(uname -m)-apple-macos26"
compiler="$(command -v swiftc)"
toolchain="$("$compiler" --version 2>&1)"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
sdk_build="$(xcrun --sdk macosx --show-sdk-build-version)"
TMP_BIN=""
trap 'if [[ -n "$TMP_BIN" ]]; then rm -f "$TMP_BIN"; fi' EXIT

fingerprint() {
    local inputs
    inputs="$(/usr/bin/shasum -a 256 build.sh scripts/swiftc.sh "$@")" || return
    printf '%s\n' "$compiler" "$toolchain" "$target" "$sdk" "$sdk_build" "${SDKROOT:-}" "$mode" \
        "${SESSION_DESK_SWIFT_THREADS:-4}" "$inputs" | /usr/bin/shasum -a 256 | cut -d ' ' -f 1
}

build_binary() {
    local name="$1" key="$2"
    shift 2
    local output="$APP/MacOS/$name" stamp="$CACHE/$bundle_id.$name.build-inputs"
    if [[ -x "$output" && -f "$stamp" && "${SESSION_DESK_REBUILD:-0}" != 1 ]] &&
        [[ "$(cat "$stamp")" == "$key $(/usr/bin/shasum -a 256 < "$output")" ]]; then
        echo "Reusing $name (Swift inputs unchanged)"
        return
    fi

    echo "Compiling $name"
    TMP_BIN="$(mktemp "$CACHE/$name.XXXXXX")"
    local link_output="$TMP_BIN"
    if [[ "$mode" == dev && "$name" == SessionDesk ]]; then
        link_output="$objects/SessionDesk"
    fi
    local compile_args=(-target "$target" -swift-version 6 -module-cache-path "$MODULE_CACHE" "$@" -o "$link_output")
    if [[ "$link_output" != "$TMP_BIN" ]]; then
        compile_args=(--incremental-dir "$objects" "${compile_args[@]}")
    fi
    ./scripts/swiftc.sh "${compile_args[@]}"
    if [[ "$link_output" != "$TMP_BIN" ]]; then
        cp -p "$link_output" "$TMP_BIN"
    fi
    mv "$TMP_BIN" "$output"
    TMP_BIN=""
}

app_sources=(Sources/*.swift)
app_key="$(fingerprint "${app_sources[@]}")"
hook_key="$(fingerprint Hook/main.swift Sources/HookEvent.swift)"
app_flags=(-O -whole-module-optimization)
if [[ "$mode" == dev ]]; then
    objects="$CACHE/dev-objects/$bundle_id"
    app_flags=(-Onone)
fi
build_binary SessionDesk "$app_key" -parse-as-library "${app_flags[@]}" "${app_sources[@]}"
build_binary sessiondesk-hook "$hook_key" -O Hook/main.swift Sources/HookEvent.swift
codesign --force --sign - "$APP/MacOS/sessiondesk-hook"

cp Info.plist "$APP/"
if [[ "$mode" == dev ]]; then
    plist="$APP/Info.plist"
    identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $identifier.dev"         -c 'Set :CFBundleName Session Desk Dev' -c 'Set :CFBundleDisplayName Session Desk Dev'         -c 'Delete :CFBundleURLTypes' "$plist"
fi
if [[ ! -f "$APP/Resources/Desk.icns" || SessionDesk.png -nt "$APP/Resources/Desk.icns" || Icon.swift -nt "$APP/Resources/Desk.icns" ]]; then
    swift -module-cache-path "$MODULE_CACHE" Icon.swift SessionDesk.png "$APP/Resources/Desk.icns"
fi
mkdir -p "$APP/Resources/Linux"
cp linux/sessions.py linux/usage.py "$APP/Resources/Linux/"
codesign --force --sign - "$APP_BUNDLE"
codesign --verify --strict "$APP_BUNDLE"

for binary in SessionDesk sessiondesk-hook; do
    key="$app_key"
    if [[ "$binary" == sessiondesk-hook ]]; then key="$hook_key"; fi
    checksum="$(/usr/bin/shasum -a 256 < "$APP/MacOS/$binary")"
    printf '%s %s\n' "$key" "$checksum" > "$CACHE/$bundle_id.$binary.build-inputs"
done
