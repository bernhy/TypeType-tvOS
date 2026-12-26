#!/usr/bin/env bash
set -euo pipefail

# Im TypeType-tvOS-Checkout: ./scripts/build-tvos.sh Debug
# Die persoenlichen Einstellungen stehen nur in ./scripts/build-tvos.conf
# (lokal, durch .gitignore ausgeschlossen).

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"

# Device-only static libvpx. XcodeGen and the regular device build share
# this one cache-aware preparation step. No signing configuration is needed.
prepare_libvpx() (
  ROOT="$PROJECT_DIR"
  BUILD="$ROOT/.build/vp9/appletvos"
  PREFIX="$BUILD/install"
  VPX_SHA=6df3ec34557879fff673706f4a1d9fbd0f3a6f0e
  VENDOR="$ROOT/third_party/libvpx"
  SDK="$(xcrun --sdk appletvos --show-sdk-path)"
  [[ -f "$VENDOR/configure" && -f "$VENDOR/LICENSE" && -f "$VENDOR/PATENTS" ]] ||
      { echo "Missing vendored libvpx sources; restore third_party/libvpx from the checkout." >&2; exit 1; }
  # Include the actual source contents, including local patches and file modes,
  # without depending on Git metadata or contacting a remote.
  SOURCE_HASH="$(python3 - "$VENDOR" <<'PYTHON'
import hashlib
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
digest = hashlib.sha256()
for path in sorted(p for p in root.rglob("*") if p.is_file()):
    digest.update(path.relative_to(root).as_posix().encode() + b"\0")
    digest.update(b"x" if path.stat().st_mode & 0o111 else b"-")
    digest.update(hashlib.sha256(path.read_bytes()).digest())
print(digest.hexdigest())
PYTHON
  )"
  XCODE_VERSION="$(xcodebuild -version)"
  STAMP="$( { declare -f prepare_libvpx; echo "$SOURCE_HASH"; printf '%s\n' "$XCODE_VERSION"; echo "$SDK"; } | shasum -a 256 | cut -d' ' -f1 )"
  verify_install() {
      [[ -s "$PREFIX/lib/libvpx.a" ]] || return 1
      local header
      for header in vp8.h vp8dx.h vpx_codec.h vpx_decoder.h vpx_frame_buffer.h vpx_image.h vpx_integer.h; do
          [[ -s "$PREFIX/include/vpx/$header" ]] || return 1
      done
      xcrun lipo "$PREFIX/lib/libvpx.a" -verify_arch arm64
  }
  # Confirm architecture before writing the success marker and bundled notices.
  finish_install() {
      verify_install
      { printf 'libvpx 1.17.0 (%s)\n\n' "$VPX_SHA"; cat "$BUILD/vpx-src/LICENSE"; printf '\n'; cat "$BUILD/vpx-src/PATENTS"; } > "$BUILD/libvpx-notices.txt"
      printf '%s\n' "$STAMP" > "$BUILD/stamp"
      echo "Prepared $PREFIX/lib/libvpx.a"
  }
  if [[ -f "$BUILD/stamp" && "$(cat "$BUILD/stamp")" == "$STAMP" &&
        -s "$BUILD/libvpx-notices.txt" ]] && verify_install; then
      echo "Reusing verified tvOS arm64 libvpx"
      exit 0
  fi
  # Explicitly resume a completed installation interrupted only during
  # final verification. Never adopt an unrelated or incomplete archive.
  if [[ "${VP9_RESUME_VERIFY:-0}" == 1 ]]; then
      if verify_install &&
          [[ -f "$BUILD/vpx-obj/libvpx.a" && -f "$BUILD/vpx-obj/vpx_config.h" &&
            -f "$BUILD/vpx-src/LICENSE" && -f "$BUILD/vpx-src/PATENTS" ]] &&
          [[ -f "$BUILD/source-stamp" && "$(cat "$BUILD/source-stamp")" == "$STAMP" ]] &&
          grep -Eq '^#define HAVE_NEON 1' "$BUILD/vpx-obj/vpx_config.h" &&
          grep -Eq '^#define CONFIG_VP9_DECODER 1' "$BUILD/vpx-obj/vpx_config.h" &&
          cmp -s "$BUILD/vpx-obj/libvpx.a" "$PREFIX/lib/libvpx.a"; then
          echo "Resuming final verification of previously compiled libvpx"
          finish_install
          exit 0
      fi
      echo "Cannot verify the previous installation; rerun without VP9_RESUME_VERIFY to rebuild." >&2
      exit 1
  fi
  JOBS="$(sysctl -n hw.logicalcpu)"
  rm -rf "$BUILD"
  mkdir -p "$BUILD" "$PREFIX"
  echo "Building vendored libvpx 1.17.0, tvOS arm64 (NEON)"
  cp -R "$VENDOR" "$BUILD/vpx-src"
  printf '%s\n' "$STAMP" > "$BUILD/source-stamp"
  # The exact build-only platform patch used by the on-device benchmark.
  python3 - "$BUILD/vpx-src/build/make/configure.sh" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text()
