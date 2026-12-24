# 安卓文件传输（预览）

## 从电脑发送到安卓手机

两端更新后，在 PhoneBridge 中用局域网或加密中继完成配对，选中接收手机。支持任意类型的非空普通文件，每次一个，最大 1 GiB。目录请先压缩。图片按原文件发送，不缩小尺寸或重新编码。

1. Mac「连接」页点「选择文件」，选择一张图片或一个文件。
2. 手机默认自动接收可信电脑的文件，首页显示接收进度。可在手机关闭「自动接收可信电脑的文件」，关闭后点「接收」。
3. 点「分享」，在系统分享面板选择微信、WhatsApp 或其他支持该文件类型的已安装应用，再选择接收人。

AI 也可使用 `phone_send_file`，参数为用户指定文件的绝对路径，例如 `{"path":"/Users/example/Pictures/photo.png"}`。手机沿用保存的自动接收设置；该工具不选择联系人、不代发消息。`transfer.state` 为 `pending`/`receiving` 时仍在排队或接收，只有 `received` 才证明手机已确认接收；`phoneState` 和 `autoReceiveEnabled` 补充手机处理状态与自动接收设置。更新后需让已打开的 AI 客户端重新连接 MCP，才能发现新工具。

`autoReceiveEnabled=true` 时，AI 应自行用 `phone_list_devices` 检查同一手机、同一 `transfer.id` 的状态，等到 `received` 再做依赖该文件的后续操作，不向机主请求逐次接收确认。排队或接收中不代表失败，不重复发送。关闭自动接收时，如实返回待接收状态与开关已关闭的信息。

## 进度、取消与续传

- 新版配对设备在 phone_list_devices 中声明 file_stream_v2。手机接受后按批拉取，手机端显示已写入的进度。电脑端 transfer.transferred 在 uploading 时是已准备的字节数，receiving 时是手机下一批请求的起点。saving 表示校验完成、正在保存。只有 received 是接收回执。
- 在电脑或手机上点「取消传输」。AI 可向 phone_cancel_file 提供同一设备的 deviceId 和 transferId（取自 transfer.id）。进入保存阶段后无法取消，已保存的文件不会被远程删除。
- 已开始接收的文件遇到网络中断后，状态变为 interrupted。保持两端程序运行，10 分钟内使用原配对和原连接方式重连，手机会从已有进度继续，不用重新选择文件。续传只延续这一份已接受的文件。取消、过期、解除配对、应用进程退出后不能续传。未收到回执时先核对手机，避免重复发送。
- 电脑临时保留所选文件的一份副本，手机会暂存未完成文件。建议手机至少预留两倍文件大小的可用空间。待接收和中断的有效期为 10 分钟，收到下一批请求后刷新。手机收件箱累计上限为 4 GiB，满后可移除已有文件。
- 手机重新计算完整 SHA-256 后才保存。系统支持的图片和视频按相册设置写入 Pictures/PhoneBridge 或 Movies/PhoneBridge，其他文件保存在 Download/PhoneBridge。回执的 location 为 gallery 或 downloads。文件不会自动打开、执行或分享。
- 中继沿用配对加密通道，不生成公开下载链接。局域网沿用原配对的传输设置，明文 WS 仅适用于可信网络。旧版局域网走原认证下载接口，最大 50 MiB，不支持续传。旧版中继需要更新两端。

手机「设置」底部的「操作日志」按时间倒序显示当前电脑最近 100 条操作，以及本机最近 100 条文件事件；离线仍能查看本机文件事件。文件事件注明来源电脑。日志不保存输入文字、截图、文件内容或配对密钥。

## 开发回归

文件分享和 APK 更新必须使用不同的 Provider 组件类。仅仅为同一个 `FileProvider` 类配置两个 authority，并不能保证 Android 创建两个独立组件；生成 URI 成功也不能证明系统能读取它。

`FileProviderManifestTest` 检查组件声明。`FileProviderInstrumentation` 则通过真正的 `ContentResolver` 验证两个 authority 的 MIME、分享 ClipData、文件字节以及目录隔离。它只接受显式确认的 Android 模拟器，在唯一的临时子目录中创建文件，结束时清理这些文件；不应用于个人手机。

在新建的隔离模拟器 `emulator-5580` 上，从 `mobile` 目录执行（已配置 Flutter、Android SDK 和 JDK）：

```sh
flutter build apk --debug --target-platform android-arm64
cd android
./gradlew :app:testDebugUnitTest :app:assembleDebugAndroidTest -PphonebridgeTestRunner=dev.phonebridge.phonebridge.FileProviderInstrumentation
cd ..
adb -s emulator-5580 install -r build/app/outputs/flutter-apk/app-debug.apk
adb -s emulator-5580 install -r build/app/outputs/apk/androidTest/debug/app-debug-androidTest.apk
adb -s emulator-5580 shell am instrument -w -e verifyFileProviders isolated-emulator dev.phonebridge.phonebridge.test/dev.phonebridge.phonebridge.FileProviderInstrumentation
```

成功结果必须包含 `fileProviders=passed`、`authoritiesVerified=2` 和 `INSTRUMENTATION_CODE: -1`；不能仅依赖 adb 的进程退出码。测试 APK 不进入生产包。未指定 Gradle 属性时，仍使用仓库原有的测试 runner。

界面验收还需覆盖：Mac 选择文件、手机默认自动接收、关闭自动接收后的手动接收、两端 SHA-256 一致、系统分享预览、在线及离线日志。只打开分享面板，不把测试消息发送给联系人。日志回归包含时间戳的小数精度和 UTC 偏移，按实际时间排序。

参见[使用中继传输文件和选择测试图](relay.md#通过中继向安卓手机发送文件)。
