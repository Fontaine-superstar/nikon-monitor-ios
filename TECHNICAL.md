# Nikon Monitor · iOS

[《zhangyule0/z30monitor》](https://github.com/zhangyule0/z30monitor)（安卓 USB/PTP 尼康监看工具，v0.16.0）的 **Swift / SwiftUI 原生 iOS 重构**。

协议核心逐行移植自 Java 版并完整保留了原项目的安全约束；Android 的 `UsbDeviceConnection.bulkTransfer` 传输层被替换为 iOS 的 `ImageCaptureCore.requestSendPTPCommand`；AGSL 着色器移植为 Metal。

## 目录

```
Z30MonitoriOS/
├── Z30Monitor.xcodeproj/          # 由 generate_project.py 生成（JSON pbxproj, objectVersion 77）
├── generate_project.py             # 无需 xcodegen；增删源文件后重跑
├── Z30Monitor/
│   ├── Info.plist
│   ├── Core/                       # 纯 Swift，无 UIKit 依赖，可在 macOS 上单测
│   │   ├── Ptp.swift               # 容器编解码 / Cursor / DeviceInfo / Property / ObjectInfo
│   │   ├── PtpSession.swift        # 单 worker 事务循环（短读、连续容器、空 DATA+错误 RESPONSE）
│   │   ├── NikonCamera.swift       # 能力门控的尼康操作：监看 / 对焦 / 拍照 / 录像 / 属性 / 事件
│   │   ├── LiveFrame.swift         # JPEG 切片 + 大端尼康取景头（AF 框坐标映射）
│   │   ├── CameraReadout.swift     # 23 项机身参数中文解码
│   │   ├── MonitorProbe.swift      # 事件驱动 + 稳态降频的读数轮询
│   │   ├── ProtectedTransfer.swift # 保护速传状态机
│   │   └── CubeLut.swift           # .cube 解析 + 切片填充图集 + CPU 三线性插值
│   ├── Transport/
│   │   └── ICPtpTransport.swift    # ImageCaptureCore ↔ PtpSession.Transport 桥接；设备发现；会话
│   ├── Rendering/
│   │   ├── MonitorEffects.metal    # LUT / 斑马纹 / 峰值 / 伪色（AGSL 的 Metal 移植）
│   │   └── MonitorRenderer.swift   # 纹理上传、LUT 图集、compute pipeline；ScopeAnalyzer
│   ├── UI/
│   │   ├── Z30MonitorApp.swift    # @main
│   │   ├── MonitorModel.swift     # 对应 MainActivity：单 worker、tick 循环、连接/监看/录像状态机
│   │   ├── ContentView.swift      # 主布局（竖屏 / 横屏侧栏）
│   │   ├── MonitorViews.swift     # Metal 视图 + HUD 条 + AF 框/网格/波形/直方图/分屏叠加
│   │   ├── LutPanel.swift         # LUT 面板（43 内置 + 导入库 + 强度 + 原画对比）
│   │   ├── ExposurePanel.swift    # 刻度拨盘（滑动选择，松手应用）
│   │   ├── LutCatalog.swift       # 预设表 / 设计 token / 诊断日志 / LUT 库
│   │   └── StateBox.swift         # @State 替代（见下）
│   └── Resources/
│       ├── LUTs/                  # 43 款 .cube + 3 份 NOTICE（授权沿用原项目）
│       ├── monitor_standby.jpg
│       └── Assets.xcassets
└── Z30MonitorTests/
    └── main.swift                 # Java CoreTests 的 Swift 移植（62 项）
```

## 构建

```bash
cd Z30MonitoriOS
python3 generate_project.py          # 仅在增删源文件后需要
open Z30Monitor.xcodeproj            # 选择自己的 Team 后运行到真机
```

命令行编译（模拟器，无需签名）：

```bash
xcodebuild -project Z30Monitor.xcodeproj -scheme Z30Monitor \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

打包未签名真机 ipa（文件名自动取 `Nikon monitor <版本号>.ipa`，当前 1.0.5）：

```bash
./package_ipa.sh            # 每次自动修订号 +1、构建号 +1，输出到 build/ 并复制到 iCloud「未命名文件夹」
./package_ipa.sh --minor    # 次版本 +1（1.0.5 → 1.1.0）；--major 主版本 +1；--no-bump 不升版本
```

版本号唯一来源是 `Z30Monitor/Info.plist`（`CFBundleShortVersionString` / `CFBundleVersion`）；脚本同步更新 `generate_project.py` 与 `project.pbxproj`，应用内显示的版本从 Bundle 读取。iCloud 交付目录：`~/Library/Mobile Documents/com~apple~CloudDocs/Downloads/未命名文件夹/`（可用环境变量 `IPA_OUT_DIR` 覆盖）。

协议核心单测（macOS，无需 Xcode 工程）：

```bash
swiftc -O -o /tmp/coretests Z30Monitor/Core/*.swift Z30MonitorTests/main.swift && /tmp/coretests
# 62 protocol checks passed.
```

## 与安卓版的架构差异

| 安卓 | iOS | 说明 |
| --- | --- | --- |
| `UsbManager` + `UsbDeviceConnection.bulkTransfer` | `ICDeviceBrowser` + `ICCameraDevice.requestSendPTPCommand` | iOS 不向第三方 App 开放 USB bulk 端点（IOKit 无 `IOUSBLib`），ImageCaptureCore 是唯一可向 PTP 相机发任意容器的公开 API |
| 字节流手动分帧 | ImageCaptureCore 返回 DATA 与 RESPONSE 两段 | `ICPtpTransport` 把它们**重新合成 wire 流**，使 `PtpSession` 的分帧逻辑零改动 |
| USB 事件作为 type-4 容器混入流 | `ptpEventHandler` 独立回调 | 事件被重新封装成 type-4 容器，在下一次 `read` 时注入 |
| 非 OK 响应码从容器解析 | ImageCaptureCore 以 `NSError` 返回 | `ptpResponseCode(from:)` 尽力还原相机响应码，使 `BUSY`/`0xA004` 的容忍逻辑保持不变 |
| AGSL `RuntimeShader` | Metal compute kernel | 运行时从 bundle 内 `.metal` 源码编译，不依赖 Xcode 的 Metal 工具链下载 |
| `SharedPreferences` | `UserDefaults` | LUT / 斑马纹 / 帧率设置 |
| `MediaStore` 相册目录 | `PHPhotoLibrary` | 存帧与保护速传写入系统相册 |

### 关于 `@State`

Xcode 27 把 SwiftUI 的 `@State` 改成了需要 `swift-plugin-server` 展开的外部宏；在禁止嵌套沙盒的 CI/Agent 环境里该宏无法展开。为保证在任何环境都能编译，本项目用 `@StateBox`（`@StateObject` 支撑，语义与 `@State` 一致，支持 `$` 投影）替代。在正常的 Xcode GUI 中改回 `@State` 也能编译。

## 忠实保留的安全约束

- 断线、后台释放、关闭监看不发送 `EndLiveView` / `EndMovie` / 模式切换指令；录像状态以机身为准。
- 拍照指令在模糊失败后**绝不自动重试**。
- 所有尼康厂商操作均先检查机身声明的能力，未声明则不发送。
- 传输或容器失步立即释放连接，不继续发送拍摄命令。
- 只有在收到明确的录像结束事件后才恢复 ApplicationMode。
- 解析严格检查容器长度、事务号、操作码、数组与字符串边界。

## 启动与待机画面

应用启动后直接进入主监看界面（工具行 / 动作栏 / 读数区始终可见）：未连接、未开启监看、退出监看或保护速传期间，画面区显示内置示例照片 `monitor_standby.jpg` 并实时套用 LUT / 斑马纹 / 峰值 / 伪色 / 直方图 / 波形；画面顶部浮动连接提示条：

- 未连接：显示「USB 未连接 · 显示示例画面」与「连接相机」按钮；
- 连接中：进度指示 +「正在连接相机…」；
- 已连接未监看：「<机型> 已连接」与「开启监看」按钮；
- 权限被拒：「相机权限被拒绝」与「去设置」按钮；
- 保护速传：「保护速传」状态提示；
- 实时画面到达后自动切换为实时画面与原有信息条。

「设置」的主页面「相机」分组中同样提供「连接相机」（未连接时）、「打开系统设置」和连接状态。

## 连接流程（iOS 与 Android 的关键差异）

ImageCaptureCore 的 `requestOpenSession` **已经替我们打开了 PTP 会话**，因此 Swift 版的 `PtpSession` 以 `usesExternalSession = true` 运行：

- `open()` 只发 `GetDeviceInfo`，**不再发 `OpenSession`**。否则相机回 `SessionAlreadyOpened (0x201E)`，而原版的「CloseSession 再重开」会把 ImageCaptureCore 的会话一并关掉，导致后续所有命令失败。这是首个真机版本「无法连接相机」的根因。
- `close()` 同样不发 `CloseSession`，由 `requestCloseSession` 负责。
- 该行为有单测覆盖（"external session never sends OpenSession or CloseSession"）。

`MonitorModel.connectTapped()` 会（重新）启动设备浏览器，并最多等待 20 秒让刚插入的相机完成枚举、给授权弹窗留出操作时间，再打开会话。每一步都写入诊断日志（设置 → 查看诊断记录）。

诊断日志同时实时保存到 App 的 Documents 目录，文件名为 `Nikon Monitor 日志.log`；单个文件每 400 KB 轮转一次，最多保留 4 个归档（`.1.log`…`.4.log`），**全部日志文件合计不超过 2 MB**（`DiagnosticLog.totalBytesLimit`，删除最旧归档）。iOS 的「文件」App 中路径为 **我的 iPhone → Nikon Monitor → Nikon Monitor 日志.log**（Info.plist 已启用 `UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace`）。诊断页的「导出」直接分享该文件。

iOS 首次连接会弹出系统级「控制相机」授权，由 `requestControlAuthorization` 触发。**`Info.plist` 必须包含 `NSCameraUsageDescription`**（Apple 文档对 ImageCaptureCore 的硬性要求）——缺少它时系统会直接返回 `.denied` 且不弹窗。被拒后再次点「连接相机」会先调用 `resetControlAuthorization` 再重新请求弹窗；仍被拒则界面提供「打开系统设置」入口。

## 验证边界

- ✅ 协议核心 65 项 wire-level 测试全部通过（含 AF 坐标映射、LUT 图集、保护速传去重、外部会话模式）。
- ✅ iOS 目标 `xcodebuild` 模拟器 Debug 构建成功，产物含 43 个 LUT 与着色器。
- ⚠️ **未在真机上连接 Z30 完整验证**（iPhone 16 Pro 上已复现并修复「无法连接」的会话冲突）。以下行为需实测：
  1. ImageCaptureCore 返回的 `ptpResponseData` 是完整容器还是裸参数（`ICPtpTransport` 两者都兼容，但需确认非 OK 码能否从 `NSError` 还原——若不能，`BUSY` 容忍会退化为断线重连）。
  2. 保护速传大文件（>4 GB）走 `GetPartialObjectEx` 五参数路径。
  3. Metal 着色器在真机 GPU 上的色彩与安卓 AGSL 版本的一致性。

## 预览帧率：10 → 最高 60 fps（v1.0.4）

真机实测一直停在 **9.4–9.8 fps**，根因不是 USB 或机身，而是应用自身的节流：帧循环上限 `targetFps` 默认 **10**（移植自安卓版的 5/10/20 选项，iOS 版没有入口），每帧被强制等满 100 ms。v1.0.4 按 OpenCine `NikonLiveViewPump` / `LiveViewPollPacing` 的思路重做了整条帧管线：

- **解除上限**：`targetFps` 默认 60，只作上限。旧安装里 `UserDefaults["fps"]` 保存的 5/10/20 是节流值而非能力值，首次启动一次性迁移到 60 并写一条「帧率上限: 10 → 60 fps」日志。
- **取帧与解码并行**：`worker` 队列只做 PTP 事务；拉到一帧后仅拷出 JPEG 字节与尼康头部，立即交给独立的 `decodeQueue` 解码 + 示波器分析，自己接着拉下一帧（"start N+1 before picture decode of N"）。帧间隔从「USB 往返 + 解码 + 示波器」之和变成 `max(USB 往返, 解码)`。
  - 可复用接收缓冲会被下一次拉取覆盖，解码侧**只持有拷贝**；`LiveFrame.focusGeometry(header:…)` 新增静态入口以脱离 `rawBuffer`。
  - 同一时刻最多一帧在解码（`imagePending` 槽，`NSLock` 保护）；上屏只向前（`publishedSequence` 单调），重连前的旧帧不会覆盖新画面。
- **帧循环不再经过主线程**：原先每帧都要 `DispatchQueue.main.async` 回主线程再重新 `asyncAfter`，主线程被 SwiftUI 渲染占用时会直接拖长帧间隔。streaming 时在 `worker` 上自驱动；≤ 8 ms 的等待就地 `Thread.sleep`，避开 GCD 定时器的毫秒级抖动（在 60 fps 下就是一整帧）。`tickScheduled` 改为锁保护。
- **控制轮询按帧分摊**：读数扫描、模式探测（3 次往返）、附加属性（最多约 10 次往返）、存储卡查询原先会在同一帧内叠加执行，在 30–60 fps 下表现为周期性卡顿。现在 `runControlPoll` 每帧间隙**最多放行一个**到期作业，按 `[读数, 模式, 读数, 附加, 读数, 模式, 读数, 存储]` 轮转；附加属性周期 1.5 s → 2 s。
- **渲染直推**：解码后的 RGBA 像素由 `applyFrame` 直接交给 `MonitorRenderer.enqueue(pixels:)`，不再经 `updateUIView` 把 `CGImage` 二次光栅化；`MTKView.preferredFramesPerSecond` 30 → 60；帧纹理按尺寸复用而非每帧新建。
- **传输层**：`ICPtpTransport.read` 的逐字节循环改为批量拷贝（一帧约 50 KB）；新增 `lastLiveRoundTripMs`（单次 `GetLiveViewImage` 往返的平滑耗时）。
- **诊断**：日志在 fps 或往返耗时变化超过 10% 时写入一行「预览: NN.N fps · 取帧往返 NN.N ms」。往返耗时接近帧间隔说明瓶颈在数据线 / 机身，否则在应用。
- **实测基线（Mac M1 Pro，640×424 JPEG）**：解码 0.10 ms + 光栅化 1.09 ms + 示波器 0.12 ms ≈ **1.3 ms/帧**，CPU 远非瓶颈；iPhone 上预计 2–3 ms。真实上限由 `GetLiveViewImage` 往返决定，OpenCine 在同一传输层上为 25–40 fps。
- **验证**：模拟器 Debug、真机 Release 构建通过，本次改动无新警告；核心单测 85 项通过；`build/Nikon monitor 1.0.4.ipa`（7.5 MB）。真机待确认：实际 fps（看日志「预览:」行）、60 fps 下机身的发热 / 续航、连拍与录像时取帧是否被机身 BUSY 打断。

## 主界面布局（v1.0.3 参考相机取景器改版）

- **照片/视频模式自动跟随机身**：每 0.7 s 用**原始 GET_PROP** 探测两个信号（不再受机身属性清单限制）：`LiveViewSelector (0xD1A6)`（0=照片、1=视频）与 `MovieProhibitCondition (0xD0A4)` bit 13（“实时取景选择器不在视频”，置位即照片模式）；两者冲突时以 `0xD0A4` 为准（控制模式下 `0xD1A6` 可能滞留在 0）。拨动相机拨杆后约 1 秒内自动切换界面、读写属性组，并清空上一模式被拒的属性缓存；日志写入 `模式探测: 0xD1A6=… 0xD0A4=0x… 0xD1F0=… → 视频/照片`。
- **应用模式（0x9435）**：连接建立后自动进入一次 Nikon 应用/控制模式（`ChangeApplicationMode(1)`，机身不接受则忽略）；它既是参数写入与遥控录像的前提，也清除 `0xD0A4` bit 14（“未进入应用模式”）——相机屏上被打斜杠的 REC 禁用图标即来自该位。`startMovie()` 前会再次确认应用模式。
- **自动连接与自动监看**：应用回到前台启动 USB 浏览后，发现相机即自动打开会话并自动 `StartLive` 开启监看，无需点击「连接相机」或「开启监看」；打开失败会按 1.5s 递增间隔最多自动重试 4 次。仅首次需要响应系统「相机」权限授权；在设置中点「断开相机」后保持断开，重新插拔数据线或回到前台会再次自动连接。

- **顶栏**：左侧显示机身回报的当前模式（照片 / 视频，来自 `LiveViewSelector 0xD1A6` / `MovieProhibit 0xD0A4`，应用内不再提供模式切换，翻转相机上的照片/视频开关即可）；中间为录制时间码（录制中走时，否则 `00:00:00:00`）；右侧仍为 `监看工具` 与六个点 `相机设置`（闪光灯）。
- **相机信息条**（仿参考图）：单行七列，标签在上、数值在下——`镜头`（FocalLength `0x5008`，如 `24mm`）、`格式`（照片模式显示当前照片拍摄格式／画质，如 `RAW+JPG★`；视频模式显示当前录制规格，由 `MovieRecordScreenSize 0xD0A0` 解码为 `4K 30p`／`1080 60p` 这类标签，读不到时回退视频文件格式）、`快门`、`光圈`、`ISO`、`白平衡`（机身回报色温时显示 `4920K`，否则为白平衡模式）、`色调`（优化校准）。视频模式下快门/光圈/ISO/补偿/白平衡/色调全部改用视频属性（`0xD1A8/0xD1A9/0xD1AA/0xD1AB/0xD23A/0xD237`）读取与写入；点按仍打开调参拨轮。
- **视频模式麦克风**：当机身回报视频模式时，底栏右侧显示 `iPhone 麦克风` 电平卡（两路通道、分段 dBFS 条，刻度 -45 -30 -20 -10 -6 -3 0 3），由 `AVAudioEngine` 输入 tap 实时计算 RMS 电平（首次使用会请求麦克风权限；只测电平不录音）。此时相册按钮移到快门下方小按钮行。
- **放大波形图 / 直方图**（长按左下角组件）：透明背景直接叠在画面上，无遮罩、无底板。直方图按参考图绘制 RGB 三通道分层填充（红上/绿中/蓝下，各带基线）、顶部 `0%–100%` 百分比刻度、黄色虚线 10% 网格与底部 `10 / 64 / 940 / 1023` 码值；波形图同样为黄色虚线网格 + IRE 水平线；右上角 × 关闭。

### v1.0.3 追加：录制计时同步 · 视频格式/色彩空间 · 白平衡色温与偏移

- **录制计时器跟随机身**：`MovieProhibitCondition (0xD0A4)` bit 10（“已经在录像”，Nikon MTP 规范全 Z 系通用）每 0.7 s 随模式探测一起读取并对账——机身上停止录像后该位一清零就把 `recording` 置为 `.stopped`，顶栏时间码、REC 徽标与快门键立即更新（不依赖可能延迟/丢失的 `0xC108` 事件）；置位时则把 `.startAccepted/.unknown/.stopped` 提升为 `.recording`。原有 `0xC10A`（开始）/`0xC108`、`0xC105`（停止）事件路径保留。
- **视频格式标签**（仅视频模式，竖屏在信息条上方、横屏在顶部信息行下方）：`视频格式` 解码 `MovieFileType (0xD0AF)` 的 `[unused][codec][bit depth][container]` 包装值 → `H.265 10bit MOV`、`H.264 8bit MP4`、`N-RAW 12bit NEV`、`ProRes 422 HQ 10bit MOV`、`R3D NE 12bit R3D` 等；`色彩空间` 按当前编码读取对应的 4 字节扩展色调属性（`0x0001D001` H.265 10-bit、`0x0001D028` N-RAW 12-bit、`0x0001D000` ProRes 422 HQ、`0x0001D029` ProRes RAW HQ，经 `GetDevicePropValueEx 0x943B`）→ 值 `0 = SDR · Rec.709`、`1 = N-Log · BT.2020`、`2 = HLG · BT.2100`；8-bit 编码固定 `SDR · Rec.709`，R3D NE 固定 `Log3G10 · RWG`。诊断日志记录 `视频格式: …；色调: …`。
- **白平衡色温与偏移**：点按 `白平衡` 打开调参面板——上方拨轮仍选择白平衡模式，下方替换为微调区：`色温` 滑块（2500–10000 K，范围/步进取自色温属性 `0xD01E`（照片）/ `0xD21A`（视频）的描述符，落点吸附到步进或最近枚举值；写入前若当前不是「色温」模式会自动先写 `0x5005/0xD23A = 0x8012`）、`A–B` 与 `G–M` 两轴偏移滑块（−6…+6，写入当前模式对应的微调属性：照片 `0xD017…0xD01D / 0xD150 / 0xD15E`，视频 `0xD212…0xD219 / 0xD21B / 0xD23C`，13×13 网格 raw = `(6 − G–M) × 13 + (A–B + 6)`，84 = 居中）。松手才写入，写入后回读机身实际值；不支持的模式显示说明。预设白平衡模式的偏移暂不提供。

## 第三方 LUT 授权

43 款内置 LUT 的来源与授权与原项目完全一致，见 `Resources/LUTs/NOTICE-*.txt`：
- `fuji-luts/`（3 款）CC BY-NC-SA 4.0，**仅限非商业用途**
- `film-luts/`（16 款）MIT / CC BY-SA 4.0
- `looks/` 中 9 款 CC0，其余 15 款为原项目原创

协议依据见原仓库 `PROTOCOL_SOURCES.md`。

## 修复「优化校准」写入失败 + 白平衡色温/偏移加「确定」按钮（v1.0.3）

- **根因说明（Nikon MTP）**：`MovieActivePicCtrlItem (0xD237)` 在视频色调为 `N-Log / HLG / R3D NE (Log3G10)` 时被机身拒绝，`ActivePicCtrlItem (0xD200)` 在照片 `ToneMode (0x0001D01C) = HLG (2)` 时被拒绝；但描述符仍可能报告可写并列出选项，所以此前拨轮可拖、松手却「写入失败」。
- **Core**：`NikonCamera` 新增 `moviePictureControlLockReason(label:colorSpace:)`、`stillPictureControlLockReason(toneMode:)`、`pictureControlLockReason(movie:)`（视频读 `0xD0AF` → `movieToneMode`；照片读扩展属性 `0x0001D01C`）。`setProperty` 加固：① 刷新描述符失败（非会话关闭）时，若面板描述符可写且接受该值则沿用写入并记日志；② 刷新描述符「可写但未列出该值」而面板描述符列出时，沿用面板描述符类型写入；③ 刷新描述符明确「只读」仍拒绝写入；④ `SET_PROP` 收到 `0x2019 Device_Busy` / `0xA004` 时重试（0.09s、0.18s，最多 3 次），其余响应码立即报错。`setWhiteBalanceTune(ab:gm:movie:mode:)` 支持指定模式（写色温后固定按 `0x8012` 色温模式网格写偏移）。`Ptp.responseMessage` 补 `0x200D / 0x200F / 0x201B / 0x201C / 0x201F`。
- **Model**：`loadProperty` 打开 `优化校准` 前先算 `pictureControlLockReason`；锁定态面板显示「机身 同拍照」+ 原因（不再给拨轮），并写日志「优化校准描述符: …」「…不可调节: …」。`writeSelected` 写前记录属性码/值；`showPropertyError` 把原因同时写入 `exposureHelp`（toast 可能被弹层遮住）；`readAppliedProperty` 回读重试延长为 5 次 × 0.18s。新增 `applyWhiteBalanceEdits(kelvin:ab:gm:)` 与 `wbWriteRevision`：一次确认内先写色温（自动切 `0x8012`）再写偏移，等 0.35s 后读回 `whiteBalanceExtras` 并刷新面板。
- **UI**：`ExposurePanel` 在无选项/不可调时以「锁 + 当前不可调节」（读取/写入中显示「正在与机身通讯…」）替代空白拨轮；`WhiteBalanceTuningView` 改为「拖动只改本地待写入值，点『确定』才写入」——金色胶囊 `确定` 按钮（脏时高亮、写入中显示「写入中…」）、有未写入修改时出现 `还原`，提示行随状态变化；写入成功/模式切换/面板出现时按机身读回值回弹滑块，轮询不会覆盖未保存的编辑。色温写入会自动切到「色温」白平衡。
- **测试/打包**：核心单测 70 → 75 项（色调锁定映射、刷新描述符收窄时沿用面板描述符、刷新被拒时回退、Device_Busy 重试与 0x201C 不重试、只读仍拦截）；`build/Nikon monitor 1.0.3.ipa`（7.5MB，Release 构建通过）。
- **待真机确认**：① Z5II 在 N-Log/HLG/SDR 下 `pictureControlLockReason` 读到的是否与机身一致（日志「优化校准描述符」「优化校准不可调节」）；② SDR 下写 `0xD237` 是否成功（若仍失败，面板现在会直接显示机身响应码，如 `机身不接受此参数值（0x201C）`）；③ 照片 `0x0001D01C` 扩展读是否被接受；④ 白平衡 `确定` 写入色温+偏移后读回值是否一致。

## 参考实现 OpenZCine / OpenCine 复用（v1.0.3）

- 已拉取 https://github.com/erik-sutton95/OpenZCine（本机 /tmp/OpenZCine @a6bff5c），其尼康协议核心来自同级 OpenCine 平台包（本机 /tmp/OpenCine @61b04db）。后续协议码、描述符解码、属性写入与相机能力策略优先从 OpenCineNikon 复用并按本应用结构适配。
- **白平衡微调（修复真机不生效）**：新增 `Core/NikonWhiteBalanceTint.swift`（移植 OpenCine `WhiteBalanceTint`）。线格式为 UInt16 `row·100 + column·2`（612 = Neutral，169 点稀疏网格，0–1224），此前本地实现的 `col + 13·row`（0–168）与 Z 机身不符；A–B 每格 0.5、G–M 每格 0.25，界面读数改为 `A1.5 · G0.75` / `Neutral`；描述符可用性按 OpenCine Android 的「枚举或范围与网格求交」判定，不再要求 0–168；`setWhiteBalanceTune` 写入对应 UInt16 值；`wbTuneCode` 对齐 `WhiteBalanceTint.tuneProperty`（去掉 OpenCine 未接线的预设档映射）。
- **优化校准名称**：新增 `Core/NikonPictureControlNames.swift`（移植 OpenCine 同名实现）与操作码 `GetPicCtrlDataList 0x9443` / `GetPicCtrlData 0x90CC`；打开优化校准面板时读取照片/视频菜单的自定义与云端槽位名称并显示存储名（重名/与内置重名时附槽号），写值仍用原始 item 码。
- **禁止条件提示**：`LiveViewProhibitionCondition 0xD1A4` 改按 OpenCine `NikonLiveViewProhibition` 的 bit2 序列错误 / bit8 电池耗尽 / bit15 正在处理拍摄 / bit17 温度 / bit28 镜头或转接环解码；仅 bit15 时按 OpenCine 策略等待最多约 2 秒（40×50 ms）再拒绝；`MovieRecProhibitionCondition 0xD0A4` 提示补 bit18 序列错误 / bit19 镜头警告 / bit20 编码需高速卡（Z5II 布局）。
- **验证**：核心单测 76 项通过；`build/Nikon monitor 1.0.3.ipa`（7.5 MB，Release 构建通过）。

## 横屏 UI 按《Nikon monitor UI设计规范》重制（v1.0.3，仅横屏）

- **删除竖屏布局**：`ContentView` 重写为横屏三页根视图（画面 / 媒体 / 设置），`portraitLayout` 与旧的横屏侧栏（`landscapeTools / landscapeSidebar / landscapeBottomDock / frameChrome` 等）全部移除。`Info.plist` 仅保留 `LandscapeLeft / LandscapeRight`；`OrientationManager` 固定为横屏（旧的竖屏 / 自动偏好自动迁移），启动即锁定横屏。
- **参考规格**：PDF 两页文字 + 画板 1（2436×1125 px，812×375 pt）。像素测量结果：顶部红条 y 0–44（`VIDEO · M · 1/125 · F4 · 5000 · WB · 00:00:00:00 · N-Log · H.265`，黑色两行字）；左紫栏 x 31–81 竖排「画面 / 媒体 / 设置」；右紫栏 x 712–775 `对焦辅助 / 斑马纹 / 伪色 / ●REC / 画幅 / 防抖 / 曝光 / 监看`；底部青块 121×55：左上波形图、右上直方图、左下（监看）、中下视频格式 `4K - - -`、右下「监看」。
- **液态玻璃**：`MonitorGlass`（黑底 + 青 `#00FFF6` / 红 `#FF0000`，开启「降低透明度」时自动提高不透明度）；红条、青色示波/格式块、紫灰侧栏均为玻璃面。
- **安全边界**：根 `GeometryReader` 自动避开刘海 / 灵动岛（左右）与底部 Home 指示条；顶栏 / 底部块 / 两侧栏分别按 `safeAreaInsets` 再留 6–8 pt；只有玻璃底色 `ignoresSafeArea` 延伸到屏幕边缘。
- **新增文件**：`UI/LandscapeSpec.swift`（`MonitorGlass / MonitorPage / TopBarCell / RailTab / AssistRow / AssistPanel / GlassSegment`）、`UI/LandscapeMonitorView.swift`（画面页：顶栏、底部示波/格式块、右侧工具栏、各辅助面板、`CompositionOverlay` 画幅/水平仪/十字线/中心点）、`UI/LandscapeMediaView.swift`（媒体页：`GetThumb` 缩略图网格 + 预览）、`UI/MotionLevelFeed.swift`（CoreMotion 水平仪）。
- **渲染扩展**：`MonitorRenderer.Effects` + Metal 着色器新增 `zebraDirection`（↗ / ↘）、`peakingColor`（黑/白/红/绿/蓝）、`peakingStrength`（强度阈值）。
- **模型新增**：`PeakingColor / ZebraDirection / AspectGuide` 枚举，`peakingColor / peakingStrength / zebraDirection / levelEnabled / crosshair / centerDot / aspectGuide`，媒体库状态与 `refreshMediaLibrary / loadMediaPreview / decodeImage / byteText`；`NikonCamera.objectThumbnail`（`GetThumb 0x100A`）。
- **验证**：模拟器 Debug 与 Release 构建通过，核心单测 76 项通过；`build/Nikon monitor 1.0.3.ipa`（7.4 MB）。真机待确认：刘海机型的左右安全区留白、水平仪在左右横屏下的方向、玻璃不透明度观感、媒体页缩略图读取对监看帧率的影响。

## 顶栏「设定优化校准」+ 白平衡图形化网格 + 左栏图标化（v1.0.3）

- **顶栏**：`色调` 单元格改名为 `设定优化校准`（`TopBarCell` 新增 `minWidth`，点按仍打开优化校准拨轮）。
- **白平衡偏移图形化（p3 风格）**：新增 `WhiteBalanceTintPad`（`ExposurePanel.swift`），13×13 圆角点阵——横轴 蓝(B)↔琥珀(A)、纵轴 绿(G,上)↔洋红(M,下)，中心格为中性灰并带十字参考线，四边有 G/M/B/A 字母，当前值用白色方框光标标出；点按或拖动格子即改变待写入偏移，替换原来的两条 A–B / G–M 滑块。仍只在点「确定」时写入机身（先色温后偏移），写入后按机身回读值回弹。`ExposurePanel` 改为横屏布局：白平衡时左侧为 WB 模式拨轮，右侧为色温滑条 + 偏移网格；弹层 detent 改为 `.large`。
- **左栏图标化（p2 风格）**：左栏宽 54 pt，三个元素按 25% / 50% / 75% 高度均布：`画面`（camera.viewfinder 图标 + 小字「画面」）· 中间 50% 为快门键（黑色玻璃圆键，照片模式为白圈快门、视频模式为红点录制 / 红色方块停止，下方小字「快门 / 录像 / 停止」）· `设置`（gearshape 图标 + 小字「设置」）。原右栏红色 REC 键移除；`媒体` 页改从「监看」面板的「媒体浏览」进入，媒体 / 设置页的独立左栏同样改为图标 + 小字并在 25% / 50% / 75% 放置（画面 / 媒体 / 设置）。
- **验证**：模拟器 Debug、Release 构建通过且无新警告；核心单测 76 项通过；`build/Nikon monitor 1.0.3.ipa`（7.4 MB）。

## 按新参考图重排横屏 UI（v1.0.3）

- **顶栏（红玻璃条）**：顺序改为 `焦距 · 快门 · 光圈 · ISO · WB · 设定优化校准 · 00:00:00:00 · VIDEO/PHOTO · PASM`，焦距取 `FocalLength 0x5008`；`VIDEO/PHOTO` 与 `PASM` 改为右侧纯文字，长标签/窄屏自动缩放；快门/光圈/ISO/WB/设定优化校准可点开拨轮。
- **左栏**：恢复 `画面 / 媒体 / 设置` 三项，图标 + 小字（`RailTab`），按 25% / 50% / 75% 高度均布；`媒体` 页可从左栏直接进入（媒体/设置页的独立 rail 同样三图标三档）。
- **右栏（宽 70pt）**：`辅助监看 · 构图辅助 · 画幅参考 · 录制/拍摄(红色圆键, 约 50%) · 防抖 · 曝光补偿 · LUT`；`录制/拍摄` 键中显示文字，录像中变为停止方块 +「停止」；「辅助监看」面板合并对焦辅助 / 斑马纹 / 伪色 / HUD / 触控 / 闪光灯 / 存帧 / 相册（可滚动，`AssistPanel` 新增 `scrollHeight`）；`构图辅助` 与 `画幅参考` 拆分为两个面板。
- **底部青色块（130×64，两行）**：左上 `波形图`、左下 `直方图`；中下 `预计剩余录制时间`（进度条 + `剩余 x / 总 y`，取自存储卡信息）；右上 `视频/照片格式`、右下 `麦克风信息`（双声道电平条，照片模式显示「录像时显示电平」）。格式块与格式面板按 PDF `/n` 为换行符分多行显示：视频 → 分辨率 / 帧率 / 编码格式 / 色彩空间；照片 → RAW / JPG 分多行。
- **安全边界**：左右栏与顶/底块仍由根 `GeometryReader` 安全区 + `safeAreaInsets` 内缩，仅玻璃底色 `ignoresSafeArea`。
- **验证**：模拟器 Debug 与 Release 构建通过；核心单测 76 项通过；`build/Nikon monitor 1.0.3.ipa`（7.5 MB）。

## UI 细节修正（v1.0.3：右栏图标 / 白色快门 / 灰玻璃顶栏 / 麦克风 / 存储 / 波形直方图 / 底块下移）

- **右栏图标**：`AssistRow` 新增 `icon`（SF Symbol）——辅助监看 `eye`、构图辅助 `square.grid.3x3`、画幅参考 `aspectratio`、防抖 `hand.raised`、曝光补偿 `plusminus.circle`、LUT `cube`；有图标的行不再画状态点，激活时图标与文字变青色。
- **快门键**：右栏 50% 位置的圆形键改为纯白色圆（中间文字删除）；录像时白色圆内显示红色圆角正方形（停止）；禁用时半透明。
- **顶栏**：红色背景替换为 `LiquidGlassBackground`（浅色 `ultraThinMaterial` 磨砂 + 25% 灰色 `Color(white:0.5).opacity(0.25)` + 顶部高光渐变 + 渐变描边 + 阴影），黑色文字保持可读。
- **视频/照片格式**：块不再可点击（移除 `onTapGesture` 与 `.format` 面板），仅展示规格，按 `/n` 换行：视频 4 行、照片 2 行。
- **麦克风信息**：机身不通过 PTP 暴露麦克风电平，改为始终读取 iPhone 麦克风（`MicrophoneMeter` 在画面页且 App 活跃时即启动，不再限制视频模式），块内显示双声道条 + dB 数值，无权限时显示状态文字。
- **存储卡信息**：根因是 `NikonCamera.storageInfo()` 先用 ImageCaptureCore 声明的 operation 列表做 `supports(0x1004/0x1005)` 门控，列表缺这两项时直接返回 nil 且被模型永久标记 unsupported → 始终占位符。现改为直接调用 `GetStorageIDs 0x1004` / `GetStorageInfo 0x1005`，失败不再永久禁用，每 6 秒重试并写诊断日志「存储卡: 剩余 x / 总 y」「存储卡: 机身未返回有效容量」。
- **波形图 / 直方图**：默认两者都开启；`cycleScope` 只打开被点的那一个、不再关闭另一个；点已开启的块仍放大。
- **底块整体下移**：根布局已在安全区内，`chrome` 又加了 `insets.bottom` 导致底块比安全边界高约 21pt 两倍留白；改为仅 4pt 视觉内边距，五块整体下移至 Home 指示条上方。
- **验证**：模拟器 Debug / Release 构建通过；核心单测 76 项通过；`build/Nikon monitor 1.0.3.ipa`（7.5 MB）。