for old, new in [
    ('IOS_VERSION_MIN="7.0"', 'IOS_VERSION_MIN="26.0"'),
    ('-miphoneos-version-min', '-mtvos-version-min'),
    ('-ios_version_min', '-tvos_version_min'),
    ('iphoneos', 'appletvos'),
]:
    if old not in s:
        raise SystemExit(f"Unexpected upstream configure: {old}")
    s = s.replace(old, new)
p.write_text(s)
PY
  mkdir "$BUILD/vpx-obj"
  (
      cd "$BUILD/vpx-obj"
      "$BUILD/vpx-src/configure" --target=arm64-darwin-gcc --prefix="$PREFIX" \
          --disable-vp8 --disable-vp9-encoder --enable-vp9-decoder \
          --enable-vp9-highbitdepth --enable-multithread --enable-neon \
          --disable-neon-dotprod --disable-neon-i8mm --disable-sve --disable-sve2 \
          --disable-examples --disable-tools --disable-unit-tests --disable-docs \
          --disable-webm-io --disable-libyuv --disable-shared --enable-static
      grep -Eq '^#define HAVE_NEON 1' vpx_config.h
      make -j"$JOBS"
      make install
  )
  finish_install
)

usage() {
  cat <<'USAGE'
Verwendung: build-tvos.sh {Debug|Release} [clean] [install|install-only] [console] [verbose]
           build-tvos.sh prepare-libvpx (intern für XcodeGen)

  Debug / Release   Pflicht: Build-Konfiguration
  clean             Vor dem Build bereinigen
  install           Bauen, für Apple TV provisionieren, installieren und starten
  install-only      Vorhandene signierte App installieren und starten, ohne Build
  console           App mit Live-Konsole starten (install oder install-only)
  verbose           Ausführliche SABR-Diagnose aktivieren (nur Debug mit console)

Ohne Zusatzoptionen: nur bauen (und signieren), nicht installieren.
Konfiguration: scripts/build-tvos.conf (Vorlage: scripts/build-tvos.conf.example)
  TEAM       Apple Developer Team-ID (Pflicht)
  TV_ID      Apple-TV-Geraete-ID (bei Installation erforderlich)
  BUNDLE_ID  Bundle-ID der Haupt-App (bei Installation erforderlich)
  DERIVED_DATA und KEYCHAIN sind optional.
USAGE
}

if (( $# == 0 )); then
  usage >&2
  exit 2
fi

CONFIG="$1"
shift
case "$CONFIG" in
  Debug|Release) ;;
  prepare-libvpx)
    if (( $# != 0 )); then usage >&2; exit 2; fi
    prepare_libvpx
    exit 0 ;;
  -h|--help) usage; exit 0 ;;
  *) echo "FEHLER: Debug oder Release muss das erste Argument sein." >&2
     usage >&2
     exit 2 ;;
esac

CLEAN=false
INSTALL=false
INSTALL_ONLY=false
CONSOLE=false
VERBOSE=false
for ARG in "$@"; do
  case "$ARG" in
    clean)   CLEAN=true ;;
    install) INSTALL=true ;;
    install-only) INSTALL=true; INSTALL_ONLY=true ;;
    console) CONSOLE=true ;;
    verbose) VERBOSE=true ;;
    *) echo "FEHLER: Unbekannte Option: $ARG" >&2
       usage >&2
       exit 2 ;;
  esac
done

