#pragma once

#include <Arduino.h>
#include <ArduinoJson.h>
#include <USB.h>
#include <USBHIDKeyboard.h>
#include <USBHIDMouse.h>
#include <math.h>

#include "kairos_protocol.h"

namespace kairos {

// Native USB-OTG HID Mouse + Keyboard engine with iOS AssistiveTouch relative
// coordinate anti-drift linear-zone stepping.
class HIDEngine {
public:
    void begin() {
        USB.productName("Kairos HID Bridge");
        USB.manufacturerName("Kairos");
        mouse_.begin();
        keyboard_.begin();
        USB.begin();
        usbStarted_ = true;
        needsRehome_ = true;
        curX_ = 0.0f;
        curY_ = 0.0f;
        movesSinceRehome_ = 0;
        lastMoveMs_ = millis();
    }

    const Calibration& calibration() const { return cal_; }
    float currentX() const { return curX_; }
    float currentY() const { return curY_; }
    bool isUsbStarted() const { return usbStarted_; }

    void markNeedsRehome() {
        needsRehome_ = true;
    }

    // Executes one JSON command line and writes a compact JSON reply into `replyOut`.
    void executeJson(const String& rawLine, String& replyOut) {
        const unsigned long started = millis();
        JsonDocument doc;
        DeserializationError parseErr = deserializeJson(doc, rawLine);

        uint32_t id = doc["id"] | 0;
        const char* cmdC = doc["cmd"] | "";
        String cmd(cmdC);

        if (parseErr) {
            buildReply(replyOut, id, false, cmd.length() ? cmd : String("invalid"),
                       String("json_parse_error: ") + parseErr.c_str(),
                       millis() - started);
            return;
        }

        if (cmd.isEmpty()) {
            buildReply(replyOut, id, false, "unknown", "missing_cmd", millis() - started);
            return;
        }

        String errorMsg;
        bool ok = false;

        if (cmd == "ping") {
            ok = true;
        } else if (cmd == "home") {
            ok = sendHome();
        } else if (cmd == "paste") {
            ok = sendPaste();
        } else if (cmd == "rehome") {
            rehomeToOrigin();
            ok = true;
        } else if (cmd == "setCalibration") {
            ok = handleSetCalibration(doc, errorMsg);
        } else if (cmd == "tap") {
            float x = doc["x"] | -1.0f;
            float y = doc["y"] | -1.0f;
            ok = handleTap(x, y, false, errorMsg);
        } else if (cmd == "doubleTap") {
            float x = doc["x"] | -1.0f;
            float y = doc["y"] | -1.0f;
            ok = handleTap(x, y, true, errorMsg);
        } else if (cmd == "longPress") {
            float x = doc["x"] | -1.0f;
            float y = doc["y"] | -1.0f;
            int ms = doc["ms"] | 700;
            ok = handleLongPress(x, y, ms, errorMsg);
        } else if (cmd == "drag") {
            float x1 = doc["x1"] | -1.0f;
            float y1 = doc["y1"] | -1.0f;
            float x2 = doc["x2"] | -1.0f;
            float y2 = doc["y2"] | -1.0f;
            int ms = doc["ms"] | 350;
            ok = handleDrag(x1, y1, x2, y2, ms, errorMsg);
        } else if (cmd == "scroll") {
            float x = doc["x"] | 0.5f;
            float y = doc["y"] | 0.5f;
            int dx = doc["dx"] | 0;
            int dy = doc["dy"] | 0;
            ok = handleScroll(x, y, dx, dy, errorMsg);
        } else if (cmd == "typeAscii") {
            const char* text = doc["text"] | "";
            ok = handleTypeAscii(text, errorMsg);
        } else if (cmd == "key") {
            const char* name = doc["name"] | "";
            ok = handleKey(name, doc["mods"], errorMsg);
        } else {
            errorMsg = "unsupported_cmd:" + cmd;
            ok = false;
        }

        buildReply(replyOut, id, ok, cmd, errorMsg, millis() - started);
    }

private:
    USBHIDMouse mouse_;
    USBHIDKeyboard keyboard_;
    Calibration cal_;
    bool usbStarted_ = false;
    bool needsRehome_ = true;
    float curX_ = 0.0f;
    float curY_ = 0.0f;
    int movesSinceRehome_ = 0;
    unsigned long lastMoveMs_ = 0;

    static float clampNorm(float v) {
        if (isnan(v) || isinf(v)) return 0.5f;
        if (v < 0.0f) return 0.0f;
        if (v > 1.0f) return 1.0f;
        return v;
    }

