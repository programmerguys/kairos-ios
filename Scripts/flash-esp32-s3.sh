#!/usr/bin/env bash
# One-click build & flash script for Kairos ESP32-S3 USB-HID + BLE Bridge firmware.
# Usage:
#   Scripts/flash-esp32-s3.sh [--board xiao|supermini] [--port /dev/cu.usbmodem*] [--build-only]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FW_DIR="$ROOT_DIR/Firmware/KairosHIDBridge"

BOARD="xiao"
PORT=""
BUILD_ONLY=0

usage() {
    cat <<'EOF'
Usage: Scripts/flash-esp32-s3.sh [options]

Options:
  --board <xiao|supermini>   Target board (default: xiao -> seeed_xiao_esp32s3)
  --port <device>            Explicit serial port (auto-detected if omitted)
  --build-only               Compile firmware only; do not upload
  -h, --help                 Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --board)
            [[ $# -ge 2 ]] || { echo "error: --board requires a value" >&2; exit 2; }
            BOARD="$2"
            shift 2
            ;;
        --port)
            [[ $# -ge 2 ]] || { echo "error: --port requires a value" >&2; exit 2; }
            PORT="$2"
            shift 2
            ;;
        --build-only)
            BUILD_ONLY=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown argument '$1'" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "$BOARD" in
    xiao|seeed_xiao_esp32s3)
        PIO_ENV="seeed_xiao_esp32s3"
        ;;
    supermini|esp32s3_supermini)
        PIO_ENV="esp32s3_supermini"
        ;;
    *)
        echo "error: unsupported board '$BOARD' (expected xiao or supermini)" >&2
        exit 2
        ;;
esac

resolve_pio() {
    if command -v pio >/dev/null 2>&1; then
        command -v pio
        return 0
    fi
    local candidates=(
        "$HOME/.local/share/kairos-pio/bin/pio"
        "$HOME/.platformio/penv/bin/pio"
        "$HOME/.local/bin/pio"
    )
    for c in "${candidates[@]}"; do
        if [[ -x "$c" ]]; then
            echo "$c"
            return 0
        fi
    done
    return 1
}

if ! PIO_BIN="$(resolve_pio)"; then
    cat >&2 <<'EOF'
error: PlatformIO CLI (`pio`) not found.
Install into an isolated user venv without touching system Python:
  uv venv ~/.local/share/kairos-pio
  uv pip install --python ~/.local/share/kairos-pio/bin/python platformio
EOF
    exit 1
fi

detect_port() {
    local matches=()
    local pattern
    for pattern in /dev/cu.usbmodem* /dev/cu.usbserial* /dev/cu.SLAB_USBtoUART* /dev/cu.wchusbserial* /dev/ttyACM* /dev/ttyUSB*; do
        for dev in $pattern; do
            if [[ -e "$dev" ]]; then
                matches+=("$dev")
            fi
        done
    done
    if [[ ${#matches[@]} -eq 0 ]]; then
        return 1
    fi
    if [[ ${#matches[@]} -gt 1 ]]; then
        echo "Multiple serial ports detected; using first (${matches[0]}). Override with --port:" >&2
        printf '  %s\n' "${matches[@]}" >&2
    fi
    echo "${matches[0]}"
}

echo "==> Kairos HID Bridge Firmware"
echo "    Project : $FW_DIR"
echo "    Env     : $PIO_ENV"
echo "    PIO     : $PIO_BIN"

if [[ $BUILD_ONLY -eq 1 ]]; then
    "$PIO_BIN" run -d "$FW_DIR" -e "$PIO_ENV"
    echo "==> Build succeeded: $FW_DIR/.pio/build/$PIO_ENV/firmware.bin"
    exit 0
fi

if [[ -z "$PORT" ]]; then
    if ! PORT="$(detect_port)"; then
        cat >&2 <<'EOF'
error: no ESP32-S3 serial port detected (/dev/cu.usbmodem* / /dev/cu.usbserial*).
Tip: if the board already runs Kairos USB-HID firmware (CDC disabled),
hold the BOOT button while plugging it into USB, then re-run this script.
EOF
        exit 1
    fi
fi

echo "    Port    : $PORT"
"$PIO_BIN" run -d "$FW_DIR" -e "$PIO_ENV" -t upload --upload-port "$PORT"
echo "==> Flash succeeded! Unplug from Mac and connect to iPhone via Type-C male-to-male adapter."