if [[ "$INSTALL_ONLY" == true && "$CLEAN" == true ]]; then
  echo "FEHLER: clean und install-only schließen sich aus." >&2
  exit 2
fi
if [[ "$CONSOLE" == true && "$INSTALL" != true ]]; then
  echo "FEHLER: console benötigt install oder install-only (z.B. Debug install-only console)." >&2
  exit 2
fi

if [[ "$VERBOSE" == true && ( "$CONFIG" != Debug || "$CONSOLE" != true ) ]]; then
  echo "FEHLER: verbose ist nur für Debug install console oder Debug install-only console verfügbar." >&2
  exit 2
fi

# Lokale Konfiguration im Checkout.
PROJECT_FILE="$PROJECT_DIR/TypeTypeTV.xcodeproj"
LOCAL_CONFIG="$SCRIPT_DIR/build-tvos.conf"

if [[ ! -f "$LOCAL_CONFIG" ]]; then
  echo "FEHLER: Lokale Konfiguration fehlt: $LOCAL_CONFIG" >&2
  echo "Anlegen mit: cp scripts/build-tvos.conf.example scripts/build-tvos.conf" >&2
  echo "Dann TEAM, TV_ID und BUNDLE_ID fuer deinen Mac anpassen." >&2
  exit 1
fi

# Absichtlich nicht in Git: Shell-Konfiguration aus einem vertrauenswuerdigen
# lokalen Verzeichnis. Keine IDs, Zertifikate oder Passwoerter im Skript.
# shellcheck source=scripts/build-tvos.conf.example
source "$LOCAL_CONFIG"

TEAM="${TEAM:-}"
TV_ID="${TV_ID:-}"
BUNDLE_ID="${BUNDLE_ID:-}"
DERIVED_DATA="${DERIVED_DATA:-$HOME/Library/Developer/Xcode/DerivedData/TypeTypeTV-CLI}"
KEYCHAIN="${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

if [[ -z "$TEAM" || "$TEAM" == "YOUR_TEAM_ID" ]]; then
  echo "FEHLER: TEAM in $LOCAL_CONFIG muss die Apple-Developer-Team-ID enthalten." >&2
  exit 1
fi
if [[ "$INSTALL" == true ]]; then
  if [[ -z "$TV_ID" || "$TV_ID" == "YOUR_APPLE_TV_DEVICE_ID" ]]; then
    echo "FEHLER: TV_ID in $LOCAL_CONFIG fuer install eintragen." >&2
    exit 1
  fi
  if [[ -z "$BUNDLE_ID" || "$BUNDLE_ID" == "org.example.typetype.tv" ]]; then
    echo "FEHLER: BUNDLE_ID in $LOCAL_CONFIG fuer install eintragen." >&2
    exit 1
  fi
fi

APP="$DERIVED_DATA/Build/Products/${CONFIG}-appletvos/TypeTypeTV.app"
TOPSHELF="$APP/PlugIns/TypeTypeTVTopShelf.appex"

COMMANDS=(python3)
if [[ "$INSTALL_ONLY" != true ]]; then
  COMMANDS+=(xcodebuild security)
  if [[ ! -d "$PROJECT_FILE" ]]; then
    echo "FEHLER: $PROJECT_FILE existiert nicht." >&2
    echo "Falls das Xcode-Projekt fehlt: im Projektordner 'xcodegen generate' ausführen." >&2
    exit 1
  fi
  if ! grep -Fq 'VP9Bridge.c' "$PROJECT_FILE/project.pbxproj" ||
     ! grep -Fq 'SabrVP9SoftwareDecoder.swift' "$PROJECT_FILE/project.pbxproj"; then
    echo "FEHLER: Das Xcode-Projekt enthält noch keine VP9-Decoderquellen." >&2
    echo "Bitte zuerst 'xcodegen generate' ausfuehren." >&2
    exit 1
  fi
fi
if [[ "$INSTALL" == true ]]; then
  COMMANDS+=(xcrun security codesign)
fi
for CMD in "${COMMANDS[@]}"; do
  if ! command -v "$CMD" >/dev/null 2>&1; then
    echo "FEHLER: $CMD nicht gefunden. Xcode/Command Line Tools prüfen." >&2
    exit 1
  fi
done

