<p align="center"><img src="Reloc/Resources/Assets.xcassets/AppIcon.appiconset/Orbit.png" width="104" alt="向标图标"></p>

# 向标 · Waymark

在 iPhone 上选点、模拟路线、核对系统返回的位置。适用于在自己的设备上测试依赖定位的应用。

**1.0.13 实验版** · SwiftUI + Rust · [构建与安装](#构建与安装) · [连接排查](#连接排查) · [许可证](LICENSE)

向标基于 [Reloc](https://github.com/Reukix/Reloc) 独立开发。沿用 v1.0.7 的地图和 v1.0.2 的本机配对思路，通过开发者服务 DVT LocationSimulation 发送经纬度。iOS 可以将结果标为软件模拟，其他应用可能识别或忽略它。开发者服务不提供真实外设的海拔和航向。

> **兼容性**　工程最低部署版本为 iOS 17。当前开发目标是 iOS 27.4 Beta，尚未完成该版本真机全流程验证。系统升级、开发者镜像不匹配、VPN 重连都可能中断模拟。请勿在导航、紧急求助或其他依赖真实位置的场景中使用。

## 构建与安装

公开仓库提供源码。构建脚本会从你自己的 Xcode 读取开发者镜像，生成供本机签名的 IPA。仓库不包含 Apple 镜像、签名证书或配对记录。

1. 在 Mac 上安装完整 Xcode（本项目使用 Xcode 27 Beta）、Rust stable、Python 3，选择正确的 Xcode 开发者目录。确认本机存在 `/Library/Developer/DeveloperDiskImages/iOS_DDI/Restore/BuildManifest.plist`。
2. 在终端执行以下命令。保留工程名 Reloc，脚本会依次编译 Rust、构建 iOS Release 并打包。

```sh
git clone https://github.com/titi14gj/Waymark.git
cd Waymark
rustup target add aarch64-apple-ios
./build-dvt.sh
```

3. 将生成的 `Waymark.ipa` 存到 iPhone「文件」，在已配置的 SideStore 中打开 My Apps → ＋，选择 IPA 签名安装。签名有效期和续签由所用签名工具管理。
4. 从 Reloc DVT 升级时先导出收藏备份，再用相同签名账号覆盖安装。应用标识仍为 `dev.reloc.dvt`。原版 Reloc 使用不同标识，需单独导入备份。

## 第一次使用

1. 打开 iPhone 开发者模式，按提示授予本地网络和定位权限。通过支持本地回环的工具（例如 Anywhere 的反射功能）保持 `10.7.0.1` 可达。
2. 在「连接」页发起本机配对，按浮窗指引进入系统开发者模式页面。系统可能显示「与 Reloc 配对」。只确认自己刚发起的请求。已有有效配对可跳过。
3. 点击「测试定位服务（不改位置）」。如果缺少镜像，可开启「自动挂载开发者镜像」并联网重试。系统或镜像不兼容时仍可能需要 Mac 和 Xcode。
4. 在「地图」选点并点「开始」，到「实测」核对系统返回的坐标。测试结束点「停止」，检查实际位置是否恢复。

点地图书签可管理收藏和路线，也可导入 GPX。在「快捷指令」中搜索「向标」或 Waymark。旧链接继续使用 `relocdvt://start?lat=31.23&lon=121.47` 和 `relocdvt://stop`，打开前请核对坐标和来源。

## 连接排查

| 现象 | 建议 |
| --- | --- |
| 已配对，蜂窝网络无法启动 | 先在蜂窝网络测试服务。如果失败，可在 Wi-Fi 下打开「蜂窝待命」并测试，再保持 VPN 连接切换到蜂窝复测。待命仅在当前进程内有效。 |
| 周围没有 Wi-Fi | 展开「无 Wi-Fi 建连」并按提示操作。飞行模式会中断通话和数据，确认可中断后再尝试。无论成败都要关闭飞行模式，恢复联网后重新测试。纯蜂窝冷启动可能仍失败。 |
| 开始后坐标未变化 | 到「实测」查看回传位置。应用会尝试刷新位置监听和重发指令，期间可能短暂返回真实位置。若仍未生效，请记录出错阶段和系统版本。 |
| 后台或重启后连接丢失 | 回到前台检查回环和镜像，再测试定位服务。不要依赖持续后台运行。 |

## 隐私与反馈

配对身份保存在本机钥匙串。可选的镜像自动挂载默认关闭，启用后可能向 Apple 提交签名所需的设备参数。地点搜索、逆地理编码和海拔查询可能向 Nominatim、BigDataCloud、Open-Meteo 或 OpenTopoData 发送查询内容或坐标。

提交 Issue 请注明 iOS 版本、网络类型、出错阶段和复现步骤。请先遮挡地址、坐标、设备标识、配对码和账号，切勿上传配对文件或私钥。

## 来源与许可

本项目按 [AGPL-3.0](LICENSE) 发布。2026-12-18 的派生版本调整了连接与定位实现、开发者镜像处理、界面、名称和图标。感谢 [Reloc](https://github.com/Reukix/Reloc)、[Waypoint](https://github.com/ToastyMicrowave/waypoint/tree/238b62034d4e3b54adc612c261eb5d835e30e503)（[MIT](WAYPOINT-LICENSE)）和 [idevice](Rust/idevice/README.md)（[MIT](Rust/idevice/LICENSE.txt)）。随附的 idevice 0.1.68 调整了 TSS 请求的 HTTPS 和重定向处理。
