# Nikon Monitor for iOS

**把 iPhone 变成尼康相机的外接监视器。**

一根 USB-C 数据线连上相机，iPhone 就是一块高亮度的监看屏：实时取景、波形图、直方图、峰值对焦、斑马纹、伪色、LUT 监看，以及快门 / 光圈 / ISO / 白平衡等参数的直接控制——全部横屏全屏，按专业电影监视器的操作逻辑排布。

[![GitHub release](https://img.shields.io/github/v/release/Fontaine-superstar/nikon-monitor-ios?label=release)](https://github.com/Fontaine-superstar/nikon-monitor-ios/releases/latest)
![iOS 16+](https://img.shields.io/badge/iOS-16%2B-black)
![SwiftUI + Metal](https://img.shields.io/badge/SwiftUI%20%2B%20Metal-black)

![Nikon Monitor 主界面](docs/screenshots/main.jpg)

> 以上截图均为本 App 在 iOS 模拟器中的实际界面，使用内置示例静帧展示完整 HUD，**未连接相机**；真机监看画面来自相机 USB 实时取景。

## 界面截图

| 直方图（点按放大） | 波形图（点按放大） |
| :---: | :---: |
| ![直方图](docs/screenshots/histogram.jpg) | ![波形图](docs/screenshots/waveform.jpg) |

| LUT 监看 | 媒体浏览 |
| :---: | :---: |
| ![LUT 面板](docs/screenshots/lut.jpg) | ![媒体浏览](docs/screenshots/media.jpg) |

---

## 功能一览

### 实时监看
- **高帧率实时画面**：USB 有线直连，帧率上限 60 fps，实际帧率取决于机身与数据线。
- **波形图**：点按可放大，展开为 R / G / B 三通道加色点云。
- **直方图**：RGB 三通道叠加显示，点按可放大。
- **峰值对焦**：高对比边缘高亮，快速判断是否合焦。
- **斑马纹**：过曝区域斜纹提示，阈值可调。
- **伪色**：按亮度分段着色，一眼看清明暗分布。
- **构图辅助**：三分 / 四分网格、水平仪、中心十字线、中心点，按需开关。
- **画幅参考**：1:1、2.76:1、2.39:1、2.35:1、1.85:1、4:3、9:16 等 11 种常用画幅的取景参考线。

### LUT 监看
- **46 款内置 3D LUT**：43 款风格 LUT（人像 / 胶片 / 风景 / 电影 / 黑白）加 3 款 Log 还原（N-Log / Log3G10 / S-Log3），可按类别筛选。
- **导入自己的 `.cube`**：支持 2–65 点的 3D LUT。
- **强度可调**：0–100%，实时预览。
- **原画对比**：拖动分界线，左右对比调色前后。
- **存帧**：把带 LUT 效果的当前画面存入系统相册。

### 参数控制
- **曝光三要素**：快门速度、光圈、ISO 均可在手机上直接拨轮调节；ISO 支持「自动」并同步机身设置。
- **白平衡**：预设、色温（K 值）、色调偏移网格，调整后自动应用。
- **曝光补偿 / 优化校准（Picture Control）**：点按即进，拨轮选择。
- **对焦**：对焦模式（AF-A / AF-C / AF-S / MF）、对焦区域（单点 / 宽区域 / 自动区域等），点按画面即可在该位置对焦。
- **释放模式（连拍）**：单张、低速连拍、高速连拍、高速连拍+、C15、C30、更高 C 档、自拍；低速连拍可额外设置速度。**照片快门始终只拍一张 RAW，不跟随机身连拍模式。**
- **防抖（VR）**：直接切换。
- **闪光灯**：按机身描述符返回的完整模式列表选择（关闭 / 防红眼 / 补充闪光 / 慢速同步 / 后帘同步等）。

### 拍摄与录制
- **照片快门（RAW → JPEG）**：点按一次拍一张 RAW，完整下载后用 Apple Core Image 原生解码，套用当前 LUT 导出 JPEG 并保存到系统相册；保留 RAW 原件，并把相机原始 EXIF（曝光、镜头、序列号等）写入成片。没有长按连拍，也不拿取景帧充当照片。
- **录像控制**：在手机上开始 / 停止录制。
- **录制计时**：与机身录像状态同步。
- **照片 / 视频模式自动跟随**：机身拨杆切到哪里，界面就切到哪里，无需手动选择。

### 信息显示
- **顶部参数栏**：快门 · 光圈 · ISO · 白平衡 · 优化校准 · 焦段 · 当前模式（P / A / S / M）。
- **底部信息块**：波形图、直方图、视频 / 照片格式、预计剩余录制时间或剩余可拍张数（含存储卡剩余空间）、麦克风电平。
- **HUD 独立开关**：辅助监看内可分别关掉每个 HUD 模块。
- **一键隐藏**：再次点按「画面」页签，隐藏全部信息，只留纯净画面。

### 其他
- **媒体浏览**：浏览存储卡中的照片与视频；JPEG / HEIC 全屏预览，NEF / NRW 显示内嵌 JPEG 预览；支持系统共享与一键保存到相册。
- **应用内诊断日志**：记录连接、协议、帧率等运行信息，便于排查问题。
- **陀螺仪记录**：设置中开启后，按相机开始 / 停止录像写入 GCSV 1.3 文件（约 100 Hz，含前后各 2 秒）。
- **自动连接**：插上数据线、授权一次相机访问权限后，之后每次连接自动开始监看。

---

## 安装

### 系统要求
- iPhone，iOS 16 或更高版本
- 支持有线 USB 连接的尼康相机（目前以 Z52 为主要测试机型）

### 下载

前往 [Releases](https://github.com/Fontaine-superstar/nikon-monitor-ios/releases/latest) 页面下载最新版本的 `Nikon monitor <version>.ipa`（GitHub 会把文件名中的空格显示为点）。

### 安装到 iPhone

发布的 `.ipa` **未经签名**，无法直接安装，需要自行签名。常见方式：

1. **爱思助手自签**：免费开发者证书自签，7 天需续签；推荐个人使用。
2. **TrollStore**：永久签名，需系统版本支持。
3. **自行编译**：克隆本仓库，用 Xcode 打开工程，选择自己的 Apple ID 作为 Team，直接运行到真机。
4. **自购企业签签名**：购买企业证书签名安装，无需定期续签；企业证书存在失效风险，需自行权衡。

> 首次打开若提示「不受信任的开发者」，请到 **设置 → 通用 → VPN 与设备管理** 中信任对应证书。

---

## 使用方法

### 1. 准备相机
1. 用支持数据传输的 USB-C 数据线连接相机与 iPhone。
2. 相机菜单 → **USB** → 设为 **MTP/PTP**。
3. 建议关闭相机的「USB 供电」，并确保相机电池充足。
4. 插入存储卡，展开镜头，退出机身菜单。

### 2. 连接
1. 打开 App，系统弹出「允许访问相机」时点 **允许**（仅首次）。
2. App 会自动检测相机、建立连接并开始监看，无需手动操作。

### 3. 界面分区
- **左侧**：四个页签——画面 / 连拍 / 媒体 / 设置。
- **顶部**：点按任意参数打开拨轮调节。
- **右侧**：监看工具与快门键。照片模式下点按为单张 RAW → 当前 LUT → JPEG → 相册；视频模式下为开始 / 停止录像。
- **底部**：点按波形图或直方图可放大查看。

### 4. 小技巧
- **点按画面**：在该位置对焦。
- **再次点按「画面」**：隐藏 / 恢复全部 HUD，只留纯净画面。
- **LUT 面板**：开启「原画对比」后，拖动画面中的金色分界线对比效果。

---

## 特点

- **有线直连，稳定低延迟**：不走 Wi-Fi，不受网络环境影响，即插即用。
- **专业监视器的操作逻辑**：参数、工具、快门分区排布，盲操作也能找到。
- **全 Metal 渲染**：LUT、斑马纹、峰值、伪色全部在 GPU 上实时计算。
- **机身状态实时同步**：模式、参数、录像状态均跟随机身，手机与相机始终一致。
- **完整的监看工具链**：波形、直方图、峰值、斑马纹、伪色、构图辅助一应俱全。

---

## 已知限制

- 目前以 **尼康 Z52** 为主要测试机型，其他尼康机型（Z5 / Z6 / Z7 / Z50 / Zfc / Zf 等）理论上可用但未充分验证。
- 相机音频电平与虚拟水平仪取自相机 LiveView 回传的显示信息头（不调用 iPhone 麦克风或运动传感器）。固件在显示头中不报告这两项时，界面显示“未报告”，不会用手机数据替代。
- 60 fps 为上限，实际帧率取决于机身与数据线；部分机身在连拍或录像时可能降低取景帧率。
- NEF / NRW 媒体预览是文件内嵌的 JPEG，不是完整 RAW 解码；照片快门成片的解码依赖 iPhone 对相应机身 RAW 格式的原生支持。
- 未经签名的 ipa 需自行签名安装，详见上文。
- 视频模式连接、USB RAW 下载、参数写回等相机控制路径已做协议级离线测试，但**未在全部真机 / 固件组合上验证**。

---

## 常见问题

**连接不上相机的处理**
- 确认数据线支持数据传输（部分线缆只能充电）。
- 确认相机 USB 模式已设为 MTP/PTP。
- 重新插拔数据线，或彻底退出 App 后重开。
- 若曾拒绝过相机权限，请到 iPhone **设置 → 隐私与安全性 → 相机** 中开启。

**画面卡顿或帧率低的处理**
- 更换质量更好的数据线。
- 在 App 的诊断日志中查看「预览: … fps · 取帧往返 … ms」一行，往返耗时越低帧率越高。

**录像时断线的处理**
- 请先在机身上停止录像，再重新连接。

**LUT 效果与预期不符的处理**
- 建议将机身优化校准设为「平面（Flat）」后再套用 LUT，色彩更准确。

---

## 参考与来源

本项目的部分逻辑参考了开源项目 [zhangyule0/z30monitor](https://github.com/zhangyule0/z30monitor)（Android 版），部分代码引用了开源项目 [OpenZCine](https://github.com/erik-sutton95/OpenZCine)（含其 OpenCine 核心库），包括：示波器采样（波形图 / 直方图的密度采样与显示）、峰值对焦检测、伪色分带、白平衡微调编码、连拍检测流程等。在此向两个项目的作者致谢。

- z30monitor：https://github.com/zhangyule0/z30monitor
- OpenZCine：https://github.com/erik-sutton95/OpenZCine

其余代码为本项目的 Swift 实现。

---

内置的 46 款 3D LUT 中包含以下开源与社区创作资产，完整来源与授权见 [`Z30Monitor/Resources/LUTs/`](Z30Monitor/Resources/LUTs/) 目录内的三份 `NOTICE` 文件：

- **富士 X-Trans III 胶片模拟 LUT**（Classic Chrome / PRO Neg. Hi / Velvia / PROVIA / ACROS / ACROS+R）及其他胶片模拟：来自 [YahiaAngelo/Film-Luts](https://github.com/YahiaAngelo/Film-Luts)，底层按 **CC BY-SA 4.0** 授权。
- **Classic Neg / Nostalgic Neg / Bleach Bypass 转换 LUT**：来自 [abpy/FujifilmCameraProfiles](https://github.com/abpy/FujifilmCameraProfiles)，按 **CC BY-NC-SA 4.0** 授权，**仅限非商业用途**。
- **部分创意 LUT**：来自 OpenShot / Fresh LUTs 的 CC0 公有领域集合。
- 其余为项目原创风格化 LUT，非相机厂商官方 LUT。

胶片与相机品牌名称为其各自所有者的商标，仅用于描述模拟预设。

---

## 文档与开发

| 文档 | 内容 |
| --- | --- |
| [CHANGE_LOG.md](CHANGE_LOG.md) | 逐轮改动记录、验证证据与尚未验证的项目 |
| [TASK_PLAN.md](TASK_PLAN.md) | 每一轮的需求清单与完成状态 |
| [TECHNICAL.md](TECHNICAL.md) | 架构、线程 / USB 传输与渲染实现说明 |
| [CAMERA_PROTOCOL.md](CAMERA_PROTOCOL.md) | 与尼康机身通信的 PTP 协议笔记 |
| [UI_DESIGN.md](UI_DESIGN.md) | 界面布局与设计约定 |

代码目录：`Z30Monitor/Core`（PTP 协议与相机控制逻辑）、`Z30Monitor/Rendering`（Metal 渲染）、`Z30Monitor/Transport`（USB / PTP 传输）、`Z30Monitor/UI`（SwiftUI 界面）、`Z30MonitorTests`（Core 离线检查）。

---

## 反馈

使用中遇到问题，欢迎在 [Issues](https://github.com/Fontaine-superstar/nikon-monitor-ios/issues) 中反馈，并附上 App 内的诊断日志（设置 → 诊断日志），便于定位。