    static int clampInt(int v, int lo, int hi) {
        if (v < lo) return lo;
        if (v > hi) return hi;
        return v;
    }

    static float clampFloat(float v, float lo, float hi) {
        if (isnan(v) || isinf(v)) return lo;
        if (v < lo) return lo;
        if (v > hi) return hi;
        return v;
    }

    float spanCountsX() const {
        return cal_.screenW * cal_.scaleX;
    }

    float spanCountsY() const {
        return cal_.screenH * cal_.scaleY;
    }

    // Slams cursor deterministically to the top-left (0, 0) clamp so cumulative
    // relative drift is completely zeroed before linear-zone stepping begins.
    void rehomeToOrigin() {
        mouse_.release(MOUSE_ALL);
        const float diagX = spanCountsX() * 1.45f;
        const float diagY = spanCountsY() * 1.45f;
        const int sweepStep = 36;
        const int sweepCount = max(
            12,
            max(static_cast<int>(ceilf(diagX / sweepStep)),
                static_cast<int>(ceilf(diagY / sweepStep))));

        for (int i = 0; i < sweepCount; ++i) {
            mouse_.move(-sweepStep, -sweepStep, 0, 0);
            delay(8);
        }
        // Final gentle linear-zone settle at the corner clamp.
        const int settleStep = clampInt(cal_.maxStep, 2, 16);
        for (int i = 0; i < 4; ++i) {
            mouse_.move(-settleStep, -settleStep, 0, 0);
            delay(cal_.stepDelayMs);
        }
        // Allow iOS AssistiveTouch pointer acceleration velocity to decay to zero.
        delay(30);

        curX_ = 0.0f;
        curY_ = 0.0f;
        needsRehome_ = false;
        movesSinceRehome_ = 0;
        lastMoveMs_ = millis();
    }

    void rehomeIfNeeded() {
        const unsigned long now = millis();
        const bool idleExpired = (now - lastMoveMs_) >= kAutoRehomeIdleMs;
        if (needsRehome_ || movesSinceRehome_ >= kAutoRehomeMoveLimit || idleExpired) {
            rehomeToOrigin();
        }
    }

    // Walks from (curX_, curY_) to normalized (nx, ny) strictly within the
    // AssistiveTouch linear zone (|dx| <= maxStep, |dy| <= maxStep).
    void moveNormalizedLinear(float nx, float ny, int overrideStepDelayMs = -1) {
        const float targetX = clampNorm(nx) * spanCountsX();
        const float targetY = clampNorm(ny) * spanCountsY();
        const float totalDx = targetX - curX_;
        const float totalDy = targetY - curY_;

        const int maxStep = clampInt(cal_.maxStep, 2, 40);
        const int stepDelay = overrideStepDelayMs > 0
                                  ? overrideStepDelayMs
                                  : clampInt(cal_.stepDelayMs, 4, 50);

        const int stepsX = static_cast<int>(ceilf(fabsf(totalDx) / static_cast<float>(maxStep)));
        const int stepsY = static_cast<int>(ceilf(fabsf(totalDy) / static_cast<float>(maxStep)));
        const int steps = max(stepsX, stepsY);

        if (steps <= 0) {
            lastMoveMs_ = millis();
            return;
        }

        const float startX = curX_;
        const float startY = curY_;

        for (int i = 1; i <= steps; ++i) {
            const float progress = static_cast<float>(i) / static_cast<float>(steps);
            const float desiredX = startX + totalDx * progress;
            const float desiredY = startY + totalDy * progress;

            int dx = static_cast<int>(lroundf(desiredX - curX_));
            int dy = static_cast<int>(lroundf(desiredY - curY_));
            dx = clampInt(dx, -maxStep, maxStep);
            dy = clampInt(dy, -maxStep, maxStep);

            if (dx != 0 || dy != 0) {
                mouse_.move(static_cast<int8_t>(dx), static_cast<int8_t>(dy), 0, 0);
                curX_ += static_cast<float>(dx);
                curY_ += static_cast<float>(dy);
            }
            delay(stepDelay);
        }

        movesSinceRehome_ += 1;
        lastMoveMs_ = millis();
    }

