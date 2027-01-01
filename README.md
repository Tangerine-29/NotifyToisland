# NotifyToisland

<p align="center">
  <img src="docs/AppIcon.png?v=2" width="144" alt="NotifyToisland icon">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/license-GPL--3.0-blue" alt="License: GPL-3.0">
  <img src="https://img.shields.io/badge/iOS-27.0%20–%2027.2.1-lightgrey" alt="iOS 27.0 – 27.2.1">
  <img src="https://img.shields.io/badge/device-iPhone%20Air%20(iPhone18,4)-orange" alt="iPhone Air (iPhone18,4)">
</p>

<p align="center"><b>English</b> · <a href="#中文">中文</a></p>

---

## English

NotifyToisland shows iOS notifications in the Dynamic Island on iOS 27. It embeds the
[jinsb](https://github.com/34306/jinsb) injection engine and the
[Terminus](https://github.com/Revealer-team/Terminus) ANE kernel read/write primitive.
After you tap **START**, the app injects its tweak into SpringBoard, takes notification
requests out of `NCNotificationAlertQueue`, and presents them through a
`SBActivityProvidedContentElement` registered with the SystemAperture controller.

### Features

- **Three island profiles** — 迷你 Mini, 标准 Standard and 大号 Large — each with its own
  width, height, edge and font sizes. 现在 sits left of the hardware cutout and the app
  name right of it; the content lines are laid out inside.
- **Tap routing** — a tap on the island invalidates the element immediately and runs the
  original notification's `defaultAction` through `NCNotificationDispatcher`. A tap on a
  preview opens the app.
- **Notification sound** — the original tone is read from
  `NCNotificationSound.alertConfiguration.toneIdentifier`, resolved through
  `TLToneManager` and played locally with `AudioServices`. Apps without a notification
  sound stay silent.
- **Auto respring** — if every SpringBoard Mach service the injection may borrow is
  already in use, the app shows the WebKit *NeoSpring* page (from jinsb) to restart
  SpringBoard; the next START then succeeds.

### Requirements

- iOS 27.0 – 27.2.1, arm64e (tested on iPhone Air `iPhone18,4`, iOS 27.0.1 `24A446`);
  other models and builds need their own Terminus offsets.
- Xcode 26 or newer, iOS 27 SDK.

### Build

Open `NotifyToislandApp.xcodeproj` in Xcode and set your own team, or build from the
command line:

```sh
xcodebuild -project NotifyToislandApp.xcodeproj -scheme NotifyToislandApp \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  DEVELOPMENT_TEAM=<YOUR_TEAM_ID> CODE_SIGN_STYLE=Automatic \
  ARCHS=arm64e ONLY_ACTIVE_ARCH=NO -allowProvisioningUpdates build
```

The project contains no signing identity or team id; provide your own.

### Layout

- `App/` — app UI (home / settings / about)
- `Engine/` — injection, bridge, hooks and the Dynamic Island tweak
- `terminus/` — Terminus kernel read/write sources and ANE model resources
- `project.yml` — XcodeGen project description
- `docs/AppIcon.png` — app icon used by this README

---

## 中文

NotifyToisland 在 iOS 27 上把系统通知显示到灵动岛里。它内置
[jinsb](https://github.com/34306/jinsb) 的注入引擎和
[Terminus](https://github.com/Revealer-team/Terminus) 的 ANE 内核读写原语：点 **START**
后，App 把 tweak 注入 SpringBoard，从 `NCNotificationAlertQueue` 里取出通知请求，通过注册到
SystemAperture 的 `SBActivityProvidedContentElement` 显示出来。

### 功能

- **三种灵动岛尺寸** —— 迷你 Mini、标准 Standard、大号 Large，各自有独立的宽、高、边距和
  字号。开孔左侧是「现在」、右侧是 App 名，正文排在岛内。
- **点击路由** —— 点灵动岛会立刻让元素失效，并通过 `NCNotificationDispatcher` 执行原始通知的
  `defaultAction`；点预览则打开本 App。
- **通知提示音** —— 从 `NCNotificationSound.alertConfiguration.toneIdentifier` 读原始音效，
  经 `TLToneManager` 找到文件后用 `AudioServices` 本地播放；App 本身没设通知声时保持静音。
- **自动注销** —— 当 jinsb 可借用的 SpringBoard Mach service 全被占用时，App 会显示
  WebKit 的 *NeoSpring* 页面（取自 jinsb）让 SpringBoard 重启，之后再次点 START 即可成功。

### 环境

- iOS 27.0 – 27.2.1、arm64e（在 iPhone Air `iPhone18,4`、iOS 27.0.1 `24A446` 上测过）；
  其它机型和版本需要各自的 Terminus offsets。
- Xcode 26 或更新版本、iOS 27 SDK。

### 构建

在 Xcode 里打开 `NotifyToislandApp.xcodeproj` 并设置自己的 team，或命令行构建：

```sh
xcodebuild -project NotifyToislandApp.xcodeproj -scheme NotifyToislandApp \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  DEVELOPMENT_TEAM=<YOUR_TEAM_ID> CODE_SIGN_STYLE=Automatic \
  ARCHS=arm64e ONLY_ACTIVE_ARCH=NO -allowProvisioningUpdates build
```

工程里不包含任何签名身份或 team id，请使用你自己的。

### 目录

- `App/` —— App 界面（首页 / 设置 / 关于）
- `Engine/` —— 注入、桥接、Hook 与灵动岛 tweak 逻辑
- `terminus/` —— Terminus 内核读写源码与 ANE 模型资源
- `project.yml` —— XcodeGen 工程描述
- `docs/AppIcon.png` —— README 使用的 App 图标

---

## Credits / 致谢

- [Terminus](https://github.com/Revealer-team/Terminus) by Revealer Team — the ANE kernel read/write primitive used by this project (KASLR slide recovery, per-device offsets, RemoteCall).
- [jinsb](https://github.com/34306/jinsb) by [34306](https://github.com/34306) — the injection engine (bridge, hooks, pump, dead-man switch) and the background keep-alive method this project references: a RunningBoard `RBSAssertion` with `RBSResistTerminationGrant` (resistance 40) and `RBSJetsamPriorityGrant` (band 90), the `RBSDomainAttribute` grants `com.apple.common/FinishTaskUninterruptable` / `com.apple.underlying/DefaultUnderlyingAppAssertion`, and the `BKSProcessAssertion` (flags `0xF`, reason 7) fallback. The NeoSpring respring page also comes from jinsb.
- [libgrabkernel2](https://github.com/alfiecg24/libgrabkernel2) by [Alfie CG](https://github.com/alfiecg24)
- [XPF](https://github.com/opa334/XPF) by opa334
- [darksword-kexploit-fun](https://github.com/wh1te4ever/darksword-kexploit-fun) by wh1te4ever
- [Dopamine](https://github.com/opa334/Dopamine) by opa334
- [libkrw](https://github.com/Siguza/libkrw) by Siguza
- [NeoSpring](https://github.com/rooootdev/neospring) by rooootdev / neonmodder123, GestaltX by huami1314, Ketamine by Nouvborne

中文：

- [Terminus](https://github.com/Revealer-team/Terminus)（Revealer Team）—— 本项目使用的 ANE 内核读写原语（KASLR slide 恢复、按机型 offsets、RemoteCall）。
- [jinsb](https://github.com/34306/jinsb)（[34306](https://github.com/34306)）—— 注入引擎（bridge、hook、pump、dead-man switch），以及本项目**参考的后台保活方式**：RunningBoard `RBSAssertion` + `RBSResistTerminationGrant`（resistance 40）+ `RBSJetsamPriorityGrant`（band 90），再试 `RBSDomainAttribute` 的 `com.apple.common/FinishTaskUninterruptable` / `com.apple.underlying/DefaultUnderlyingAppAssertion`，最后回退 `BKSProcessAssertion`（flags `0xF`、reason 7）。NeoSpring respring 页面同样来自 jinsb。

## License / 协议

NotifyToisland is licensed under the GNU General Public License 3.0 — see [LICENSE](LICENSE). Terminus and the other bundled third-party components remain under their own licenses (see `terminus/LICENSE-terminus.txt` and `terminus/third_party/`).

NotifyToisland 采用 GNU General Public License 3.0 协议，见 [LICENSE](LICENSE)。Terminus 及其它内置第三方组件仍遵守各自协议（见 `terminus/LICENSE-terminus.txt` 与 `terminus/third_party/`）。
