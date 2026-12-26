# Signing and installing TypeType tvOS

The release IPA is built for physical ARM64 Apple TV devices with Xcode's Release configuration and code signing disabled. It includes the Top Shelf extension. You cannot install it as-is: Apple requires a valid signature and tvOS provisioning for your own device. The device build is not an App Store IPA, and it is not the simulator ZIP.

## Requirements

- Apple TV 4K (2017 or later) with tvOS 26.0 or later.
- A Mac with Xcode 26.2 or newer and the corresponding tvOS SDK.
- Your own Apple development signing identity (certificate **and** private key), and tvOS profiles that authorize the app, its extension and your Apple TV.
- A reachable TypeType Go server matching the client release version.

A free Apple account (Personal Team) can be used for development signing where Apple allows the required capabilities. Free development profiles are short-lived (typically seven days); re-signing and reinstalling may be needed. Your team must be able to provision both targets and the shared App Group for Top Shelf. Do not copy someone else's Team ID, private key or provisioning profile, add entitlements that Apple has not granted, or disable device security to bypass signing. If automatic signing fails, resolve the capabilities or use an eligible developer team.

## A. Build and sign from source (recommended for Personal Team)

1. Install Xcode, add your Apple account in **Xcode → Settings → Accounts**, and install XcodeGen (`brew install xcodegen`).
2. Clone and check out the matching release:

   ```sh
   git clone https://github.com/bernhy/TypeType-tvOS.git
   cd TypeType-tvOS
   git checkout v1.24.1
   ```

3. In `project.yml`, replace `org.example.typetype.tv` with a unique reverse-DNS identifier you control, for example `com.yourname.typetype.tv`. This must change all occurrences, including the extension suffix `.topshelf`, the shared `group.org.example.typetype.tv` in both entitlements and both `TopShelfAppGroupID` values, and the URL name. Keep the `typetype-tv` URL scheme unchanged.
4. Run `xcodegen generate`, then `open TypeTypeTV.xcodeproj`. In **Signing & Capabilities** for **both** `TypeTypeTV` and `TypeTypeTVTopShelf`, enable automatic signing and select the same development team. Verify that both use the same registered App Group. Xcode must successfully provision both targets.
5. On Apple TV open **Settings → Remotes and Devices → Remote App and Devices**. Pair the Apple TV with Xcode's device manager (Device Hub / Devices and Simulators; the name depends on Xcode version). Enable Developer Mode if the device or Xcode requests it.
6. Select the `TypeTypeTV` scheme and your physical Apple TV as the run destination. Build and Run. For a signed Release build, change the scheme's Run build configuration to Release, then build. Xcode will install and sign for your registered device.

The generated Xcode project is not the source of truth for bundle identifiers and group IDs; persist your local changes in `project.yml` so they survive regeneration. Do not commit personalized signing settings to the repo.

### Command-line builds and reinstalls

Once the Apple account is configured in Xcode and the Apple TV is paired, copy `scripts/build-tvos.conf.example` to `scripts/build-tvos.conf` and set your team, device identifier and main app bundle identifier. Generate the local project with `xcodegen generate` after changing its configuration.

```sh
# Incremental signed device build, provisioning, install and launch
./scripts/build-tvos.sh Release install

# Install and launch the existing signed Release build without compiling
./scripts/build-tvos.sh Release install-only

# Same for Debug, with live console output
./scripts/build-tvos.sh Debug install-only console

# Opt-in detailed playback diagnosis (Debug only)
./scripts/build-tvos.sh Debug install-only console verbose
```

The build-and-install path resolves the `devicectl` identifier to the actual hardware UDID and allows Xcode to update signing profiles and register the selected device. After the seven-day Personal Team provisioning period, run the incremental build-and-install command again. A clean build is usually unnecessary. Xcode must still have a valid Apple account session, and a GUI sign-in may be necessary if it has expired.

Install-only requires an existing physical-device build for the selected configuration in the configured DerivedData directory. It does not generate a project, build, unlock the signing keychain or renew signing. It verifies both bundles, their code signatures, embedded provisioning profile expiry, team, app identifiers and authorization for the selected Apple TV before invoking `devicectl`. The device remains the final authority on installation. Use the build-and-install command if either profile has expired; install-only cannot extend its validity. Do not combine `install-only` with `clean`.

## B. Sign the downloaded unsigned IPA