    bool handleSetCalibration(const JsonDocument& doc, String& err) {
        bool screenChanged = false;

        if (!doc["scaleX"].isNull()) {
            cal_.scaleX = clampFloat(doc["scaleX"].as<float>(), 0.35f, 2.50f);
        }
        if (!doc["scaleY"].isNull()) {
            cal_.scaleY = clampFloat(doc["scaleY"].as<float>(), 0.35f, 2.50f);
        }
        if (!doc["maxStep"].isNull()) {
            cal_.maxStep = clampInt(doc["maxStep"].as<int>(), 2, 40);
        }
        if (!doc["stepDelayMs"].isNull()) {
            cal_.stepDelayMs = clampInt(doc["stepDelayMs"].as<int>(), 4, 50);
        }
        if (!doc["screenW"].isNull()) {
            float newW = clampFloat(doc["screenW"].as<float>(), 200.0f, 3000.0f);
            if (fabsf(newW - cal_.screenW) > 1.0f) {
                cal_.screenW = newW;
                screenChanged = true;
            }
        }
        if (!doc["screenH"].isNull()) {
            float newH = clampFloat(doc["screenH"].as<float>(), 200.0f, 3000.0f);
            if (fabsf(newH - cal_.screenH) > 1.0f) {
                cal_.screenH = newH;
                screenChanged = true;
            }
        }

        const bool forceRehome = doc["rehome"] | false;
        if (screenChanged || forceRehome) {
            rehomeToOrigin();
        }
        (void)err;
        return true;
    }

    bool handleTap(float x, float y, bool isDouble, String& err) {
        if (x < 0.0f || y < 0.0f) {
            err = "invalid_coordinates";
            return false;
        }
        rehomeIfNeeded();
        moveNormalizedLinear(x, y);
        delay(20);
        mouse_.press(MOUSE_LEFT);
        delay(35);
        mouse_.release(MOUSE_LEFT);
        if (isDouble) {
            delay(80);
            mouse_.press(MOUSE_LEFT);
            delay(35);
            mouse_.release(MOUSE_LEFT);
        }
        return true;
    }

    bool handleLongPress(float x, float y, int durationMs, String& err) {
        if (x < 0.0f || y < 0.0f) {
            err = "invalid_coordinates";
            return false;
        }
        const int clampedMs = clampInt(durationMs, 150, 5000);
        rehomeIfNeeded();
        moveNormalizedLinear(x, y);
        delay(20);
        mouse_.press(MOUSE_LEFT);
        delay(clampedMs);
        mouse_.release(MOUSE_LEFT);
        return true;
    }

    bool handleDrag(float x1, float y1, float x2, float y2, int durationMs, String& err) {
        if (x1 < 0.0f || y1 < 0.0f || x2 < 0.0f || y2 < 0.0f) {
            err = "invalid_coordinates";
            return false;
        }
        const int clampedMs = clampInt(durationMs, 120, 4000);
        rehomeIfNeeded();
        moveNormalizedLinear(x1, y1);
        delay(25);
        mouse_.press(MOUSE_LEFT);
        delay(45);

        const float dxCounts = fabsf((clampNorm(x2) - clampNorm(x1)) * spanCountsX());
        const float dyCounts = fabsf((clampNorm(y2) - clampNorm(y1)) * spanCountsY());
        const int estSteps = max(
            1,
            static_cast<int>(ceilf(max(dxCounts, dyCounts) / static_cast<float>(clampInt(cal_.maxStep, 2, 40)))));
        const int pacedDelay = clampInt(clampedMs / estSteps, cal_.stepDelayMs, 45);

        moveNormalizedLinear(x2, y2, pacedDelay);
        delay(35);
        mouse_.release(MOUSE_LEFT);
        return true;
    }

    bool handleScroll(float x, float y, int dx, int dy, String& err) {
        if (x >= 0.0f && y >= 0.0f) {
            rehomeIfNeeded();
            moveNormalizedLinear(x, y);
            delay(20);
        }
        const int steps = max(abs(dx), abs(dy));
        if (steps == 0) {
            (void)err;
            return true;
        }
        const int clampedSteps = clampInt(steps, 1, 60);
        int remX = clampInt(dx, -60, 60);
        int remY = clampInt(dy, -60, 60);
        for (int i = 0; i < clampedSteps && (remX != 0 || remY != 0); ++i) {
            int8_t stepH = 0;
            int8_t stepV = 0;
            if (remX > 0) { stepH = 1; remX -= 1; }
            else if (remX < 0) { stepH = -1; remX += 1; }
            if (remY > 0) { stepV = 1; remY -= 1; }
            else if (remY < 0) { stepV = -1; remY += 1; }
            mouse_.move(0, 0, stepV, stepH);
            delay(18);
        }
        return true;
    }

