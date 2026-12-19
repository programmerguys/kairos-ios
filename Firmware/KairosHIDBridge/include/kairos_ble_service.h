#pragma once

#include <Arduino.h>
#include <BLE2902.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>

#include "kairos_protocol.h"

namespace kairos {

// Thread-safe BLE GATT service ("Kairos-HID") with decoupled command queue so
// USB HID blocking motions execute in loop() rather than inside BLE callbacks.
class BLEBridgeService : public BLEServerCallbacks, public BLECharacteristicCallbacks {
public:
    static constexpr size_t kQueueCapacity = 16;
    static constexpr size_t kMaxLineBytes = 512;

    void begin() {
        BLEDevice::init(kBleDeviceName);
        BLEDevice::setMTU(256);

        server_ = BLEDevice::createServer();
        server_->setCallbacks(this);

        BLEService* service = server_->createService(kBleServiceUUID);

        cmdChar_ = service->createCharacteristic(
            kBleCommandCharUUID,
            BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR);
        cmdChar_->setCallbacks(this);

        statusChar_ = service->createCharacteristic(
            kBleStatusCharUUID,
            BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_NOTIFY);
        statusChar_->addDescriptor(new BLE2902());
        statusChar_->setValue("{\"ok\":true,\"cmd\":\"ready\",\"fw\":\"" KAIROS_FW_VERSION "\"}\n");

        service->start();

        BLEAdvertising* advertising = BLEDevice::getAdvertising();
        advertising->addServiceUUID(kBleServiceUUID);
        advertising->setScanResponse(true);
        // iOS-friendly connection interval hints (7.5ms - 15ms) for low-latency HID.
        advertising->setMinPreferred(0x06);
        advertising->setMaxPreferred(0x12);
        BLEDevice::startAdvertising();
        advertisingActive_ = true;
    }

    bool isConnected() const { return connected_; }

    // Called from loop() to restart BLE advertising shortly after a disconnect.
    void serviceMaintenance() {
        if (restartAdvertisingAtMs_ != 0 && millis() >= restartAdvertisingAtMs_) {
            restartAdvertisingAtMs_ = 0;
            if (!connected_) {
                BLEDevice::startAdvertising();
                advertisingActive_ = true;
            }
        }
    }

    // Pops one queued JSON command line if available.
    bool dequeueCommand(String& outLine) {
        portENTER_CRITICAL(&mux_);
        if (queueCount_ == 0) {
            portEXIT_CRITICAL(&mux_);
            return false;
        }
        outLine = queue_[queueHead_];
        queue_[queueHead_].clear();
        queueHead_ = (queueHead_ + 1) % kQueueCapacity;
        queueCount_ -= 1;
        portEXIT_CRITICAL(&mux_);
        return true;
    }

    // Sends a status reply via BLE Notify (chunked safely for conservative MTU).
    void sendStatusReply(const String& payload) {
        if (!statusChar_) return;
        statusChar_->setValue(reinterpret_cast<uint8_t*>(const_cast<char*>(payload.c_str())),
                              payload.length());
        if (!connected_) return;

        // Chunk at 180 bytes so replies never truncate even on 185-byte iOS MTU.
        const size_t total = payload.length();
        const size_t chunkMax = 180;
        if (total <= chunkMax) {
            statusChar_->notify();
            return;
        }
        for (size_t offset = 0; offset < total; offset += chunkMax) {
            const size_t len = min(chunkMax, total - offset);
            statusChar_->setValue(
                reinterpret_cast<uint8_t*>(const_cast<char*>(payload.c_str() + offset)), len);
            statusChar_->notify();
            delay(8);
        }
    }

    // BLEServerCallbacks
    void onConnect(BLEServer* server) override {
        (void)server;
        connected_ = true;
        advertisingActive_ = false;
        restartAdvertisingAtMs_ = 0;
        portENTER_CRITICAL(&mux_);
        rxAccum_.clear();
        portEXIT_CRITICAL(&mux_);
    }

    void onDisconnect(BLEServer* server) override {
        (void)server;
        connected_ = false;
        portENTER_CRITICAL(&mux_);
        rxAccum_.clear();
        portEXIT_CRITICAL(&mux_);
        // Schedule advertising restart in loop() to avoid re-entrancy inside BT task.
        restartAdvertisingAtMs_ = millis() + 250;
    }

    // BLECharacteristicCallbacks
    void onWrite(BLECharacteristic* characteristic) override {
        std::string value = characteristic->getValue();
        if (value.empty()) return;

        portENTER_CRITICAL(&mux_);
        for (size_t i = 0; i < value.size(); ++i) {
            const char c = value[i];
            if (c == '\r') continue;
            if (c == '\n') {
                flushAccumLocked();
            } else {
                if (rxAccum_.length() < kMaxLineBytes) {
                    rxAccum_ += c;
                } else {
                    // Overflow guard: drop corrupted oversized frame.
                    rxAccum_.clear();
                }
            }
        }
        // Also support single-packet JSON writes without trailing newline.
        if (rxAccum_.length() >= 2 && rxAccum_[0] == '{' &&
            rxAccum_[rxAccum_.length() - 1] == '}') {
            flushAccumLocked();
        }
        portEXIT_CRITICAL(&mux_);
    }

private:
    BLEServer* server_ = nullptr;
    BLECharacteristic* cmdChar_ = nullptr;
    BLECharacteristic* statusChar_ = nullptr;

    volatile bool connected_ = false;
    volatile bool advertisingActive_ = false;
    volatile unsigned long restartAdvertisingAtMs_ = 0;

    portMUX_TYPE mux_ = portMUX_INITIALIZER_UNLOCKED;
    String rxAccum_;
    String queue_[kQueueCapacity];
    size_t queueHead_ = 0;
    size_t queueTail_ = 0;
    size_t queueCount_ = 0;

    void flushAccumLocked() {
        rxAccum_.trim();
        if (rxAccum_.isEmpty()) return;
        if (queueCount_ < kQueueCapacity) {
            queue_[queueTail_] = rxAccum_;
            queueTail_ = (queueTail_ + 1) % kQueueCapacity;
            queueCount_ += 1;
        }
        rxAccum_.clear();
    }
};

}  // namespace kairos