# Prüfungen gelten auch für install-only, ohne Xcode-Projekt oder Keychain-Unlock.
check_built_app() {
  if [[ ! -d "$APP" ]]; then
    echo "FEHLER: Fertige App fehlt: $APP" >&2
    echo "Zuerst bauen: ./scripts/build-tvos.sh $CONFIG" >&2
    exit 1
  fi
  if [[ ! -d "$TOPSHELF" ]]; then
    echo "FEHLER: Top Shelf fehlt: $TOPSHELF" >&2
    echo "Prüfe die Target-Abhängigkeit TypeTypeTV -> TypeTypeTVTopShelf (Embed)." >&2
    exit 1
  fi

  local ids
  ids="$(python3 - "$APP" "$TOPSHELF" <<'PYTHON'
import os
import plistlib
import sys
from pathlib import Path

for path in sys.argv[1:]:
    bundle = Path(path)
    try:
        with (bundle / "Info.plist").open("rb") as file:
            info = plistlib.load(file)
        executable = bundle / info["CFBundleExecutable"]
        if not executable.is_file() or not os.access(executable, os.X_OK):
            raise ValueError(f"Ausführbare Datei fehlt: {executable}")
        if "AppleTVOS" not in info.get("CFBundleSupportedPlatforms", []):
            raise ValueError("Kein Apple-TV-Gerätebuild (appletvos)")
        print(info["CFBundleIdentifier"])
    except (OSError, KeyError, TypeError, ValueError, plistlib.InvalidFileException) as error:
        sys.exit(f"FEHLER: {bundle.name}: {error}")
PYTHON
)"
  ACTUAL_APP_ID="${ids%%$'\n'*}"
  ACTUAL_SHELF_ID="${ids#*$'\n'}"
  if [[ "$ACTUAL_SHELF_ID" != "${ACTUAL_APP_ID}.topshelf" ]]; then
    echo "FEHLER: Unerwartete Top-Shelf-Bundle-ID: $ACTUAL_SHELF_ID" >&2
    echo "Erwartet: ${ACTUAL_APP_ID}.topshelf" >&2
    exit 1
  fi
  if [[ "$INSTALL" == true && "$ACTUAL_APP_ID" != "$BUNDLE_ID" ]]; then
    echo "FEHLER: App-Bundle-ID '$ACTUAL_APP_ID', erwartet '$BUNDLE_ID'." >&2
    echo "Bundle-IDs für Haupt-App und Top Shelf in project.yml prüfen." >&2
    exit 1
  fi
}

lookup_device_udid() {
  # devicectl akzeptiert auch CoreDevice-UUIDs. Xcode-Provisioning und
  # ProvisionedDevices verwenden dagegen die Hardware-UDID.
  local work
  work="$(mktemp -d "${TMPDIR:-/tmp}/typetype-device.XXXXXXXX")"
  if ! xcrun devicectl device info details --device "$TV_ID" \
      --json-output "$work/device.json" >/dev/null; then
    rm -rf -- "$work"
    echo "FEHLER: Apple TV nicht verfügbar. Verbindung und Pairing prüfen." >&2
    return 1
  fi
  if ! DEVICE_UDID="$(python3 - "$work/device.json" <<'PYTHON'
import json
import re
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as file:
        result = json.load(file)["result"]
    udid = (result.get("hardwareProperties") or {}).get("udid")
    if not udid:
        udid = (result.get("properties") or {}).get("udid")
    if not isinstance(udid, str) or not re.fullmatch(r"[a-fA-F0-9-]+", udid):
        raise ValueError("Hardware-UDID fehlt")
    print(udid)
except (OSError, KeyError, TypeError, ValueError) as error:
    sys.exit(f"FEHLER: Apple-TV-UDID konnte nicht ermittelt werden: {error}")
PYTHON
)"; then
    rm -rf -- "$work"
    return 1
  fi
  rm -rf -- "$work"
  echo "==> Apple-TV-UDID: $DEVICE_UDID"
}