    bool sendHome() {
        keyboard_.releaseAll();
        keyboard_.press(KEY_LEFT_GUI);
        delay(15);
        keyboard_.press('h');
        delay(45);
        keyboard_.releaseAll();
        return true;
    }

    bool sendPaste() {
        keyboard_.releaseAll();
        keyboard_.press(KEY_LEFT_GUI);
        delay(15);
        keyboard_.press('v');
        delay(45);
        keyboard_.releaseAll();
        return true;
    }

    bool handleTypeAscii(const char* text, String& err) {
        if (!text) {
            err = "null_text";
            return false;
        }
        keyboard_.releaseAll();
        for (size_t i = 0; text[i] != '\0'; ++i) {
            const uint8_t ch = static_cast<uint8_t>(text[i]);
            if (ch == '\n') {
                keyboard_.write(KEY_RETURN);
            } else if (ch == '\t') {
                keyboard_.write(KEY_TAB);
            } else if (ch >= 0x20 && ch <= 0x7E) {
                keyboard_.write(ch);
            } else {
                // Skip non-ASCII bytes; iOS driver routes Unicode via clipboard + paste.
                continue;
            }
            delay(14);
        }
        keyboard_.releaseAll();
        return true;
    }

    static uint8_t resolveNamedKey(const String& lower) {
        if (lower == "return" || lower == "enter") return KEY_RETURN;
        if (lower == "backspace") return KEY_BACKSPACE;
        if (lower == "delete" || lower == "del") return KEY_DELETE;
        if (lower == "escape" || lower == "esc") return KEY_ESC;
        if (lower == "tab") return KEY_TAB;
        if (lower == "space") return ' ';
        if (lower == "up") return KEY_UP_ARROW;
        if (lower == "down") return KEY_DOWN_ARROW;
        if (lower == "left") return KEY_LEFT_ARROW;
        if (lower == "right") return KEY_RIGHT_ARROW;
        if (lower == "home") return KEY_HOME;
        if (lower == "end") return KEY_END;
        if (lower == "pageup") return KEY_PAGE_UP;
        if (lower == "pagedown") return KEY_PAGE_DOWN;
        if (lower.length() == 1) {
            const uint8_t ch = static_cast<uint8_t>(lower[0]);
            if (ch >= 0x20 && ch <= 0x7E) return ch;
        }
        return 0;
    }

    bool handleKey(const char* rawName, JsonVariantConst modsVar, String& err) {
        String name(rawName ? rawName : "");
        name.trim();
        name.toLowerCase();
        const uint8_t keyCode = resolveNamedKey(name);
        if (keyCode == 0) {
            err = "unknown_key:" + name;
            return false;
        }

        keyboard_.releaseAll();
        if (modsVar.is<JsonArrayConst>()) {
            for (JsonVariantConst m : modsVar.as<JsonArrayConst>()) {
                String mod(m.as<const char*>() ? m.as<const char*>() : "");
                mod.toLowerCase();
                if (mod == "cmd" || mod == "gui" || mod == "meta" || mod == "super") {
                    keyboard_.press(KEY_LEFT_GUI);
                } else if (mod == "shift") {
                    keyboard_.press(KEY_LEFT_SHIFT);
                } else if (mod == "ctrl" || mod == "control") {
                    keyboard_.press(KEY_LEFT_CTRL);
                } else if (mod == "alt" || mod == "option") {
                    keyboard_.press(KEY_LEFT_ALT);
                }
            }
            delay(15);
        }

        keyboard_.press(keyCode);
        delay(35);
        keyboard_.releaseAll();
        return true;
    }

    void buildReply(String& out, uint32_t id, bool ok, const String& cmd,
                    const String& error, uint32_t elapsedMs) const {
        JsonDocument resp;
        resp["id"] = id;
        resp["ok"] = ok;
        resp["cmd"] = cmd;
        if (!error.isEmpty()) {
            resp["error"] = error;
        }
        resp["elapsedMs"] = elapsedMs;
        resp["board"] = KAIROS_BOARD_NAME;
        resp["fw"] = KAIROS_FW_VERSION;
        resp["usb"] = usbStarted_;
        resp["x"] = roundf(curX_ * 10.0f) / 10.0f;
        resp["y"] = roundf(curY_ * 10.0f) / 10.0f;
        resp["scaleX"] = cal_.scaleX;
        resp["scaleY"] = cal_.scaleY;
        resp["maxStep"] = cal_.maxStep;
        resp["stepDelayMs"] = cal_.stepDelayMs;

        out.clear();
        serializeJson(resp, out);
        out += '\n';
    }
};

}  // namespace kairos
