#!/usr/bin/env bash
# Builds app/build/Tideline.app: the menu bar app, a copy of the daemon's sources, and the Deno
# runtime that runs them. Usage: app/build.sh [--debug]
set -euo pipefail
cd "$(dirname "$0")"

CONFIG=release
[[ "${1:-}" == "--debug" ]] && CONFIG=debug

# The Deno the app ships. To move to a new version, change these together: the checksums are the
# release's own deno-<arch>-apple-darwin.zip.sha256sum files, and every test should pass on it.
DENO_VERSION=2.7.11
DENO_TEAM=2H4KBF436B # Developer ID Application: Deno Land Inc.
case "$(uname -m)" in
  arm64)
    DENO_ARCH=aarch64
    DENO_SHA256=2da6fd51ad6af3b8711ff327b448b76b1dc8ee75678842aff637b6827205d8bd
    ;;
  x86_64)
    DENO_ARCH=x86_64
    DENO_SHA256=a01abae36024b9a6cfa9ffa5fa8325d71993e115fb7a8ab79f2720fe83b7fb5b
    ;;
  *)
    echo "No Deno pinned for $(uname -m)" >&2
    exit 1
    ;;
esac

# Download once into app/.cache, and only keep a binary whose zip matches the pinned checksum and
# which Deno Land signed.
fetch_deno() {
  local dest=".cache/deno-$DENO_VERSION-$DENO_ARCH"
  if [[ -x "$dest/deno" ]]; then
    echo "$dest/deno"
    return
  fi
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  local zip="deno-$DENO_ARCH-apple-darwin.zip"
  echo "Downloading Deno $DENO_VERSION ($DENO_ARCH)" >&2
  curl -fsSL --retry 2 -o "$tmp/$zip" \
    "https://github.com/denoland/deno/releases/download/v$DENO_VERSION/$zip"
  local got
  got="$(shasum -a 256 "$tmp/$zip" | cut -d' ' -f1)"
  if [[ "$got" != "$DENO_SHA256" ]]; then
    echo "Deno download doesn't match the pinned checksum: got $got" >&2
    exit 1
  fi
  unzip -q "$tmp/$zip" deno -d "$tmp/out"
  codesign --verify --strict "$tmp/out/deno"
  if ! codesign -dv "$tmp/out/deno" 2>&1 | grep -qx "TeamIdentifier=$DENO_TEAM"; then
    echo "Deno binary isn't signed by Deno Land ($DENO_TEAM)" >&2
    exit 1
  fi
  mkdir -p "$dest"
  mv "$tmp/out/deno" "$dest/deno"
  echo "$dest/deno"
}
DENO="$(fetch_deno)"

swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Tideline"

# Assemble beside the old bundle and swap at the end, so a running copy loses its files for a
# moment rather than for the whole build.
APP=build/Tideline.app
NEXT=build/Tideline.app.next
rm -rf "$NEXT"
mkdir -p "$NEXT/Contents/MacOS" "$NEXT/Contents/Resources/tideline" "$NEXT/Contents/Frameworks"
cp "$BIN" "$NEXT/Contents/MacOS/Tideline"
# Deno keeps Deno Land's signature; the app's signature seals it as nested code.
cp "$DENO" "$NEXT/Contents/MacOS/deno"
# SQLCipher (for the Signal current) is a dynamic framework; it keeps Zetetic's own signature.
cp -R "$(dirname "$BIN")/SQLCipher.framework" "$NEXT/Contents/Frameworks/"
cp Info.plist "$NEXT/Contents/Info.plist"
for p in daemon sdk schemas currents deno.json deno.lock; do
  cp -R "../$p" "$NEXT/Contents/Resources/tideline/"
done

# Sign with a stable identity, so what the user allowed survives a rebuild: Keychain "Always Allow"
# for Signal's key, reading Slack's data, Accessibility. macOS remembers those against the app's
# designated requirement. Ad hoc, that's the hash of this one build, so every rebuild is a new app
# and macOS asks again; with a certificate it's the certificate, which stays the same.
# TIDELINE_SIGN_IDENTITY picks one (a name or SHA-1); otherwise the first Apple Development
# identity. A distributable build needs a Developer ID and notarization.
IDENTITY="${TIDELINE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning |
  awk '/"Apple Development: / { print $2; exit }')}"
if [[ -z "$IDENTITY" ]] || ! codesign --force --timestamp=none --sign "$IDENTITY" "$NEXT"; then
  echo "warning: signing ad hoc; macOS will ask for Keychain and privacy permissions again" \
    "after every build. Set TIDELINE_SIGN_IDENTITY to a code-signing identity to stop that." >&2
  codesign --force --sign - "$NEXT"
fi
rm -rf "$APP"
mv "$NEXT" "$APP"
echo "Built $(pwd)/$APP (Deno $DENO_VERSION)"