check_provisioning() {
  # Eine erfolgreiche Kompilierung bzw. codesign-Prüfung alleine sagt noch
  # nicht, ob die eingebetteten Profile das konkrete Gerät autorisieren.
  if ! python3 - "$TEAM" "$DEVICE_UDID" "$APP" "$ACTUAL_APP_ID" "$TOPSHELF" "$ACTUAL_SHELF_ID" <<'PYTHON'
from datetime import datetime, timezone
from fnmatch import fnmatchcase
from pathlib import Path
import plistlib
import subprocess
import sys

team, udid, app, app_id, shelf, shelf_id = sys.argv[1:]
now = datetime.now(timezone.utc)
failed = False
for path, bundle_id in ((app, app_id), (shelf, shelf_id)):
    profile = Path(path) / "embedded.mobileprovision"
    try:
        if not profile.is_file():
            raise ValueError("embedded.mobileprovision fehlt")
        data = subprocess.run(
            ["security", "cms", "-D", "-i", str(profile)],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        ).stdout
        info = plistlib.loads(data)
        expiry = info["ExpirationDate"]
        if not isinstance(expiry, datetime):
            raise ValueError("Ungültiges Ablaufdatum im Profil")
        if expiry.tzinfo is None:
            expiry = expiry.replace(tzinfo=timezone.utc)
        print(f"==> Profil {bundle_id}: Ablaufdatum {expiry.astimezone().isoformat(timespec='seconds')}", flush=True)
        errors = []
        if expiry <= now:
            errors.append("Provisioning-Profil abgelaufen")
        if team not in info.get("TeamIdentifier", []):
            errors.append("Provisioning-Profil gehört nicht zum konfigurierten Team")
        pattern = info.get("Entitlements", {}).get("application-identifier", "")
        prefix, _, suffix = pattern.partition(".")
        if prefix not in info.get("ApplicationIdentifierPrefix", []) or not fnmatchcase(bundle_id, suffix):
            errors.append("Provisioning-Profil passt nicht zur Bundle-ID")
        devices = {device.casefold() for device in info.get("ProvisionedDevices", [])}
        if udid.casefold() not in devices and not info.get("ProvisionsAllDevices", False):
            errors.append("Apple TV nicht im Provisioning-Profil registriert")
        if errors:
            raise ValueError("; ".join(errors))
    except (OSError, KeyError, TypeError, ValueError, plistlib.InvalidFileException,
            subprocess.CalledProcessError) as error:
        print(f"FEHLER: {bundle_id}: {error}", file=sys.stderr)
        failed = True
sys.exit(1 if failed else 0)
PYTHON
  then
    echo "Profile erneuern und neu signieren: ./scripts/build-tvos.sh $CONFIG install" >&2
    echo "Wenn Xcode kein gültiges Profil erzeugt, Apple-Account/Team in Xcode prüfen." >&2
    exit 1
  fi
  if ! codesign --verify --deep --strict "$APP"; then
    echo "FEHLER: Signaturprüfung fehlgeschlagen. Neu bauen und signieren." >&2
    exit 1
  fi
  echo "==> App und eingebettete Erweiterung: Signaturprüfung erfolgreich."
}

# Beim CLI-Build (insbesondere per SSH) kann der login-Schluesselbund
# gesperrt sein, obwohl die Signatur in der Xcode-GUI funktioniert.
# Ein gueltiges Ergebnis von "find-identity" allein beweist nicht, dass
# der private Schluessel fuer codesign gerade entsperrt ist.
ensure_signing_keychain() {
  if [[ ! -f "$KEYCHAIN" ]]; then
    echo "FEHLER: Signatur-Schluesselbund nicht gefunden: $KEYCHAIN" >&2
    exit 1
  fi

  if security show-keychain-info "$KEYCHAIN" >/dev/null 2>&1; then
    echo "==> Signatur-Schluesselbund ist entsperrt."
    return 0
  fi

  echo "==> Signatur-Schluesselbund ist gesperrt bzw. nicht zugaenglich: $KEYCHAIN"
  if [[ ! -t 0 ]]; then
    echo "FEHLER: Zum Entsperren ist eine interaktive Terminal-Sitzung noetig." >&2
    echo "Bei SSH ggf. 'ssh -t' verwenden oder zuvor interaktiv ausfuehren:" >&2
    echo "  security unlock-keychain '$KEYCHAIN'" >&2
    exit 1
  fi

  echo "==> Entsperre Schluesselbund (macOS fragt ggf. nach dem Passwort) ..."
  # Kein -p: Das Passwort steht so weder in Shell-History noch in 'ps'.
  if ! security unlock-keychain "$KEYCHAIN"; then
    echo "FEHLER: Schluesselbund konnte nicht entsperrt werden." >&2
    exit 1
  fi
  if ! security show-keychain-info "$KEYCHAIN" >/dev/null 2>&1; then
    echo "FEHLER: Schluesselbund ist trotz Unlock nicht zugaenglich." >&2
    exit 1
  fi
  echo "==> Signatur-Schluesselbund erfolgreich entsperrt."
}

