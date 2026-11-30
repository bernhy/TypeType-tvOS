#!/usr/bin/env bash
set -euo pipefail

# Im TypeType-tvOS-Checkout: ./scripts/build-tvos.sh Debug
# Die persoenlichen Einstellungen stehen nur in ./scripts/build-tvos.conf
# (lokal, durch .gitignore ausgeschlossen).

usage() {
  cat <<'USAGE'
Verwendung: build-tvos.sh {Debug|Release} [clean] [install] [console]

  Debug / Release   Pflicht: Build-Konfiguration
  clean             Vor dem Build bereinigen
  install           Auf Apple TV installieren und starten
  console           App mit Live-Konsole starten (erfordert install)

Ohne Zusatzoptionen: nur bauen (und signieren), nicht installieren.
Konfiguration: scripts/build-tvos.conf (Vorlage: scripts/build-tvos.conf.example)
  TEAM       Apple Developer Team-ID (Pflicht)
  TV_ID      Apple-TV-Geraete-ID (bei install erforderlich)
  BUNDLE_ID  Bundle-ID der Haupt-App (bei install erforderlich)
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
  -h|--help) usage; exit 0 ;;
  *) echo "FEHLER: Debug oder Release muss das erste Argument sein." >&2
     usage >&2
     exit 2 ;;
esac

CLEAN=false
INSTALL=false
CONSOLE=false
for ARG in "$@"; do
  case "$ARG" in
    clean)   CLEAN=true ;;
    install) INSTALL=true ;;
    console) CONSOLE=true ;;
    *) echo "FEHLER: Unbekannte Option: $ARG" >&2
       usage >&2
       exit 2 ;;
  esac
done

if [[ "$CONSOLE" == true && "$INSTALL" != true ]]; then
  echo "FEHLER: console benötigt install (z.B. Debug install console)." >&2
  exit 2
fi

# Projekt und Konfiguration relativ zum Skript bestimmen. Damit funktioniert
# der Aufruf auch aus einem anderen Arbeitsverzeichnis.
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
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

if [[ ! -d "$PROJECT_FILE" ]]; then
  echo "FEHLER: $PROJECT_FILE existiert nicht." >&2
  echo "Falls das Xcode-Projekt fehlt: im Projektordner 'xcodegen generate' ausführen." >&2
  exit 1
fi

for CMD in xcodebuild xcrun security; do
  if ! command -v "$CMD" >/dev/null 2>&1; then
    echo "FEHLER: $CMD nicht gefunden. Xcode/Command Line Tools prüfen." >&2
    exit 1
  fi
done

if [[ ! -x /usr/libexec/PlistBuddy ]]; then
  echo "FEHLER: /usr/libexec/PlistBuddy fehlt (macOS erforderlich)." >&2
  exit 1
fi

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

ensure_signing_keychain

ACTIONS=(build)
if [[ "$CLEAN" == true ]]; then
  ACTIONS=(clean build)
fi

echo "==> TypeTypeTV $CONFIG (Team $TEAM)"
echo "==> Projekt: $PROJECT_DIR"
echo "==> Aktionen: ${ACTIONS[*]}"
echo "==> Ziel: generic/platform=tvOS"

# Das TypeTypeTV-Schema baut und bettet TypeTypeTVTopShelf automatisch ein,
# sofern die Target-Abhaengigkeit im Xcode-Projekt vorhanden ist.
xcodebuild \
  -project "$PROJECT_FILE" \
  -scheme TypeTypeTV \
  -configuration "$CONFIG" \
  -sdk appletvos \
  -destination 'generic/platform=tvOS' \
  -derivedDataPath "$DERIVED_DATA" \
  -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$TEAM" \
  CODE_SIGN_STYLE=Automatic \
  "${ACTIONS[@]}"

APP="$DERIVED_DATA/Build/Products/${CONFIG}-appletvos/TypeTypeTV.app"
TOPSHELF="$APP/PlugIns/TypeTypeTVTopShelf.appex"

if [[ ! -d "$APP" ]]; then
  echo "FEHLER: Fertige App fehlt: $APP" >&2
  exit 1
fi
if [[ ! -d "$TOPSHELF" ]]; then
  echo "FEHLER: Top Shelf wurde nicht in die App eingebettet: $TOPSHELF" >&2
  echo "Pruefe die Target-Abhaengigkeit TypeTypeTV -> TypeTypeTVTopShelf (Embed)." >&2
  exit 1
fi

ACTUAL_APP_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")"
ACTUAL_SHELF_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$TOPSHELF/Info.plist")"

if [[ "$ACTUAL_SHELF_ID" != "${ACTUAL_APP_ID}.topshelf" ]]; then
  echo "FEHLER: Unerwartete Top-Shelf-Bundle-ID: $ACTUAL_SHELF_ID" >&2
  echo "Erwartet: ${ACTUAL_APP_ID}.topshelf" >&2
  exit 1
fi

echo "==> Build erfolgreich: $APP"
echo "==> Top Shelf eingebettet: $TOPSHELF"
echo "==> Bundle-IDs: $ACTUAL_APP_ID / $ACTUAL_SHELF_ID"

if [[ "$INSTALL" != true ]]; then
  echo "Fertig: $CONFIG gebaut, keine Installation angefordert."
  exit 0
fi

if [[ "$ACTUAL_APP_ID" != "$BUNDLE_ID" ]]; then
  echo "FEHLER: Die gebaute App hat die Bundle-ID '$ACTUAL_APP_ID'," >&2
  echo "aber erwartet wird '$BUNDLE_ID'." >&2
  echo "Setze die Bundle-IDs fuer Haupt-App und Top Shelf in der Projektkonfiguration" >&2
  echo "korrekt (nicht global PRODUCT_BUNDLE_IDENTIFIER ueberschreiben)." >&2
  exit 1
fi

echo "==> Installiere $APP auf Apple TV $TV_ID ..."
xcrun devicectl device install app \
  --device "$TV_ID" \
  "$APP"

if [[ "$CONSOLE" == true ]]; then
  echo "==> Starte $ACTUAL_APP_ID mit Live-Konsole (Strg+C zum Beenden der Anzeige) ..."
  xcrun devicectl device process launch \
    --device "$TV_ID" \
    --terminate-existing \
    --console \
    --environment-variables '{"OS_ACTIVITY_DT_MODE":"enable"}' \
    "$ACTUAL_APP_ID"
else
  echo "==> Starte $ACTUAL_APP_ID ..."
  xcrun devicectl device process launch \
    --device "$TV_ID" \
    --terminate-existing \
    "$ACTUAL_APP_ID"
  echo "Fertig: TypeTypeTV ($CONFIG) installiert und gestartet."
fi
