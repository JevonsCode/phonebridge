# PhoneBridge 的 iPhone 和 iPad 无线测试（实验功能）

本功能面向机主授权的 iPhone 和 iPad 真机测试。Mac 通过 Xcode 启动一个 UI 测试程序，再由设备通过 Wi-Fi 直连，或通过 Wi-Fi、移动数据访问加密中继。普通 iOS App 的无障碍接口无法提供任意跨应用操作。这个版本一次只接入一台 iOS 或 iPadOS 设备和一个指定 App，可以同时保留 Android 设备。

## 先选连接方式

| 目标 | 设备端的设置 | 条件 |
| --- | --- | --- |
| 同一 Wi-Fi，完全拔线 | 关闭中继 | Xcode 无线连接可用，设备能访问所选的 Mac 地址 |
| 测试数据走中继 | 开启「使用已配置的中继」 | 双端都能访问 WSS 服务。设备按系统路由选择网络，可能使用移动数据 |
| 只让测试数据走蜂窝网络 | 再开启「中继仅用移动数据」 | 设备有可用的移动数据套餐。此模式无法使用蜂窝网络时会失败，不回退到 Wi-Fi |

Xcode 负责启动和维持 UI 测试。中继只传送 PhoneBridge 指令和结果。若设备离开 Mac 所在网络，只有 4G 或 5G 而 Xcode 已无法访问它，就无法从 Mac 新启动一次测试，已有会话也可能中断。请保留 Xcode 无线连接。测试仍在运行时，遇到短暂断网会在 45 秒内尝试重新握手。恢复后要重新获取控制权、读取界面并核对上次操作结果。程序不会重发未确认的操作。

## 准备 Mac 和设备

1. 准备安装了完整 Xcode 的 Mac 和一台 iOS 17 或 iPadOS 17 及以上版本的设备。Xcode 需要支持该 iOS 版本。首次使用请先完成 Xcode 自身的安装和许可设置。
2. Xcode 27 搭配 iOS 或 iPadOS 27 及以上版本时，可在 Device Hub 选择 Pair Nearby Device，按提示无线配对。旧版首次配对时请用数据线连接并解锁设备，由机主确认信任。
3. 真机测试需要手机开启开发者模式。涉及重启、设备密码或设备管理策略的步骤由机主处理。
4. 使用已有 Apple Development 签名身份和匹配的描述文件。首次配置时，在自己的可写副本打开 `ios/PhoneBridge.xcodeproj`，选择 PhoneBridgeUITests 目标的 Signing & Capabilities，确认开发团队及签名可用。目标标识符使用 `dev.phonebridge.ios.Team$(DEVELOPMENT_TEAM).PhoneBridgeUITests`，Xcode 会为 UI 测试生成 Runner。不要把实名、签名材料、团队 ID 或设备号写回仓库。PhoneBridge 不代办注册或申请权限，不启用自动申请描述文件的命令行选项。
5. 要无线操作，先让设备和 Mac 加入允许互访、支持 IPv6 的同一 Wi-Fi，拔线后在 Xcode 确认设备可用，再发起新的会话。仅在手机上确认信任不等于已完成 Xcode 配对。

## 连接与操作

1. 在 Mac 的 PhoneBridge 连接页找到 **iPhone / iPad**，点击 **查找设备**。设备名称后的短码由本机生成。USB 或 Wi-Fi 标签反映 Xcode 的连接方式。
2. 选择已配对的真机，填写 10 位 Apple Team ID，以及要测试的 App 的 Bundle ID。请全屏打开目标 App，iPad 上请退出分屏和多窗口模式，避免停在登录、付款或隐私页面。
3. 先点 **只读连接**。手机如弹出本地网络提示，由机主决定是否允许。等设备列表显示已连接，在 AI 侧先调用 `phone_list_devices`，选择能力列表中含 `ios` 的设备，再调用 `phone_acquire_control` 和 `phone_state`。确认返回的 `packageName` 与指定 App 一致。
4. 需要手势时先停止只读会话，打开 **允许本次操作** 并重新连接。新会话要重新获取控制权，复用当前任务的 `taskHandle`。观察界面后再操作，操作后重新读取。工作结束调用 `phone_release_control`，点击 Mac 上的 **停止**。
5. 设备被暂停、断线后无法恢复、关闭桌面后台程序或会话到期都会结束连接。单次会话最长 1 小时，重连不会延长时限。任务控制权空闲 60 秒到期。保留在菜单栏的桌面应用仍在运行。操作超时后先看手机实况，不自动重发。

