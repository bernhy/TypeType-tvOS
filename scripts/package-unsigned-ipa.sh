#!/usr/bin/env bash
# Package the existing unsigned Release-appletvos build, never a simulator build.
set -euo pipefail

source_app="${1:?Usage: package-unsigned-ipa.sh RELEASE_APP OUTPUT_DIR}"
output_dir="${2:?Output directory required}"
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

test -d "$source_app"
mkdir -p "$stage/Payload"
app="$stage/Payload/TypeTypeTV.app"
ditto --norsrc "$source_app" "$app"
extension="$app/PlugIns/TypeTypeTVTopShelf.appex"
test -d "$extension"

plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Info.plist"; }
version="$(plist "$app" CFBundleShortVersionString)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
test "$(plist "$extension" CFBundleShortVersionString)" = "$version"
test "$(plist "$app" CFBundleVersion)" = "$(plist "$extension" CFBundleVersion)"
test "$(plist "$extension" CFBundleIdentifier)" = "$(plist "$app" CFBundleIdentifier).topshelf"
test "$(plist "$app" TopShelfAppGroupID)" = "$(plist "$extension" TopShelfAppGroupID)"

# An unexpected embedded framework/extension needs explicit signing/package
# review before publication; only these two targets are currently supported.
test "$(find "$app" -type d \( -name '*.appex' -o -name '*.framework' -o -name '*.app' \) | wc -l | tr -d '[:space:]')" = 2
for bundle in "$extension" "$app"; do
    test "$(plist "$bundle" CFBundleSupportedPlatforms:0)" = "AppleTVOS"
    executable="$bundle/$(plist "$bundle" CFBundleExecutable)"
    test "$(xcrun lipo -archs "$executable")" = "arm64"
    # Xcode normally emits unsigned code with CODE_SIGNING_ALLOWED=NO;
    # strip any linker-generated ad-hoc signature from the staged copy.
    if codesign -d "$bundle" >/dev/null 2>&1; then
        codesign --remove-signature "$bundle"
    fi
    if codesign -d "$bundle" >/dev/null 2>&1; then
        echo "Unexpected signature: $bundle" >&2
        exit 1
    fi
done
test -z "$(find "$app" \( -name embedded.mobileprovision -o -name embedded.provisionprofile -o -name _CodeSignature \) -print)"

ipa="TypeType-tvOS-${version}-unsigned.ipa"
ditto -c -k --norsrc --keepParent "$stage/Payload" "$output_dir/$ipa"
(
    cd "$output_dir"
    shasum -a 256 "$ipa" > SHA256SUMS.txt
    unzip -tq "$ipa"
)
echo "Packaged unsigned Apple TV ARM64 Release $version: $output_dir/$ipa"
