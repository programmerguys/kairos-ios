#pragma once

#include <Arduino.h>

// -----------------------------------------------------------------------------
// Kairos BLE-HID Bridge Protocol Constants (1:1 match with BLEHIDProtocol.swift)
// -----------------------------------------------------------------------------
namespace kairos {

static constexpr const char* kBleDeviceName = "Kairos-HID";
static constexpr const char* kBleServiceUUID = "8A4F0001-3B6C-4D2E-9F1A-7C8E5D3B2A10";
static constexpr const char* kBleCommandCharUUID = "8A4F0002-3B6C-4D2E-9F1A-7C8E5D3B2A10";
static constexpr const char* kBleStatusCharUUID = "8A4F0003-3B6C-4D2E-9F1A-7C8E5D3B2A10";

#ifndef KAIROS_FW_VERSION
#define KAIROS_FW_VERSION "0.2.5"
#endif

#ifndef KAIROS_BOARD_NAME
#define KAIROS_BOARD_NAME "esp32s3"
#endif

#ifndef KAIROS_LED_PIN
#define KAIROS_LED_PIN 21
#endif

#ifndef KAIROS_LED_ACTIVE_LOW
#define KAIROS_LED_ACTIVE_LOW 1
#endif

// Default iOS AssistiveTouch linear-zone calibration (iPhone Duo folded outer screen).
static constexpr float kDefaultScreenWidth = 466.0f;
static constexpr float kDefaultScreenHeight = 678.0f;
static constexpr float kDefaultScaleX = 1.0f;
static constexpr float kDefaultScaleY = 1.0f;
static constexpr int kDefaultMaxStep = 12;
static constexpr int kDefaultStepDelayMs = 15;
static constexpr int kAutoRehomeMoveLimit = 15;
static constexpr unsigned long kAutoRehomeIdleMs = 60000UL;

struct Calibration {
    float scaleX = kDefaultScaleX;
    float scaleY = kDefaultScaleY;
    float screenW = kDefaultScreenWidth;
    float screenH = kDefaultScreenHeight;
    int maxStep = kDefaultMaxStep;
    int stepDelayMs = kDefaultStepDelayMs;
};

struct CommandReply {
    uint32_t id = 0;
    bool ok = true;
    String cmd;
    String error;
    uint32_t elapsedMs = 0;
};

}  // namespace kairos
