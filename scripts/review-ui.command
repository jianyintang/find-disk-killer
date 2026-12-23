#!/bin/zsh
# Local SwiftPM review session. Close with Command-Q to release the private build.
set -eu
cd -- "$(dirname -- "$0")/.."
root=$(mktemp -d "$PWD/.derivedData-review.XXXXXXXX")
export TMPDIR="$root/tmp/" CLANG_MODULE_CACHE_PATH="$root/clang" SWIFT_MODULECACHE_PATH="$root/swift"
mkdir -p "$TMPDIR" "$root/home"
derived="$root/DerivedData.noindex"
child=''
cleanup_review_session() {
    if [[ -n "$child" ]] && kill -0 "$child" 2>/dev/null; then
        kill -TERM "$child" 2>/dev/null || true
        wait "$child" 2>/dev/null || true
    fi
    local registry=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    if [[ -d "$derived" ]]; then
        while IFS= read -r -d '' bundle; do
            "$registry" -u "$bundle" >/dev/null 2>&1 || true
        done < <(find "$derived" -type d -name '*.app' -print0)
    fi
    if [[ -d "$root" && "$root" == "$PWD"/.derivedData-review.* ]]; then
        rm -rf -- "$root"
    fi
}
trap cleanup_review_session EXIT
trap 'exit 130' INT TERM HUP
export HOME="$root/home" CFFIXED_USER_HOME="$root/home" XDG_CACHE_HOME="$root/home/.cache"
swift build -c release --product FindDiskKiller --disable-automatic-resolution --scratch-path "$derived/SwiftPM" --jobs 6
export FINDDISKKILLER_VALIDATION_INSTANCE="review-$$"
"$derived/SwiftPM/release/FindDiskKiller" --show-main-window -appLanguage "${FDK_REVIEW_LANGUAGE:-zh-Hans}" &
child=$!
wait "$child"
child=''
