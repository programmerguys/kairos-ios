#!/usr/bin/env bash
# Kairos Ad Hoc archive + OTA (itms-services) packaging, CyberPoet LLC team.
#
# Same recipe as InkBoard's scripts/ios-ota.mjs: XcodeGen -> archive (Release,
# automatic signing, cloud-managed distribution cert via the App Store Connect
# API key) -> export `release-testing` (Ad Hoc) -> manifest.plist + install page.
#
# Secrets never live in this repo:
#   - ASC key id / issuer / .p8 path are read at run time from
#     ~/.appstoreconnect/aiteam.env (ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH).
#   - The public OTA URL (with its unguessable path) and the upload target come
#     from the environment or from Scripts/ota.local.env (gitignored):
#       KAIROS_OTA_BASE_URL=https://<host>/<secret-path>/kairos
#       KAIROS_OTA_UPLOAD_DEST=<ssh-host>:/srv/<path>/kairos   # rsync target, optional
#
# Usage:
#   Scripts/release-ota.sh --check
#   Scripts/release-ota.sh --dry-run
#   Scripts/release-ota.sh [--build-number N] [--no-upload]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCHEME="KairosApp"
PRODUCT="KairosApp"
BUNDLE_ID="io.haipro.kairos"
TEAM_ID="${KAIROS_TEAM_ID:-79G6523CV6}"      # CyberPoet LLC (public identifier)
TITLE="Kairos"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

CHECK=0; DRY=0; UPLOAD=1; BUILD_NUMBER="${KAIROS_BUILD_NUMBER:-}"
OUT="${KAIROS_OTA_OUT:-$ROOT/.tmp-ota}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK=1 ;;
    --dry-run) DRY=1 ;;
    --no-upload) UPLOAD=0 ;;
    --build-number) BUILD_NUMBER="$2"; shift ;;
    --output-dir) OUT="$2"; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

[[ -f "$ROOT/Scripts/ota.local.env" ]] && source "$ROOT/Scripts/ota.local.env"
OTA_BASE_URL="${KAIROS_OTA_BASE_URL:-}"
UPLOAD_DEST="${KAIROS_OTA_UPLOAD_DEST:-}"

# Parse only the three keys we need; never echo their values.
ASC_KEY_ID=""; ASC_ISSUER_ID=""; ASC_KEY_PATH=""
ASC_ENV="$HOME/.appstoreconnect/aiteam.env"
if [[ -f "$ASC_ENV" ]]; then
  while IFS='=' read -r key value; do
    case "$key" in
      ASC_KEY_ID) ASC_KEY_ID="$value" ;;
      ASC_ISSUER_ID) ASC_ISSUER_ID="$value" ;;
      ASC_KEY_PATH) ASC_KEY_PATH="${value/#\~/$HOME}" ;;
    esac
  done < "$ASC_ENV"
fi
ASC_FLAGS=()
if [[ -n "$ASC_KEY_ID" && -n "$ASC_ISSUER_ID" && -f "$ASC_KEY_PATH" ]]; then
  ASC_FLAGS=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
fi

marketing_version() { sed -n 's/^ *MARKETING_VERSION: *"\(.*\)".*/\1/p' "$ROOT/project.yml" | head -1; }

