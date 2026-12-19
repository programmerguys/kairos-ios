#include <Arduino.h>

#include "kairos_ble_service.h"
#include "kairos_hid_engine.h"
#include "kairos_protocol.h"

namespace {

kairos::HIDEngine gHid;
kairos::BLEBridgeService gBle;

unsigned long gLastLedToggleMs = 0;
bool gLedState = false;
bool gWasConnected = false;

void setLed(bool on) {
#if KAIROS_LED_ACTIVE_LOW
    digitalWrite(KAIROS_LED_PIN, on ? LOW : HIGH);
#else
    digitalWrite(KAIROS_LED_PIN, on ? HIGH : LOW);
#endif
    gLedState = on;
}

void pulseLedCommand() {
    setLed(false);
    delay(15);
    setLed(true);
}

void updateStatusLed(bool connected) {
    const unsigned long now = millis();
    if (connected) {
        if (!gLedState) setLed(true);
    } else {
        // Advertising heartbeat: blink every 300ms while waiting for Kairos-HID connection.
        if (now - gLastLedToggleMs >= 300) {
            gLastLedToggleMs = now;
            setLed(!gLedState);
        }
    }
}

}  // namespace

void setup() {
    pinMode(KAIROS_LED_PIN, OUTPUT);
    setLed(true);
    delay(80);
    setLed(false);

    // 1) Bring up native USB-OTG HID Mouse + Keyboard before BLE so iPhone
    //    enumerates the composite HID device immediately upon plug-in.
    gHid.begin();

    // 2) Bring up BLE GATT server advertising as "Kairos-HID".
    gBle.begin();
}

void loop() {
    gBle.serviceMaintenance();

    const bool connected = gBle.isConnected();
    if (connected && !gWasConnected) {
        // Fresh BLE session: force a clean (0, 0) rehome on next pointer move.
        gHid.markNeedsRehome();
    }
    gWasConnected = connected;

    updateStatusLed(connected);

    String commandLine;
    if (gBle.dequeueCommand(commandLine)) {
        pulseLedCommand();
        String reply;
        gHid.executeJson(commandLine, reply);
        gBle.sendStatusReply(reply);
    } else {
        delay(4);
    }
}
