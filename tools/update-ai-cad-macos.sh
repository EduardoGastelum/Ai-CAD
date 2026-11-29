#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later

set -euo pipefail

fail() {
    printf 'Ai-CAD: %s\n' "$*" >&2
    exit 1
}

mode=install
case "${1:-}" in
    "") ;;
    --check) mode=check ;;
    --configure-only) mode=configure ;;
    --build-only) mode=build ;;
    --help|-h)
        printf '%s\n' 'Usage: update-ai-cad-macos.sh [--check | --configure-only | --build-only]' \
            'Builds the GitHub development branch and installs ~/Applications/Ai-CAD.app.' \
            '--check verifies prerequisites and the remote branch. --configure-only stops after CMake configuration.' \
            '--build-only writes a verified app bundle into ~/Library/Caches/Ai-CAD/artifacts.'
        exit 0
        ;;
    *) fail "Unknown option: $1" ;;
esac
[[ $# -le 1 ]] || fail 'Use --help for accepted options.'

[[ "$(uname -s)" == Darwin ]] || fail 'This script requires macOS.'
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.pixi/bin"
command -v pixi >/dev/null || fail 'Install Pixi with brew install pixi.'
cc=$(xcrun --find clang) || fail 'Install Apple Command Line Tools with xcode-select --install.'
cxx=$(xcrun --find clang++) || fail 'Install Apple Command Line Tools with xcode-select --install.'

repo=https://github.com/EduardoGastelum/Ai-CAD.git
branch=Gaste/aihub-cad
app_name=Ai-CAD.app
app_identifier=com.eduardogastelum.ai-cad
app_dir="$HOME/Applications"
app="$app_dir/$app_name"
cache="$HOME/Library/Caches/Ai-CAD"
source_dir="$cache/source"

if [[ "$mode" == check ]]; then
    git ls-remote --exit-code --heads "$repo" "refs/heads/$branch"
    pixi --version
    printf 'Destination: %s\n' "$app"
    exit 0
fi

mkdir -p "$cache"
lock="$cache/rebuild.lock"
mkdir "$lock" 2>/dev/null || fail "An Ai-CAD build is already running, or left a lock at $lock."
staging=""
replacement=""
backup=""
cleanup() {
    if [[ -n "$backup" && -d "$backup" && ! -e "$app" ]]; then
        mv -- "$backup" "$app"
    fi
    [[ -z "$replacement" ]] || rm -rf -- "$replacement"
    [[ -z "$staging" ]] || rm -rf -- "$staging"
    rmdir "$lock"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Build in a dedicated checkout while the source project remains open in AI Hub.
if [[ ! -e "$source_dir" ]]; then
    git init -q "$source_dir"
fi
[[ -d "$source_dir/.git" ]] || fail "Expected a Git checkout at $source_dir."
cd "$source_dir"
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || fail "Build checkout has tracked changes: $source_dir."

git fetch --no-tags --depth 1 "$repo" "refs/heads/$branch"
git checkout -q --detach FETCH_HEAD
revision="$(git rev-parse HEAD)"
printf 'Building %s at %s\n' "$branch" "$revision"

pixi run --locked initialize
# Use the compiler paired with the installed macOS SDK.
pixi run --locked cmake --preset conda-macos-release \
    -DCMAKE_C_COMPILER="$cc" \
    -DCMAKE_CXX_COMPILER="$cxx" \
    -DFREECAD_3DCONNEXION_SUPPORT=None \
    -DFREECAD_USE_EXTERNAL_FMT=OFF \
    -DENABLE_DEVELOPER_TESTS=OFF
if [[ "$mode" == configure ]]; then
    printf 'CMake configured Ai-CAD at %s\n' "$source_dir/build/release"
    exit 0
fi

pixi run --locked cmake --build build/release
pixi run --locked cmake --install build/release

prefix="$(pixi run --locked python -c 'import sys; print(sys.prefix)')"
version_output="$(pixi run --locked "$prefix/bin/FreeCADCmd" --safe-mode --version)"
sed_version="$(pixi run --locked sed --version)"
[[ "$sed_version" == *"GNU sed"* ]] || fail 'The package builder needs GNU sed from the Pixi environment.'
version="$(printf '%s\n' "$version_output" | sed -nE 's/^FreeCAD ([0-9]+\.[0-9]+\.[0-9]+).*/\1/p')"
[[ -n "$version" ]] || fail "Unexpected FreeCAD command-line version output."

# Use the upstream macOS release bundle builder on a disposable packaging tree.
staging="$(mktemp -d "$cache/bundle.XXXXXX")"
git archive HEAD package/rattler-build/osx package/rattler-build/scripts | tar -x -C "$staging"
bundle_dir="$staging/package/rattler-build"
mkdir -p "$bundle_dir/.pixi/envs"
ln -s "$prefix" "$bundle_dir/.pixi/envs/default"
BUILD_TAG="$version" FREECAD_BUNDLE_APP_ONLY=true pixi run --locked /bin/bash -c \
    'cd "$1" && CC="$2" CXX="$3" exec /bin/bash create_bundle.sh' \
    bash "$bundle_dir/osx" "$cc" "$cxx"

bundled_app="$bundle_dir/osx/FreeCAD.app"
plist="$bundled_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName Ai-CAD" "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $app_identifier" "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$plist"
printf '%s\n' "$revision" > "$bundled_app/Contents/Resources/ai-cad-revision"
[[ -x "$bundled_app/Contents/MacOS/FreeCAD" ]] || fail 'The built application lacks its launcher.'
[[ -f "$bundled_app/Contents/Resources/Mod/FreeCADMCP/InitGui.py" ]] \
    || fail 'The built application lacks the integrated FreeCAD MCP module.'

# Verify a relocated copy and its code signature before installing.
prepared="$staging/$app_name"
mv -- "$bundled_app" "$prepared"
pixi run --locked python "$bundle_dir/scripts/relocate-ai-cad-macos.py" "$prefix" "$prepared"
/usr/bin/plutil -lint "$prepared/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - --timestamp=none "$prepared"
/usr/bin/codesign --verify --deep --strict "$prepared"
"$prepared/Contents/Resources/bin/freecadcmd" --safe-mode --version

if [[ "$mode" == build ]]; then
    mkdir -p "$cache/artifacts"
    artifact_dir="$(mktemp -d "$cache/artifacts/${revision:0:12}.XXXXXX")"
    mv -- "$prepared" "$artifact_dir/$app_name"
    printf 'Built %s from %s\n' "$artifact_dir/$app_name" "$revision"
    exit 0
fi

mkdir -p "$app_dir"
replacement="$(mktemp -d "$app_dir/.ai-cad-update.XXXXXX")"
next_app="$replacement/$app_name"
/usr/bin/ditto "$prepared" "$next_app"
/usr/bin/codesign --verify --deep --strict "$next_app"

if /bin/ps -ax -o command= | /usr/bin/awk -v prefix="$app/Contents/" \
    'index($0, prefix) == 1 { running = 1; exit } END { exit !running }'; then
    fail 'Quit Ai-CAD and rerun Update & Rebuild to install the new app.'
fi

[[ ! -L "$app" ]] || fail "The install destination is a symlink: $app."
if [[ -e "$app" ]]; then
    current_identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")"
    [[ "$current_identifier" == "$app_identifier" ]] || fail "Found a different app at $app."
    backup="$(mktemp -d "$app_dir/.ai-cad-backup.XXXXXX")/$app_name"
    mv -- "$app" "$backup"
fi
if ! mv -- "$next_app" "$app"; then
    fail 'Could not install the new app.'
fi

printf 'Installed %s from %s\n' "$app" "$revision"
[[ -z "$backup" ]] || printf 'Previous app: %s\n' "$backup"
