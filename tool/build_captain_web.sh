#!/usr/bin/env bash
# Builds the Captain web app (PWA) and packs it into assets/captain_web/captain_web.zip, which the
# POS app bundles and serves to phones at http://<pos-ip>:<port>/ (see lib/link/web_assets.dart).
# Run before building the POS APK. Usage: tool/build_captain_web.sh
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=build/captain_web
flutter build web -t lib/main_captain.dart --release --no-web-resources-cdn --no-wasm-dry-run -o "$OUT"
# The skwasm/wimp renderers only load in --wasm builds; phones use canvaskit. Drop them (~17 MB).
rm -rf "$OUT"/canvaskit/skwasm* "$OUT"/canvaskit/wimp* "$OUT"/canvaskit/webparagraph "$OUT"/canvaskit/*.symbols
mkdir -p assets/captain_web
rm -f assets/captain_web/captain_web.zip
(cd "$OUT" && zip -qr -9 "$OLDPWD/assets/captain_web/captain_web.zip" . -x '*.DS_Store')
ls -lh assets/captain_web/captain_web.zip
