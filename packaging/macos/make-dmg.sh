#!/bin/bash
set -euo pipefail

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

if [[ $# -ne 2 ]]; then
    fail "Usage: bash packaging/macos/make-dmg.sh <agentbottle.app> <output.dmg>"
fi

app="${1%/}"
output="$2"
[[ "$app" = /* ]] || app="$PWD/$app"
[[ "$output" = /* ]] || output="$PWD/$output"

[[ "${app##*/}" = agentbottle.app && ! -L "$app" &&
    -f "$app/Contents/Info.plist" &&
    -f "$app/Contents/MacOS/agentbottle" && -x "$app/Contents/MacOS/agentbottle" &&
    -f "$app/Contents/Resources/agentbottle" && -x "$app/Contents/Resources/agentbottle" ]] ||
    fail "Choose a built agentbottle.app with the bundled terminal helper."
[[ "$output" = *.dmg && -d "${output%/*}" ]] ||
    fail "Choose a .dmg output path in an existing folder."

app="$(cd "$app" && pwd -P)"
source_root="$(cd "$(dirname "$0")/../.." && pwd -P)"
output_folder="$(cd "${output%/*}" && pwd -P)"
output="$output_folder/${output##*/}"
case "$output_folder/" in
    "$app/"*) fail "Choose an output folder outside the app." ;;
esac
[[ ! -e "$output" && ! -L "$output" ]] ||
    fail "The output already exists. Choose another path."

[[ "$output_folder/" != "$source_root/"* ]] ||
    fail "Choose an output folder outside the release checkout."
[[ -e "$source_root/.git" ]] || fail "Run packaging from the release Git checkout."
[[ -z "$(git -C "$source_root" status --porcelain --untracked-files=all)" ]] ||
    fail "The release checkout has uncommitted files."
version="$(sed -nE 's/^MARKETING_VERSION = ([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' "$source_root/Version.xcconfig")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Version.xcconfig must specify a release version."
release_commit="$(git -C "$source_root" rev-parse --verify "refs/tags/v$version^{commit}")" ||
    fail "Create the local release tag v$version first."
[[ "$release_commit" == "$(git -C "$source_root" rev-parse --verify HEAD)" ]] ||
    fail "The release tag v$version must match the checkout."
plist="$app/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion; do
    [[ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist")" == "$version" ]] ||
        fail "The app's $key does not match v$version."
done
[[ "$(/usr/libexec/PlistBuddy -c 'Print :AgentBottleGitCommit' "$plist")" == "$release_commit" ]] ||
    fail "Build the app from the clean v$version checkout before packaging."

for binary in "$app/Contents/MacOS/agentbottle" "$app/Contents/Resources/agentbottle"; do
    [[ "$(lipo -archs "$binary")" == arm64 ]] || fail "The app and helper must be ARM64."
done
codesign --verify --deep --strict "$app"
recipe_dir="$app/Contents/Resources/agentbottleKit_AgentBottleRecipes.bundle/Contents/Resources/BuildRecipes"
for script in "$source_root"/agentbottleKit/Sources/AgentBottleRecipes/BuildRecipes/*.sh; do
    cmp -s "$script" "$recipe_dir/${script##*/}" || fail "Bundled recipe ${script##*/} differs from v$version."
done

staging="$(mktemp -d "$output_folder/.agentbottle-dmg.XXXXXX")"
trap 'rm -r "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$staging/layout"
ditto "$app" "$staging/layout/agentbottle.app"
ln -s /Applications "$staging/layout/Applications"
diskutil image create from --format UDZO --volumeName agentBottle \
    "$staging/layout" "$staging/agentBottle.dmg"

mv -n "$staging/agentBottle.dmg" "$output"
[[ ! -e "$staging/agentBottle.dmg" ]] ||
    fail "The output already exists. Choose another path."
printf 'Created %s\n' "$output"
