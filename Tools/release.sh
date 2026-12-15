#!/bin/bash
# Called from the project root. Only a named Keychain profile opts into Apple submission.
set -euo pipefail

dist=${1:?expected a distribution directory}
swift=${SWIFT:-swift}
identity=${SIGNING_IDENTITY:--}
profile=${NOTARY_PROFILE:-}
version=$(plutil -extract CFBundleShortVersionString raw NoteObs/Info.plist)
build=$(plutil -extract CFBundleVersion raw NoteObs/Info.plist)
[[ $version =~ ^[0-9]+(\.[0-9]+)+$ && $build =~ ^[0-9]+$ ]] || exit 1
if [[ -n $profile && $identity == "-" ]]; then
    echo "Notarization requires SIGNING_IDENTITY." >&2
    exit 1
fi
if [[ -n ${RELEASE_TAG:-} && $RELEASE_TAG != "v$version" ]]; then
    echo "Expected tag v$version for this Info.plist." >&2
    exit 1
fi

mkdir -p "$dist"
stage=$(mktemp -d "$dist/.noteobs-release.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/image/NoteObs.app"
exe="$app/Contents/MacOS/NoteObs"
archive="NoteObs-$version-macOS-Release.zip"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp NoteObs/Info.plist "$app/Contents/"
cp Assets/AppIcon.icns LICENSE "$app/Contents/Resources/"
printf 'APPL????' > "$app/Contents/PkgInfo"

slices=()
for arch in arm64 x86_64; do
    triple="$arch-apple-macosx13.0"
    "$swift" build -c release --triple "$triple"
    bin=$("$swift" build -c release --triple "$triple" --show-bin-path)
    slices+=("$bin/NoteObs")
done
lipo -create "${slices[@]}" -output "$exe"
lipo "$exe" -verify_arch arm64 x86_64

timestamp=--timestamp
if [[ $identity == "-" ]]; then timestamp=--timestamp=none; fi
codesign --force --options runtime "$timestamp" --sign "$identity" "$app"
codesign --verify --strict --all-architectures "$app"
"$exe" --verify

if [[ -n $profile ]]; then
    ditto -c -k --keepParent "$app" "$stage/submission.zip"
    xcrun notarytool submit "$stage/submission.zip" --keychain-profile "$profile" --wait
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
fi

ditto -c -k --keepParent "$app" "$stage/$archive"
unzip -tq "$stage/$archive"
ln -s /Applications "$stage/image/Applications"
hdiutil create -quiet -volname NoteObs -srcfolder "$stage/image" -format UDZO "$stage/NoteObs.dmg"
if [[ $identity != "-" ]]; then
    codesign --timestamp --sign "$identity" "$stage/NoteObs.dmg"
    codesign --verify "$stage/NoteObs.dmg"
fi
if [[ -n $profile ]]; then
    xcrun notarytool submit "$stage/NoteObs.dmg" --keychain-profile "$profile" --wait
    xcrun stapler staple "$stage/NoteObs.dmg"
    xcrun stapler validate "$stage/NoteObs.dmg"
fi
hdiutil verify -quiet "$stage/NoteObs.dmg"
(
    cd "$stage"
    shasum -a 256 "$archive" NoteObs.dmg > SHA256SUMS
    shasum -a 256 -c SHA256SUMS
)

# Replace previous outputs only after the new release passed all checks.
if [[ -e "$dist/NoteObs.app" ]]; then mv "$dist/NoteObs.app" "$stage/previous.app"; fi
mv "$app" "$stage/$archive" "$stage/NoteObs.dmg" "$stage/SHA256SUMS" "$dist/"
echo "NoteObs $version ($build) packaged in $dist"
