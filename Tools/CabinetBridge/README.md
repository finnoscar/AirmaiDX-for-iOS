# Airmai 有线手台转接器

这是自研转接器的原型。手台的原厂 USB 数据线插转接器的 USB Host 端，
转接器自己的 USB-C 数据端连到 iPhone。树莓派只处理输入和灯效，
AirmaiDX 和 HDD 都由 iPhone 运行。游玩时不需要电脑或网络连接。

| 手台 | 触控 | 外圈及开始 | 灯光 |
| --- | --- | --- | --- |
| HDX 02 `0CA3:0021` | 已移植 CDC 4/5 | 默认键盘映射 | 已移植 CDC 6/7 的 HDX RGB |
| ADX 键盘固件 `2E3C:5767/5768` | 已移植 CDC 0/1 | 默认键盘映射 | 待适配 |

键盘转接使用 Mac 版验收过的 W、E、D、C、X、Z、A、Q、Return。支持外圈和开始键
同时按下。其他 ADX 固件或机型需要先确认各自的接口和映射。读卡不属于此原型。

## 原型板

选带独立 USB Host 和 USB Device 端口的 Linux 板。树莓派 4/5 可用 USB-A
作 Host、原板 USB-C 作 USB Device，运行 64 位 Raspberry Pi OS。桥接程序
只用 Python 标准库，需要内核的 CDC ACM、USB MIDI gadget 和 ALSA Raw MIDI。
供电和 OTG 连接按树莓派的 [OTG 应用说明][pi] 处理。不要让 Duo 给树莓派与手台供电。
连接 DP 外屏时，Duo 端需要同时提供视频输出和数据口的扩展坞。原型板不传视频。

## 首次联调

1. 按 [树莓派 OTG 应用说明][pi] 将对应端口置为 peripheral 模式。
   确认 `/sys/class/udc` 有一个控制器。保留原来的网络配置，
   使用专用测试板时避免同时启用 USB 网络 gadget。
2. 将本目录复制到测试板。用获准用于该原型的 USB VID/PID 和唯一序列号创建 MIDI gadget。
   脚本在有另一个 gadget 占用控制器时会退出。

   ```sh
   sudo bash configure-gadget.sh start "$AIRMAI_USB_VID" "$AIRMAI_USB_PID" airmai-test-01
   sudo python3 bridge.py --list
   sudo python3 bridge.py
   ```

3. 接 HDX 或 ADX 到测试板，接 Duo 到转接器。用实签的 Personal Team Build 26
   启动已有 HDD。App 会找名为 `Airmai Cabinet` 的 USB MIDI 设备。
   应用协议见 [AirmaiDX 的移动端接入说明](../../Docs/Mobile-Controls-Integration.md#wired-cabinet-transport-for-iphone)。
4. 检查八键连按、两区长按、快速滑动、HDX 灯效。再带 DP 输出重做一轮，
   最后在游戏运行时分别拔手台线和连接 Duo 的线。验收触控无粘键，
   恢复连接时可重新接收状态，失去 Duo 连接时熄灯。
5. Ctrl-C 可结束原型进程。执行 `sudo bash configure-gadget.sh stop` 可移除
   此原型的 USB MIDI gadget。

开发机可运行 `python3 -m unittest discover -s Tools/CabinetBridge -v`。
测试包括模拟 USB 枚举、通过三个系统伪终端的双向收发，以及断线熄灯。
这些测试不替代真机认证。量产使用的 USB ID 与 SysEx ID 需在量产前确定。

[pi]: https://pip-assets.raspberrypi.com/categories/685-app-notes-guides-whitepapers/documents/RP-009276-WP-1-Using%20OTG%20mode%20on%20Raspberry%20Pi%20SBCs
