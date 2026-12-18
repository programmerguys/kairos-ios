#!/usr/bin/env bash
# Fetches and builds the pinned DeviceHub native runtime that drives this iPhone's developer
# services (screenshots, touch, Home, 6-digit Developer Mode pairing):
#
#   .build/devicehub/                               device-hub-ios @ pinned revision + probe patch
#   .build/devicehub/Packages/DeviceHubKit          Swift packages (SPM, iOS 27)
#   .build/devicehub/Rust/Artifacts/DeviceHubFFI.xcframework   Rust idevice bridge (arm64 device + sim)
#
# Everything lands in the gitignored .build/ directory. The pin, the patch checksum and the
# patched-file hashes live in Scripts/devicehub/dependencies.json; nothing is reset or overwritten.
# Re-running is cheap: an existing xcframework is kept unless --rebuild is passed.
#
# Requirements: Xcode 27, python3, git, rsync, rustup (ripgrep optional: grep -E shim) (cargo does NOT need to be on PATH; the
# toolchain's bin directory is resolved through `rustup which` and prepended here).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export RUSTUP_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-1.95.0}"
REBUILD=0
[[ "${1:-}" == "--rebuild" ]] && REBUILD=1

XCFRAMEWORK="$ROOT/.build/devicehub/Rust/Artifacts/DeviceHubFFI.xcframework"
if [[ $REBUILD -eq 0 && -d "$XCFRAMEWORK/ios-arm64" && -d "$XCFRAMEWORK/ios-arm64-simulator" ]]; then
  echo "DeviceHub runtime already prepared: $XCFRAMEWORK"
  exit 0
fi

# Non-login shells (Xcode build phases, CI, launchd) often miss Homebrew. Upstream's xcframework
# script needs rustup and ripgrep (rg), so add the usual Homebrew / cargo locations when present.
for candidate in /opt/homebrew/bin /usr/local/bin "$HOME/.cargo/bin"; do
  [[ -d "$candidate" && ":$PATH:" != *":$candidate:"* ]] && export PATH="$PATH:$candidate"
done
# rustup is often installed without ~/.cargo/bin on PATH (Homebrew rustup). Resolve the pinned
# toolchain's bin directory explicitly so cargo/rustc are found by the upstream build scripts.
command -v rustup >/dev/null 2>&1 || { echo "error: rustup is required (brew install rustup)" >&2; exit 1; }
rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal >/dev/null
rustup target add --toolchain "$RUSTUP_TOOLCHAIN" aarch64-apple-ios aarch64-apple-ios-sim >/dev/null
TOOLCHAIN_BIN="$(dirname "$(rustup which --toolchain "$RUSTUP_TOOLCHAIN" cargo)")"
export PATH="$TOOLCHAIN_BIN:$PATH"
echo "Rust toolchain: $(rustc --version) ($TOOLCHAIN_BIN)"

# Upstream only calls `rg -q` / `rg -qx` on stdin; POSIX grep -E covers both, so a missing ripgrep
# is replaced by a two-line shim instead of becoming an install requirement.
if ! command -v rg >/dev/null 2>&1; then
  SHIM="$ROOT/.build/devicehub-tools"
  mkdir -p "$SHIM"
  printf '#!/bin/sh\nexec grep -E "$@"\n' > "$SHIM/rg"
  chmod +x "$SHIM/rg"
  export PATH="$SHIM:$PATH"
fi

for tool in python3 git rsync rg xcodebuild; do
  command -v "$tool" >/dev/null || { echo "error: missing build tool: $tool" >&2; exit 1; }
done

python3 "$ROOT/Scripts/devicehub/bootstrap.py"
bash "$ROOT/Scripts/devicehub/build-pairing.sh"
echo "DeviceHub runtime ready: $XCFRAMEWORK"