if [[ $CHECK -eq 1 ]]; then
  ok=1
  say() { printf "%s %s\n" "$1" "$2"; [[ "$1" != "[FAIL]" ]] || ok=0; }
  command -v xcodebuild >/dev/null && say "[OK]" "$(xcodebuild -version | head -1)" || say "[FAIL]" "xcodebuild missing"
  command -v xcodegen >/dev/null && say "[OK]" "XcodeGen $(xcodegen --version | awk '{print $2}')" || say "[FAIL]" "xcodegen missing (brew install xcodegen)"
  [[ ${#ASC_FLAGS[@]} -gt 0 ]] && say "[OK]" "ASC API key present (cloud-managed Ad Hoc signing)" \
    || say "[WARN]" "no ASC key in $ASC_ENV; signing falls back to the Xcode account session"
  ids="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  if grep -q "Apple Distribution: CyberPoet LLC" <<<"$ids"; then say "[OK]" "local Apple Distribution identity"
  else say "[WARN]" "no local Apple Distribution identity; export relies on cloud-managed signing"; fi
  [[ -n "$OTA_BASE_URL" ]] && say "[OK]" "KAIROS_OTA_BASE_URL set" || say "[WARN]" "KAIROS_OTA_BASE_URL not set (manifest gets a placeholder)"
  [[ -n "$UPLOAD_DEST" ]] && say "[OK]" "KAIROS_OTA_UPLOAD_DEST set" || say "[WARN]" "KAIROS_OTA_UPLOAD_DEST not set (artifacts stay local)"
  [[ $ok -eq 1 ]]; exit $?
fi

VERSION="$(marketing_version)"; VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%s)}"
ARCHIVE="$OUT/Kairos.xcarchive"; EXPORT="$OUT/export"

if [[ $DRY -eq 1 ]]; then
  printf '{"bundleId":"%s","teamId":"%s","version":"%s","build":"%s","out":"%s","ascKey":%s,"otaBaseUrl":%s,"uploadDest":%s}\n' \
    "$BUNDLE_ID" "$TEAM_ID" "$VERSION" "$BUILD_NUMBER" "$OUT" \
    "$([[ ${#ASC_FLAGS[@]} -gt 0 ]] && echo true || echo false)" \
    "$([[ -n "$OTA_BASE_URL" ]] && echo true || echo false)" \
    "$([[ -n "$UPLOAD_DEST" ]] && echo true || echo false)"
  exit 0
fi

rm -rf "$ARCHIVE" "$EXPORT"; mkdir -p "$OUT"
cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>release-testing</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>stripSwiftSymbols</key><true/>
  <key>thinning</key><string>&lt;none&gt;</string>
</dict>
</plist>
PLIST

echo "1/5 DeviceHub runtime + xcodegen"
"$ROOT/Scripts/bootstrap-devicehub.sh"
(cd "$ROOT" && xcodegen generate --quiet)

echo "2/5 archive $VERSION ($BUILD_NUMBER)"
xcodebuild -project "$ROOT/Kairos.xcodeproj" -scheme "$SCHEME" -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" \
  -skipMacroValidation -skipPackagePluginValidation \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" CODE_SIGN_IDENTITY=- AD_HOC_CODE_SIGNING_ALLOWED=YES archive -quiet
# The archive is signed locally with "-" (same recipe as Renma's TestFlight script); the real
# distribution signing and the Ad Hoc profiles are made in the export step, in the cloud, with the
# ASC key. Asking xcodebuild to provision at archive time fails with an ASC bearer-token error.

echo "3/5 export Ad Hoc"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" -allowProvisioningUpdates ${ASC_FLAGS[@]+"${ASC_FLAGS[@]}"} -quiet
IPA="$EXPORT/$PRODUCT.ipa"
[[ -f "$IPA" ]] || { echo "IPA not found at $IPA" >&2; exit 1; }
mv "$IPA" "$EXPORT/Kairos.ipa"; IPA="$EXPORT/Kairos.ipa"

echo "4/5 verify signing (Ad Hoc profile, no get-task-allow, packet-tunnel entitlement in app + tunnel)"
VERIFY="$OUT/verify"; rm -rf "$VERIFY"; mkdir -p "$VERIFY"
unzip -q "$IPA" -d "$VERIFY"
APP="$(ls -d "$VERIFY"/Payload/*.app)"
for bundle in "$APP" "$APP/PlugIns/KairosTunnelExtension.appex" "$APP/PlugIns/KairosActivityExtension.appex"; do
  ent="$(codesign -d --entitlements - --xml "$bundle" 2>/dev/null | plutil -convert json -o - - 2>/dev/null || true)"
  grep -q '"get-task-allow":true' <<<"$ent" && { echo "get-task-allow=true in $(basename "$bundle") (not Ad Hoc)" >&2; exit 1; }
  case "$bundle" in *.app|*Tunnel*) grep -q packet-tunnel-provider <<<"$ent" || { echo "missing packet-tunnel-provider in $(basename "$bundle")" >&2; exit 1; } ;; esac
done
security cms -D -i "$APP/embedded.mobileprovision" | plutil -extract ProvisionedDevices raw - >/dev/null 2>&1 \
  || { echo "embedded profile has no ProvisionedDevices: not an Ad Hoc profile" >&2; exit 1; }

echo "5/5 manifest + install page"
BASE="${OTA_BASE_URL:-https://YOUR_OTA_HOST/YOUR_SECRET_PATH/kairos}"; BASE="${BASE%/}"
cat > "$EXPORT/manifest.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>items</key>
  <array><dict>
    <key>assets</key>
    <array><dict>
      <key>kind</key><string>software-package</string>
      <key>url</key><string>${BASE}/Kairos.ipa?b=${BUILD_NUMBER}</string>
    </dict></array>
    <key>metadata</key>
    <dict>
      <key>bundle-identifier</key><string>${BUNDLE_ID}</string>
      <key>bundle-version</key><string>${VERSION}</string>
      <key>kind</key><string>software</string>
      <key>title</key><string>${TITLE}</string>
    </dict>
  </dict></array>
</dict>
</plist>
PLIST
MANIFEST_URL="$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "${BASE}/manifest.plist?b=${BUILD_NUMBER}")"
cat > "$EXPORT/index.html" <<HTML
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>安装 Kairos</title>
<style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px;background:#f6f6f4;color:#111;font-family:-apple-system,"PingFang SC",sans-serif}
.c{max-width:420px;width:100%;text-align:center}a{display:inline-block;margin-top:16px;padding:12px 24px;border-radius:10px;background:#111;color:#fff;text-decoration:none;font-weight:600}
p{color:#666;font-size:13px}</style></head>
<body><div class="c"><h1>Kairos</h1><p>请在 iPhone 的 Safari 中打开，点击安装（Ad Hoc，需已登记设备）。</p>
<a href="itms-services://?action=download-manifest&amp;url=${MANIFEST_URL}">安装 v${VERSION} (${BUILD_NUMBER})</a></div></body></html>
HTML
# Hot-OTA check-in: the app compares this with its own CFBundleVersion.
printf '{"bundleId":"%s","version":"%s","build":"%s","manifest":"%s/manifest.plist?b=%s"}\n' \
  "$BUNDLE_ID" "$VERSION" "$BUILD_NUMBER" "$BASE" "$BUILD_NUMBER" > "$EXPORT/latest.json"

if [[ $UPLOAD -eq 1 && -n "$UPLOAD_DEST" ]]; then
  echo "upload -> \$KAIROS_OTA_UPLOAD_DEST"
  # IPA first, pointers last, so a device never sees a manifest for a missing IPA.
  rsync -az "$EXPORT/Kairos.ipa" "$UPLOAD_DEST/"
  rsync -az "$EXPORT/manifest.plist" "$EXPORT/index.html" "$EXPORT/latest.json" "$UPLOAD_DEST/"
  [[ -n "$OTA_BASE_URL" ]] && curl -fsS -o /dev/null "${BASE}/latest.json" && echo "latest.json reachable"
else
  echo "upload skipped (set KAIROS_OTA_UPLOAD_DEST or drop --no-upload)"
fi
echo "done: $EXPORT"
