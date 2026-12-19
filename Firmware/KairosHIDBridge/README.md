# Kairos ESP32-S3 USB-HID + BLE 硬件桥接固件

让 **Kairos iOS App** 通过低功耗蓝牙（`Kairos-HID`）驱动插在 iPhone Type-C 口上的 **ESP32-S3 原生 USB-HID 鼠键**，实现**零「Automation Running」黑屏弹窗**的真机触控、拖拽、滚动与键盘输入。

## 1. 买什么（约 ¥35–¥50）

| 配件 | 推荐型号 | 说明 |
| --- | --- | --- |
| 主控板（首选） | **Seeed Studio XIAO ESP32S3** | 拇指大小、原生 USB-OTG、内置充电/稳压与橙色 LED（GPIO21） |
| 主控板（备选） | **ESP32-S3 SuperMini** | 兼容 `esp32s3_supermini` 编译目标 |
| 转接头 | **迷你 Type-C 公对公短转接头**（直头或 180° U 型） | 支持 USB 2.0 数据传输（**不要买纯充电头**），直插 iPhone Type-C 口 |

## 2. 怎么刷（一条命令）

先用数据线将 ESP32-S3 接到 Mac（若初次烧录或已刷入纯 HID 固件看不到串口，**按住 `BOOT` 键再插入 USB** 进入下载模式）：

```bash
# Seeed XIAO ESP32S3（默认）
./Scripts/flash-esp32-s3.sh --board xiao

# ESP32-S3 SuperMini
./Scripts/flash-esp32-s3.sh --board supermini

# 仅本地编译验证（不烧录）
./Scripts/flash-esp32-s3.sh --board xiao --build-only
```

> 提示：固件启用了 `ARDUINO_USB_MODE=0` 和 `ARDUINO_USB_CDC_ON_BOOT=0`，所以烧录完成重启后它会枚举为纯 **USB HID 鼠标 + 键盘**（不再占串口）。后续如果要重新刷机，只需按住板子上的 `BOOT` 键再插 Mac 即可重新出现下载串口。

## 3. iPhone AssistiveTouch 三步设置（仅需一次）

将刷好固件的 ESP32-S3 通过 Type-C 公对公转接头插入 iPhone 后：

1. **开启辅助触控**：打开 `设置 → 辅助功能 → 触控 → 辅助触控`，开启 **辅助触控**（建议关闭「始终显示菜单」减少遮挡，或将不透明度调低）。
2. **调稳指针追踪速度**：在 `设置 → 辅助功能 → 触控 → 辅助触控` 下方，将 **追踪灵敏度** 调到中间档（约 50%），并开启「使用鼠标键 / 执行触控手势」（保持默认开启）。
3. **在 Kairos 抽屉切换硬件桥**：打开 Kairos → 左上角抽屉 →「这台 iPhone」→ 控制引擎切到 **ESP32-S3 硬件桥（零黑屏）** → 点击 **扫描重连** → 状态变绿后点击 **一键测回桌面**（发送 `Cmd+H`），再按需微调外屏 / 展开内屏灵敏度。

## 4. BLE GATT 协议与指令集

- **广播名**：`Kairos-HID`
- **Service UUID**：`8A4F0001-3B6C-4D2E-9F1A-7C8E5D3B2A10`
- **Command Characteristic**（Write / Write Without Response）：`8A4F0002-3B6C-4D2E-9F1A-7C8E5D3B2A10`
- **Status Characteristic**（Read / Notify）：`8A4F0003-3B6C-4D2E-9F1A-7C8E5D3B2A10`
- **指令集**（JSON 行协议）：
  - `ping` / `home`（`Cmd+H`）/ `rehome`（强归零至 `(0,0)`）
  - `tap(x,y)` / `doubleTap(x,y)` / `longPress(x,y,ms)` / `drag(x1,y1,x2,y2,ms)` / `scroll(x,y,dx,dy)`
  - `typeAscii(text)` / `paste`（`Cmd+V`，配合 iOS 剪贴板输入中文与 Emoji）/ `key(name,mods)`
  - `setCalibration(scaleX,scaleY,maxStep,stepDelayMs,screenW,screenH)`
- **LED 指示灯**：
  - 300ms 闪烁：正在广播等待连接
  - 常亮：已连接 `Kairos-HID`
  - 瞬闪：正在执行指令
