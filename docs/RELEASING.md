# Releasing NoteObs

## Local build

1. Set the version and build number in `NoteObs/Info.plist` and both configurations of `NoteObs.xcodeproj/project.pbxproj`. Update `CHANGELOG.md` before tagging.
2. Run `make verify` and `make verify-ui` from the project root on a Mac with a logged-in desktop.
3. Run `make release-app DIST=dist/1.2.1`. Use a separate output directory for each release. The default destination is `dist`.

The script builds both CPU architectures and checks that the combined executable contains both. The regression suite runs from the signed bundle on the host architecture. For a public build, also test launch, folder selection, editing and relaunch on both types of Mac. Test with a disposable folder.

## Signing and notarization

The default build uses local ad-hoc signing and works offline. To use an installed Developer ID Application certificate, set `SIGNING_IDENTITY` to its exact name. Leave `NOTARY_PROFILE` unset for signing alone.

Setting both variables opts into uploading the app archive and DMG to Apple for notarization. Use an existing `notarytool` Keychain profile. Keep credentials and certificates out of the repository. See [Apple's notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow).

```bash
SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
NOTARY_PROFILE='NoteObs' \
make release-app DIST=dist/1.2.1-notarized
```

The script staples and validates the app ticket before creating the final ZIP and disk image. It then signs, submits and staples the disk image. For this build, check the installed app with `spctl --assess --type execute --verbose NoteObs.app` from its parent directory.

## Checking the download

Run these commands in the output directory. Distribute the checksum file alongside the ZIP and DMG.

```bash
shasum -a 256 -c SHA256SUMS
hdiutil verify NoteObs.dmg
unzip -tq NoteObs-1.2.1-macOS-Release.zip
codesign --verify --strict --all-architectures NoteObs.app
lipo -archs NoteObs.app/Contents/MacOS/NoteObs
```

## CI artifacts

The [macOS workflow](../.github/workflows/macos.yml) runs on a [GitHub-hosted macOS runner](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-Readme.md). A tag such as `v1.2.1` must match the bundle version. A manual workflow run can build an untagged revision. After both test suites succeed, the workflow builds the ad-hoc packages and saves the DMG, ZIP and checksums as a single workflow artifact. It has read-only repository access. Publishing a GitHub Release and submitting to Apple are separate actions.