## 操作边界

| 能力 | 当前支持范围 |
| --- | --- |
| 界面与截图 | 只读取指定的前台 App。截图缩放到最长边 1280 像素，界面坐标以 iOS 点为单位。界面树可能截断。 |
| 点击和长按 | 支持控件、坐标和带有当前截图 ID 的图片点击。界面变化或切换任务后需重新观察。 |
| 滑动 | 支持起点、终点和近似滑动时长。 |
| 输入 | 仅支持可点击、非密码、尚未填写的文本框。避免覆盖已有内容。 |
| 启动应用 | 只允许激活本次指定的 Bundle ID。切到其他 App 后无法读取或操作它。 |
| 暂不提供 | 系统全局操作、剪贴板、文件传输、任意跨 App 控制、锁屏操作、常驻后台控制。 |

键盘或输入建议栏弹出后，输入和界面回读会核对原输入框所在的窗口。如截图、点击或滑动提示多窗口遮挡，请先在设备上收起键盘，再重新读取界面。

XCTest 会记录测试活动。请使用测试数据，避免输入敏感信息。遇到可识别的密码框、系统弹窗或目标应用失去前台时会拒绝操作。自绘界面、系统浮层及受保护页面仍需人工判断。

## 网络与排障

- 直连模式仅在所选 Mac 局域网地址临时监听一个动态端口。手机主动发起连接，使用会话密钥双向认证和 AES-GCM 加密。Hub 凭证留在 Mac。手机不开放远程控制端口。
- 已配置中继时可以选择 **使用已配置的中继**。iOS 和 iPadOS 共用一个独立于 Android 的 Room ID，服务端需已允许该房间。两端都要能访问中继并信任其 HTTPS 证书，详见[中继部署指南](relay.md)。中继承载 PhoneBridge 数据，Xcode 配对和测试启动仍依赖苹果的设备连接。
- 找不到真机时先检查 Xcode 能否识别设备。签名失败时核对开发团队、签名证书、Runner 的描述文件和设备资格。启动超时请检查手机解锁、本地网络权限、防火墙及 Wi-Fi 客户端隔离。不要关闭证书验证。
- 若当前网络限制互访，请按现有网络授权使用允许的测试网络。手机能加入 Wi-Fi 只能说明无线认证成功。

## 开发验证

在仓库根目录运行以下命令。最后一条只构建未签名的真机测试目标，不会安装到手机。

```sh
(cd bridge && npm ci && npm run build && npm test)
node --test desktop/test/*.test.mjs
(cd desktop_app && flutter analyze && flutter test)
xcodebuild -project ios/PhoneBridge.xcodeproj -scheme PhoneBridgeUITests \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build-for-testing
```

在已安装模拟器运行时的 Mac 上，完成 bridge 构建后可运行 `node ios/Tests/simulator.mjs iPhone` 或 `node ios/Tests/simulator.mjs iPad`。脚本只创建临时模拟器，安装独立测试 App，验证界面读取、截图、点击计数、滑动、输入和应用隔离，结束后删除临时模拟器。此测试使用本机回环地址。

真机验收应在拔线后重新开始会话，用空白测试页面依次检查状态、截图、点击、滑动和输入，再切换应用确认访问被拒绝，最后检查停止后旧句柄失效。桌面回环测试使用测试夹具验证协议，不能代替真机验收。

可参考 Apple 的[设备配对说明](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub/)、[开发设备签名说明](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices)和 [XCUIAutomation](https://developer.apple.com/documentation/xcuiautomation)。