if [[ "$INSTALL_ONLY" == true ]]; then
  check_built_app
  echo "==> Verwende vorhandenen Build (keine Kompilierung): $APP"
fi

DESTINATION='generic/platform=tvOS'
PROVISIONING_ARGS=(-allowProvisioningUpdates)
if [[ "$INSTALL" == true ]]; then
  lookup_device_udid
  DESTINATION="platform=tvOS,id=$DEVICE_UDID"
  PROVISIONING_ARGS+=(-allowProvisioningDeviceRegistration)
fi

if [[ "$INSTALL_ONLY" != true ]]; then
  prepare_libvpx
  ensure_signing_keychain
  ACTIONS=(build)
  if [[ "$CLEAN" == true ]]; then
    ACTIONS=(clean build)
  fi

  echo "==> TypeTypeTV $CONFIG (Team $TEAM)"
  echo "==> Projekt: $PROJECT_DIR"
  if command -v git >/dev/null 2>&1; then
    echo "==> Git-Revision: $(git -C "$PROJECT_DIR" rev-parse --short HEAD)"
  fi
  echo "==> Aktionen: ${ACTIONS[*]}"
  echo "==> Ziel: $DESTINATION"

  # Mit konkretem Apple TV darf Xcode dessen Registrierung erneuern und
  # neue Profile für beide automatisch signierten Targets erstellen.
  xcodebuild \
    -project "$PROJECT_FILE" \
    -scheme TypeTypeTV \
    -configuration "$CONFIG" \
    -sdk appletvos \
    -destination "$DESTINATION" \
    -derivedDataPath "$DERIVED_DATA" \
    "${PROVISIONING_ARGS[@]}" \
    DEVELOPMENT_TEAM="$TEAM" \
    CODE_SIGN_STYLE=Automatic \
    "${ACTIONS[@]}"

  check_built_app
  echo "==> Build erfolgreich: $APP"
fi

echo "==> Top Shelf eingebettet: $TOPSHELF"
echo "==> Bundle-IDs: $ACTUAL_APP_ID / $ACTUAL_SHELF_ID"

if [[ "$INSTALL" != true ]]; then
  echo "Fertig: $CONFIG gebaut, keine Installation angefordert."
  exit 0
fi

check_provisioning

echo "==> Installiere $APP auf Apple TV $TV_ID ..."
if ! xcrun devicectl device install app \
    --device "$TV_ID" \
    "$APP"; then
  echo "FEHLER: Apple TV hat die Installation abgelehnt." >&2
  echo "Bei Profilfehlern: ./scripts/build-tvos.sh $CONFIG install (ohne clean)." >&2
  exit 1
fi

if [[ "$CONSOLE" == true ]]; then
  echo "==> Starte $ACTUAL_APP_ID mit Live-Konsole (Strg+C zum Beenden der Anzeige) ..."
  if [[ "$CONFIG" == Debug ]]; then
    VERBOSE_VALUE=0
    if [[ "$VERBOSE" == true ]]; then VERBOSE_VALUE=1; fi
    CONSOLE_ENV="{\"OS_ACTIVITY_DT_MODE\":\"enable\",\"TYPETYPE_SABR_VERBOSE_DIAGNOSTICS\":\"$VERBOSE_VALUE\"}"
  else
    CONSOLE_ENV='{}'
  fi
  xcrun devicectl device process launch \
    --device "$TV_ID" \
    --terminate-existing \
    --console \
    --environment-variables "$CONSOLE_ENV" \
    "$ACTUAL_APP_ID"
else
  echo "==> Starte $ACTUAL_APP_ID ..."
  xcrun devicectl device process launch \
    --device "$TV_ID" \
    --terminate-existing \
    "$ACTUAL_APP_ID"
  echo "Fertig: TypeTypeTV ($CONFIG) installiert und gestartet."
fi
