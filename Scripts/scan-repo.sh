#!/usr/bin/env bash
# Repository hygiene gate (run locally and in CI): fails on anything that must never be published.
#   - API keys / tokens, PEM private keys, signing material
#   - private-network IPv4 addresses (except the documented loopback service address)
#   - device UDIDs and e-mail addresses
#   - names of products this project must not reference
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
report() { echo "::error::$1"; echo "$2" | sed 's/^/    /'; fail=1; }
files() { git ls-files -co --exclude-standard | grep -vE '^(LICENSE|Licenses/|.*\.png$)' ; }
scan() { files | xargs grep -nIE "$1" 2>/dev/null | grep -vE "${2:-^$}" || true; }

# Signing material must not be tracked at all.
bad_files="$(files | grep -iE '\.(p8|p12|pem|key|mobileprovision|cer|ipa)$|(^|/)ota\.local\.env$' || true)"
[[ -z "$bad_files" ]] || report "signing material or local env tracked" "$bad_files"

hits="$(scan '-----BEGIN [A-Z ]*PRIVATE KEY-----')"
[[ -z "$hits" ]] || report "PEM private key" "$hits"

# Provider key shapes: OpenAI/DashScope sk-..., Google AIza..., GitHub, Slack, AWS.
hits="$(scan '(sk-[A-Za-z0-9_-]{20,}|AIza[0-9A-Za-z_-]{30,}|gh[pousr]_[A-Za-z0-9]{30,}|xox[abpr]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16})')"
[[ -z "$hits" ]] || report "credential-shaped string" "$hits"

# RFC 1918 addresses. Allowed: 10.7.0.x, the on-device developer-service address (a protocol
# constant), and LocalPacketRouteTests, whose synthetic addresses test tunnel address validation.
hits="$(scan '(^|[^0-9.])(10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|192\.168\.[0-9]{1,3}\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3})' '10\.7\.0\.[0-9]+|10\.7\.0\.0/|^Packages/KairosTunnel/Tests/KairosTunnelTests/LocalPacketRouteTests\.swift:')"
[[ -z "$hits" ]] || report "private IPv4 address" "$hits"

hits="$(scan '[0-9]{8}-[0-9A-F]{16}')"
[[ -z "$hits" ]] || report "device UDID" "$hits"

hits="$(scan '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' 'noreply|example\.(com|org)|@(main|MainActor)')"
[[ -z "$hits" ]] || report "e-mail address" "$hits"

hits="$(files | xargs grep -niIE 't[a]ku' 2>/dev/null || true)"
[[ -z "$hits" ]] || report "forbidden product name" "$hits"

[[ $fail -eq 0 ]] && echo "scan-repo: clean"
exit $fail