Download `TypeType-tvOS-1.24.1-unsigned.ipa` and `SHA256SUMS.txt` from the same [release](https://github.com/bernhy/TypeType-tvOS/releases). In the download directory, verify the checksum before extracting:

```sh
shasum -a 256 -c SHA256SUMS.txt
```

Both the app and nested extension must be signed. A general-purpose iOS signing utility is not necessarily compatible with tvOS or App Groups.

The steps below use a **previously signed physical-device TypeTypeTV.app**, built with your own team by method A, as a trusted local signing template. This avoids guessing entitlements, Team IDs or profile locations. You can reuse the template for future downloads while its certificates and profiles remain valid, provided the target identifiers and capabilities match. If you have no template, build it once using method A; paid developers can also create two explicit tvOS development profiles in their Apple developer account and configure the corresponding entitlements manually.

These commands run in Bash on macOS. Set the first two paths to your downloaded IPA and your own signed device build (not a simulator build).

```bash
set -euo pipefail

IPA="$HOME/Downloads/TypeType-tvOS-1.24.1-unsigned.ipa"
TEMPLATE="/absolute/path/to/your/signed/TypeTypeTV.app"
TEMPLATE_EXT="$TEMPLATE/PlugIns/TypeTypeTVTopShelf.appex"

# List valid local code-signing identities; copy the SHA-1 fingerprint of
# the Apple Development identity that signed your template.
security find-identity -v -p codesigning
```

Set `IDENTITY` to that fingerprint (not a secret), then run:

```bash
IDENTITY="REPLACE_WITH_YOUR_CERTIFICATE_SHA1"
WORK="$(mktemp -d)"
ditto -x -k "$IPA" "$WORK"
APP="$WORK/Payload/TypeTypeTV.app"
EXT="$APP/PlugIns/TypeTypeTVTopShelf.appex"

# Confirm the local template is signed, uses device provisioning, and has
# a matching extension. Do not use somebody else's signed app.
codesign --verify --deep --strict "$TEMPLATE"
test -f "$TEMPLATE/embedded.mobileprovision"
test -f "$TEMPLATE_EXT/embedded.mobileprovision"
test -d "$EXT"

# Copy the actual identifiers and shared-group configuration from your
# locally signed build, not the other way around.
/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$TEMPLATE/Info.plist"
for pair in "$APP|$TEMPLATE" "$EXT|$TEMPLATE_EXT"; do
  target="${pair%%|*}"
  source="${pair#*|}"
  for key in CFBundleIdentifier TopShelfAppGroupID; do
    value="$(/usr/libexec/PlistBuddy -c "Print :$key" "$source/Info.plist")"
    /usr/libexec/PlistBuddy -c "Set :$key $value" "$target/Info.plist"
  done
  cp "$source/embedded.mobileprovision" "$target/embedded.mobileprovision"
done
APP_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")"
/usr/libexec/PlistBuddy -c "Set :CFBundleURLTypes:0:CFBundleURLName $APP_ID" "$APP/Info.plist"

# Extract the exact signed entitlements from your own template.
codesign -d --entitlements :- "$TEMPLATE_EXT" > "$WORK/topshelf.plist"
codesign -d --entitlements :- "$TEMPLATE" > "$WORK/app.plist"
plutil -lint "$WORK/topshelf.plist" "$WORK/app.plist"

# Sign inside-out; this app has one nested extension and no external frameworks.
codesign --force --sign "$IDENTITY" --entitlements "$WORK/topshelf.plist" "$EXT"
codesign --force --sign "$IDENTITY" --entitlements "$WORK/app.plist" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# Repackage the correctly signed device bundle, with Payload at the ZIP root.
ditto -c -k --norsrc --keepParent "$WORK/Payload" "$HOME/Downloads/TypeType-tvOS-1.24.1-signed.ipa"
printf 'Signed app: %s\n' "$APP"
```

Check the signing and profile expiration for each target: `security cms -D -i "$APP/embedded.mobileprovision"` and the same for `$EXT/embedded.mobileprovision`. Confirm that `ExpirationDate` is in the future, the certificate matches the signing identity, the device is registered with the profile, both App IDs match, and the granted App Group is identical. Signature verification by itself does not prove that the profile permits installation.

Install the resulting signed **.app** from the printed path using Xcode's connected Apple TV device manager (add an installed app). If your installation utility explicitly supports signed tvOS IPA packages and the paired device, you may use the signed IPA instead. Keep the working directory until installation is finished; subsequently remove your temporary copies as appropriate.

Top Shelf requires the same App Group in the two signed targets and their Info.plist values. When updating an existing installation, use the same app identifier and team; changing them creates a separate app and can separate local settings and Keychain data.

## Troubleshooting

- **No profiles / No account for Team**: verify your local Apple account, device registration and both target bundle identifiers; regenerate profiles using Xcode.
- **Invalid entitlements / App Group**: verify the group is authorized for both tvOS identifiers and the profile has not expired. Do not sign with invented entitlements.
- **App cannot be installed**: ensure the device runs tvOS 26.0+, the package is a physical-device build, the profile authorizes that Apple TV and the extension has its own matching signature/profile.
- **Top Shelf is empty**: ensure the app and extension share the same App Group, sign in with a non-guest TypeType account, enable Top Shelf in the app and place TypeType in the top row of the Apple TV Home Screen.
- **Free-profile build expires**: renew signing through Xcode and reinstall using the same account and identifiers.

Apple references: [Distributing apps to your development devices](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices), [Creating tvOS development provisioning profiles](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile), [Entitlements troubleshooting](https://developer.apple.com/library/archive/technotes/tn2415/).

Never upload your signed personal package, provisioning profiles, private keys or account credentials to this repository. Only the unsigned binary is distributed here.
