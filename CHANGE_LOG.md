# 修改日志

## 2026-12-18 第二轮

### 规则与记录
- 新增 `AGENTS.md`：固化改名前进化、每次编辑后 ipa、优先 OpenZCine、新非相机功能先查 GitHub 并经用户确认、UI 按 Apple HIG、逐条修改日志与任务标记。
- 新增 `TASK_PLAN.md`：本轮每项要求逐条列出并随完成打勾；新增 `CHANGE_LOG.md` 记录修改。

### 弹层液态玻璃
- `UI/ExposurePanel.swift`：已读取的液态玻璃确认存在，但改用**清晰系统玻璃**（移除 55% 深色 tint 与重阴影），保留原有文字对比；覆盖快门 / 光圈 / ISO / 白平衡 / 优化校准 / 连拍 / 防抖 / 曝光补偿 的全部 `TopBarEditPopup`。
- `UI/LandscapeSpec.swift`：辅助监看等右栏 `RightPopupPanel` 改为无深色 tint 的系统 `.glassEffect`；删除已不再使用的黑色 `PopupBackdrop` 作为实际遮罩。
- `UI/LutPanel.swift`：去掉 `ultraThinMaterial` + 黑色遮罩，保留透明胶片孔装饰，套原生液态玻璃。

### HUD 独立开关
- `UI/MonitorModel.swift`：`OverlayItem` 新增 `waveform、histogram、storage、format、mic`（并保留 topBar、bottomTiles、statusBadges、afBrackets、splitHandle），沿用同一 UserDefaults 持久化；新增 `hudShown(_:)`。
- `UI/LandscapeMonitorView.swift`：底部每个模块按自身开关显示/隐藏；辅助监看内加入每个 HUD 模块独立 `PopupOptionRow`，保留总 HUD 监看开关。

### 查看全部参数读数
- `UI/ContentView.swift`：原来 `.sheet` 挂在 `alerts` 内 `EmptyView()` 且只在画面页分支挂载，设置页中按钮只改变状态没有宿主可呈现。将 readings sheet 移到 ContentView 根视图（与诊断 sheet 同处），删除无效的空视图 presenter。

### 两倍放大删除
- `UI/MonitorModel.swift` 删除 `zoom2x`、`frameMetrics` 的 `2×`。
- `UI/LandscapeMonitorView.swift` 删除双击切换放大手势。
- `UI/ContentView.swift` 删除设置中的「两倍放大」开关。

### 连拍张数删除与长按连拍
- `UI/MonitorModel.swift`：`loadProperty(.release)` 不再探测/提供 `0x5018 / 0xD069` 连拍张数；`refreshDriveExtras` 只保留速度设置；`driveExtraOptions` 的连拍张数选项不再生成。内部 `NikonCamera.beginBurstBracket` 在按住连拍时需要临时放开机身上限，结束后恢复（不是用户设置，不显示）。
- `UI/MonitorModel.swift`：新增 `longPressBurstDelay = 0.1`。`runShutterPress` 第一次释放按原行为立即拍一张；只有按下后持续 >=0.1 秒且在连续驱动中才链入下一段；松开时对已链入的连续连拍下发 `terminateCapture()`，无额外等待（保留 0.12 s 的 DeviceReady 轮询粒度）。符合 OpenCine `StillShutterHold` 的首次释放语义，并按本轮要求加 0.1 s 的 UI 长按门槛。
- `UI/ExposurePanel.swift`：更新连拍第二列注释，只保留速度设置。

### 系统共享 / 快速保存 / NEF 解析
- `UI/MonitorModel.swift`：`MediaPreview` 增加 `shareData / shareFilename`，媒体图片成功后保留 JPEG/HEIF 原字节（NEF 为内嵌 JPEG）；新增 `quickSaveMediaPreview()`（系统 Photos `PHAssetChangeRequest` 直接保存）与 `shareMediaPreview()`（生成临时导出文件供系统共享表单）。清理临时文件。
- `UI/LandscapeMediaView.swift`：预览层加入「保存到相册」与「共享…」原生按钮（使用 SF Symbol、系统 `.borderedProminent` / `.bordered`）；移除手绘黑色遮罩，改用系统材质；以 `.sheet` 原生呈现 `UIActivityViewController` 分享。
- `Core/NikonRawPreview.swift` 新增：移植 OpenCine `NikonRawPreviewLocator`（NikonRawPreviewLocator.swift，MIT）TIFF IFD/SubIFD 解析，找 NEF/NRW 里最大的嵌入 JPEG（JPEGInterchangeFormat 0x0201/0x0202 或单条带 JPEG 压缩 6/7，跳过 CFA/LinearRaw）；边界/循环上限防损坏文件。
- `Core/NikonCamera.swift`：新增 `copyMediaRange` 只读取 NEF 头（256 KB）与嵌入预览字节区间，不传输整 50MB RAW。
- `UI/MonitorModel.swift` `loadMediaPreview`：NEF/NRW 走新路径，读头、定位预览、读区间、ImageIO 解码，显示「NEF 内嵌预览 · 完整 RAW 未在 App 内解码」，可共享或直接保存该 JPEG 预览；JPEG/HEIF 保持完整预览共享。

### 陀螺仪记录（对齐 OpenCine）
- `Core/GyroLog.swift` 新增：移植 OpenCine `GyroGCSVEncoder` 1.3 头、`GyroLogDescriptor`（UUID 等）、`GyroSample`（秒、rad/s、设备三轴）、GCSV 数据行（t 为微秒相对固定传感器起点）。`GyroTakePolicy` 使用 `requestedHz=100、preroll=2s、postroll=2s、gap 50ms、stall 0.5s`，摄像头记录的 `record`/live-view 状态是 take 开关的唯一依据（PhoneMotionDriver 同款 `startGyroUpdates` 到 100Hz 串行队列，不自定方向校准）。
- `UI/GyroRecorder.swift` 新增（`@MainActor`）：按 OpenCine `PhoneMotionDriver`、`GyroSampleBuffer`、`GyroTakeSession` 做法，用 CoreMotion 原始陀螺仪采样、512 样本有界缓存、2 秒预滚 / 2 秒后滚、观察相机 REC 状态起停；文件写到 `Documents/陀螺仪记录/*.gcsv`（GCSV 1.3）。默认关闭，设置中开启并跨启动记忆；无陀螺硬件/采样异常有状态提示。
- `UI/MonitorModel.swift`：相机 `recording` 状态变化时同步 `GyroRecorder.shared.recordingChanged`；前后台启停；连接后提供相机型号标签。
- `UI/ContentView.swift`：设置新增「陀螺仪记录」段：开关、状态、最近 GCSV、系统 `ShareLink` 文件共享；在 SettingsSheet 监听 GyroRecorder。

### 保护速传（只说明，未删除）
- `Core/ProtectedTransfer.swift` 与 `MonitorModel.startProtection()` 已读：用途是在相机回放模式中监听机身保护（Protect）标记；只接收从「未保护→已保护」翻转的照片/视频原件到相册。需暂停普通监看、准备 USB 回放会话、轮询索引与事件；`startProtection`/`prepareProtectedTransfer` 会调用 `NikonCamera`、`PTP` 协议读对象列表、`ObjectInfo`、`GetObject`/`GetPartialObject` 传回，最后由 `PHPhotoLibrary` 写入。不会删除卡上文件，也不会自动把已保护内容作为普通监看推流。未删除，交用户决定保留、改名或移除。

### 验证与记录
- 模拟器 Debug build 多次通过；Core 单测新增 4 项（GCSV 头/行、陀螺策略、NEF TIFF locator 大预览与单条带/CFA 跳过），总数到 96。
- 最终复核：将陀螺仪改为设置中显式开启（默认关闭，UserDefaults gyro.logging.enabled），开关时立即按当前相机 REC 状态开始 take；增加 `gyroSettingChanged(_:)`。
- 待最终打包前运行完整单测并核对静态检查、最终 ipa。


## 2026-12-18 第三轮

（按完成情况逐项记录如下）


### 第三轮实际修改

- **弹层统一**：`LandscapeMonitorView.swift` 给右栏和顶部全部弹层加同一边距（上下参照窗口真实安全区 + 10 pt，左右 10 pt）；`TopBarEditPopup`、`RightPopupPanel`、`LutPickerPopup` 统一 `.liquidGlass(cornerRadius: 22)` + 圆角阴影；浅色面板加宽（右栏 152、数值面板 170 / 340 / 350，LUT 名称列 146）。旧 `PopupBackdrop` 黑底已删除。
- **HUD 子菜单**：辅助监看中仅保留「HUD 监看 ›」入口，新增 `hudPopup` 子菜单（‹ 返回、HUD 总开关、每个 HUD 独立开关）；换面板或退出画面页面时回到主菜单。
- **设置顶部**：设置导航改为标准 inline bar 的原生 principal 标签（13 pt 半粗、`fixedSize()`），不再用宽的居中标题槽。
- **删除保护速传**：删除 `Core/ProtectedTransfer.swift` 与项目引用、模型状态/轮询/启动/保存函数、`NikonCamera.prepareProtectedTransfer`、相关 UI 入口、alert、状态提示与测试、权限说明文字。
- **独立闪光灯**：`NikonCamera.flashModeLabel / flashDetails / setFlashMode` 使用 0x500C 描述符读取当前原始值、可写性与机身的全部模式，按 OpenCine `PTPCameraPropertyDecoders.flashMode` 映射 Off / Red-eye / Fill / Slow / Rear / Red-eye slow。模型新增 `flashChoices/flashRaw/flashStatus/setFlashMode`，写后读回、拒绝未提供模式；设置中新增独立「闪光灯」区与选择器，辅助监看的闪光灯开关移除。**没有虚构 Nikon 没有从 OpenCine 取得依据的闪光输出补偿 / 光比属性**。
- **全屏媒体预览**：`LandscapeMediaView.swift` 重写为全屏查看器，在 `ContentView` 根层级展示以覆盖左栏和页面；顶部关闭 / 文件名 / 序号 / 保存与共享按钮，底部上一张 / 下一张。拖动使用 OpenCine `MonitorPhotoPageSwipe` 的阈值（≥ 60 pt 且 |dx| > 1.5|dy|），按卡片顺序切到上一张或下一张；图片 id 变化驱动滑动 + 淡入淡出过渡。模型增加 `mediaPreviewIndex` 与 `stepMediaPreview(_:)`。取代原来的页面内 86% 黑蒙层。
- **验证**：模拟器构建通过；Core 单测 96 项通过（新增 2 项闪光灯模式标签和描述符可选模式 / 拒绝未提供模式测试）。重新截图确认 ISO/快门/连拍面板为圆角悬浮玻璃且有边距、辅助监看保留 HUD 子菜单入口、设置闪光灯区和紧凑标题、全屏媒体预览覆盖整屏。


### 第四轮：媒体三栏布局

- `UI/LandscapeMediaView.swift`：媒体页重排为 `HStack` 三栏：左侧为现有 `pageRail`（页面菜单 画面 / 连拍 / 媒体 / 设置），中间为新建的 `卡槽选择` 列（`slotColumn`，150 pt，`.regularMaterial` 背景与分隔线），右侧为 `图像` 列（`imageArea`）。原页面顶部的横向卡槽胶囊条移除。
- 卡槽栏为每张已插入卡提供至少 52 pt 点击行：卡号、存储卷标签、已用/总容量、剩余张数及青色选中标记；选中调用既有 `selectMediaStorage`，右侧列表仅显示该卡图像。双卡及单卡共用同一布局；无卡/未连接时显示对应空状态。
- 图像栏显示标题 `图像`、`卡 N · X 项`、刷新按钮和 `LazyVGrid` 网格（卡片最小宽度 130 pt，完整文件名可见）；点击照旧进入根级全屏预览。
- 新增 DEBUG-only 多卡多图 fixture（`-debugPage media -debugMediaLibrary`），仅用于模拟器截图，不进入 Release；验证三栏和卡槽行渲染后保留在 Debug 分支内。
- 验证：模拟器 Debug 构建通过；Core 单测 96 项通过；截图确认 左侧菜单｜卡槽选择（两张卡、选中态）｜图像（网格）。更新 ipa 版本见交付文件。


### 第五轮：玻璃可读性、媒体交互修复与菜单态 HUD（1.0.10，build 8）

- **80% 玻璃**：`UI/LandscapeSpec.swift` 的 `MonitorGlass.surfaceOpacity = 0.80`。在 iOS 26 把 `.glassEffect` 放在独立的背景图层上，仅该层使用 `.opacity(0.80)`；不再对整张视图做 opacity，文字和按钮保持完全不透明。旧系统磨砂背景沿用相同透明度。顶栏、底部五个信息块、右栏/顶部全部弹出面板、LUT、放大示波器共用同一修饰器。`Reduce Transparency` 不再覆盖这个用户指定的固定值。
- **文字黑色描边**：新增仅作用于玻璃表面的 `glassTextOutline`，iOS 18+ 用 `TextRenderer` 在原文下方以 `colorMultiply(.black)` 绘制八个 0.4 pt 方向的真实字形轮廓；前一轮的 0.65 pt（Canvas 文本 0.5/0.8 pt）已调细到 0.4 pt（Canvas 0.5/0.35 pt）。原文颜色、布局、可访问性不受影响，非玻璃页面文字不加描边。放大示波器、色温轴等 Canvas 文本也显式绘制黑描边。
- **媒体查看器重复弹出 / 关闭失效 / 无法翻页（根因）**：上一版在 `ContentView` 对 `MediaPreviewOverlay` 使用 `.id(preview.id)`、根部 `.animation(value: mediaPreview?.id)` 并带 move transition；每次换图重建整个模态，导致旧实例残留在新实例上方，手势和关闭按钮命中旧实例。同时 `MediaPreviewOverlay` 持有固定 `preview` 参数值和 `.ignoresSafeArea()` 后未补回真实安全区。
  - 根视图用 `if model.mediaPreview != nil` 呈现一个**没有 id 的稳定查看器实例**，去掉根部按图片 id 的动画；`MediaPreviewOverlay` 只从 `model.mediaPreview` 读取当前图。仅内部图片层 `.id(preview.id)` 做 72 pt 方向偏移 + 淡入淡出，翻页不再重建按钮、不再叠层。关闭先递增读取令牌并清 `mediaPreview`，下一次翻页和旧的异步完成无法再把它弹回。
  - `MonitorModel`：新增 `mediaPreviewRequest` 取消令牌（不复用连接 generation）与只保存当前 + 前后相邻照片的小缓存。快速翻页时队列中过时照片直接丢弃，完整解码过的邻图可瞬时切换；切换卡槽/断开/关闭会取消读取并清缓存。
  - 查看器每边/上下读 key window 的真实 `safeAreaInsets`，黑色画布仍全屏铺底，关闭、分享、保存、序号等顶部控件从刘海/灵动岛侧边内缩，底部上一张/下一张从 Home 指示条抬高；全屏仍覆盖整屏但不侵占安全区。
  - 模拟器验证：DEBUG 启动钩子调用与真实按钮相同的 `stepMediaPreview`/`closeMediaPreview`（非生产逻辑），截图确认 1/3 → 2/3 文件名与序号更新、只显示一个查看器、关闭回到媒体三栏页而非重复弹层。
- **细描边 + 菜单态 HUD**：玻璃描边默认值从 0.65 pt 降至 0.4 pt（8 方向），Canvas 轴标签相应变细；截图确认顶栏、面板、滑块标题仍清晰带黑边。
  - 新增 `Core/MonitorHudPolicy.swift`（纯函数）：HUD 可见 = 用户总开关 && 右侧菜单未打开。`rightOverlayOpen = panel != nil || model.editingField != nil`，由 `chrome()` 使顶部信息条、底部玻璃块、状态徽标、连接提示隐藏；AF 框/分屏线/伪色标尺同步隐藏。构图辅助线（网格/画幅/水平仪等）不属于 HUD，打开构图面板时仍可见，便于查看勾选效果。
  - 打开菜单不修改 `hudEnabled`、不修改各个独立 HUD 开关，也不持久化临时的隐藏；全屏预览黑幕、右侧栏空白区及左侧「画面」再次点击有菜单时都关闭右侧菜单，关闭后由原生派生状态恢复打开前的 HUD 状态（原本手动关闭的 HUD 不会被强行打开）。关闭入口统一 `closeRightOverlay()`。
  - 新增 DEBUG `-debugClosePanelAfter` 仅用于自动截图验证关闭后 HUD 恢复。
- **验证**：模拟器 Debug 构建通过；Core 单测 97 项通过（新增 HUD 临时隐藏/关闭恢复/尊重用户关闭状态测试）；截图确认右栏及顶部数值弹层打开时 HUD 全隐藏、右栏面板与描边、关闭后顶栏与底部 HUD 恢复。截图坐标为模拟器夹具，真机触摸与相机 USB 未验证。


### 第六轮：HUD / 弹出框居中、连拍延迟、连拍速度可见性、卡槽栏宽度

- **下方 HUD 下移**：`UI/LandscapeMonitorView.swift` 底部 HUD 容器 bottom padding 从 `safeArea.bottom + 4` 改为 `safeArea.bottom`（移除额外 4 pt 余量），波形图 / 直方图 / 剩余张数 / 格式 / 麦克风整排向下移动，仍完整留在安全区内，不进入 Home indicator。
- **右侧弹窗居中**：所有右栏弹出框与顶部数值/快门弹窗共用 `popupVerticalInset = max(safeArea.top, safeArea.bottom) + 10`，上下使用同一个值，替代原先不对称的 top = top+10 / bottom = max(12,bottom+10)。无论横屏刘海与 Home indicator 高度是否相等，弹出框的几何中心均等于屏幕水平中心线。
- **连拍进入延迟设置**：设置 → 监看显示 → 新增「连拍」分区。`Slider` 范围 0.01–1.00 秒，步进 0.01 秒，显示两位小数；默认 0.10 秒，修改即写入 `UserDefaults` 键 `shutter.burstPressDelay`，下次启动恢复。
  - 新增 `Core/BurstDelayPolicy.swift` 负责范围、NaN/越界钳制、步进和文案格式化。
  - `MonitorModel.burstPressDelay` 在按下快门（主线程）捕获为本次按压的阈值并传入 `runShutterPress`。首张释放始终立即发出、不延迟；只有持续按住且为连拍驱动模式才追加后续拍摄。修复当首张完成早于延迟阈值时直接结束按压的问题：首张完成后若仍按住，继续等待阈值到达再进入连拍；松手仍立即停止。单次轻点仍只拍一张。
- **只在支持的连拍模式显示连拍速度**：新增 `Core/DriveSpeedAvailability.swift`（仅连续驱动类型且驱动描述符可编辑）。`refreshDriveExtras` 重新整理为 `driveSpeedSelection` 可选返回值，并清空旧 `driveExtras`：当前模式非连拍、描述符不可写、无可选速度或只有单一选项时，`driveExtras` 为空；`TopBarEditPopup` 的双列宽度 / “释放模式”列标题 / 速度设置第二列全部随之消失，只保留基础连拍模式弹窗。不在 C15 等无公开速度控制的模式假定显示。不虚构 PTP 属性：仅使用已经探测到且机身报告可写的速度属性。
- **卡槽栏宽度固定**：`UI/LandscapeMediaView.swift` 卡槽选择栏的 VStack、150 pt 的外框、灰底 `.regularMaterial` 背景、尾部分隔线均显式固定为 150 pt / 1 pt，并裁剪。异步卡槽与容量数据到达前后灰色条宽度不变，仅图像栏占用剩余宽度。
- **验证**：模拟器截图确认新增延迟设置卡片；HUD 在移除 4 pt 额外间距后位于安全区底边；空状态 / 双卡状态卡槽灰栏边界像素一致；右侧构图面板及快门数值弹窗上下对称。Core 单测增至 99 项（含延迟范围钳制、显示格式、连拍速度模式可用性）。真机 USB 行为未验证。


### 第七轮：对焦 C1/C2、HUD 对齐、整体左移、LUT 与右栏重组

- **顶部标签与数值左对齐**：`TopBarCell` 的 label/value 均显式 `multilineTextAlignment(.leading)`、`fixedSize(horizontal:false, vertical:true)`、`frame(maxWidth:.infinity, alignment:.leading)`，不再受短标签隐式居中影响。
- **Wide-C1/C2 对焦修复**：`LiveFrame.Focus.geometry` 原先拒绝 `afWidth > width/2` 或贴边的 AF 框，导致 C1/C2 宽自定义区域整帧 Focus 为 nil（既不显示对焦框，也无法点按移动）。现由 `LiveFrame.validFocusBox` 校验并裁到画面，允许大框/贴边；header 计数为 0 但 slot 0 有有效矩形时也接受；legacy 几何失败时回退到 `NikonLiveMetadata.FocusInfo.boxes[0]` 构造相同坐标几何。`FocusTouchPolicy` 仅允许可移动区域（含宽区域 C1/C2），自动区域/3D/对象跟踪/MF 返回明确提示而不发无效 ChangeAfArea。添加对焦宽区域/贴边及缩放相关单测。
- **整体左移**：`LandscapeMonitorView.previewLeftShift = 14` 从左侧栏外框中扣除，使中央画面及其顶部/底部 HUD、弹层作为整体左移约 14 pt；左栏和右栏保持原宽。截图实测画面左边界从 138 pt 缩至 128 pt，右边界也在 732 pt 附近（pt 值按 3× 物理像素折算），减少左侧空白。
- **LUT 名称**：LutPanel 的 identity 行和 LutPreset.identityName 改「无」，保留同一 identity id 和旧 LUT 选择兼容；更新相关注释和 credits。
- **Log 还原 LUT**：新增 `Core/LogConversionLut.swift`，N-Log 1.0.0（OpenCine NLog.decode）、Log3G10（RED 915-0187 Rev C / OpenCine Log3G10）、Sony S-Log3 inverse OETF + 各自源色域至 Rec.709 矩阵；用 OpenCine MonitorSceneToneMap 锚定 18% 中灰并生成 `nlog-to-rec709.cube`、`log3g10-to-rec709.cube`、`slog3-to-rec709.cube` 三个 33 点 LUT（加入工程资源与 LutPreset .cinema 列表、更新 credits/NOTICE）。验证解析尺寸与中灰映射。标为技术转换 LUT，非厂商创意 LUT/逐机实测校准。
- **右栏重组**：右栏上部从 辅助监看/构图辅助/画幅参考 改为 辅助监看/闪光控制/对焦模式；构图辅助与画幅参考移入辅助监看的子菜单，与 HUD 监看一起在辅助监看卡片左侧显示第二张玻璃卡（卡片垂直居中，同屏幕水平中心线）；右侧原闪光开关设置保留（设置页仍为闪光灯 section），右栏新增可直接选择的 闪光控制 模式列表；对焦模式面板由相机属性描述符提供可选 AF 模式和区域（AF-A/AF-C/AF-S/MF，stills AF-A 编码 5；区域含 Wide-C1/C2 至 Automatic/Single 等），写后读回/失败提示。模型 `refreshFocusControls`/`setFocusChoice` 随 photo/movie 侧切换读取对应地址：照片 FocusMode 0xD061、区域 0xD05D（旧机身 0x501C）；视频 FocusMode 0xD1FA、区域 0xD1F8。
- **水平仪左右纠正**：`CompositionOverlay` 的原 roll 正角度在 y 向下坐标系让视觉右端反而抬高；改为 screenRoll = -roll，负角/正角左右倾斜与机内显示一致，保留文字显示符号。
- **验证**：新增对焦状态和 LUT 测试后 Core 单测 103 项通过；模拟器截图确认左移/顶栏左右对齐、新右栏三项、闪光/对焦填充选项面板、辅助监看左侧的 HUD/构图/画幅子面板；真实相机上的 C1/C2 和 Sony/Nikon 颜色还原需要真机确认。


## 2026-12-19 第八轮（1.0.13 → 1.0.14，build 11 → 12）

- **HUD 上下间距一致、去线**：底部五块 HUD 的容器 bottom padding 改为 `insets.bottom + 6`，与顶栏的 `insets.top + 6` 一致；模拟器 2622×1206 截图量得上下到屏幕边缘约各 6 pt。移除 `LandscapeSpec.LeftRailTabs` 的 trailing 1 pt 竖线，右栏原有的左侧分隔保留。后续按要求将设置 Dock 从 30 pt 调为 36 pt（仅设置顶栏，主画面 HUD 不变）。
- **闪光控制只显示模式**：`LandscapeMonitorView.flashPopup` 只显示机身 `FlashMode` 描述符提供的模式（关闭/防红眼/补充闪光/慢速同步/后帘同步/防红眼慢速同步）；删除说明标题行、当前状态、帮助说明、重读行，不再在菜单内放与模式无关的文字。无答案时只显示一个禁用省略标记；写入结果由实际选中态反馈，错误仍可经 toast/日志查看。
- **对焦双列**：`focusPopup` 为两张并排的纵向滚动选项列，左为对焦模式（AF-A / AF-C / AF-S / MF / AF-F，按活动照片/视频侧机身描述符），右为对焦区域（单点/宽区域 S/L/C1/C2/自动区域等，同样只取可写枚举）。移除标题行、当前值重复、触控提示及重读行。最终复查进一步删除闪光/对焦卡片顶部标题及分隔线：**两个菜单均只在卡片内显示选项**，VoiceOver 保留「选项」标签。
- **连拍速度显示的机型差异**：Nikon Z 30 说明书 d1 仅允许设置低速连拍 CL（1–4 fps）；高速 CH（约 5 fps）、CH+（约 11 fps）不是可调速度。`DriveSpeedAvailability.allowed` 改为只有可编辑且释放模式为 CL（0x8010）才允许探到/显示速度设置第一/第二列；CH/CH+/C15/C30/C120/单张/自拍隐藏。`refreshDriveExtras` 仍要求机身描述符可写并枚举至少两值，没猜造速度。Core 单测增加各模式都不显示。
- **移除读回提示字样**：Model 中所有 `已读回` 及后接实际值、`已写入 · 未读回`、`机身读回`、`机身回报：` 等文案不再进入界面状态；属性写入成功后直接显示当前值，不显示任何附加确认句。Flash/focus popup 也不再有状态文字。错误原因及诊断日志保留。
- **NEF 清晰度与切换**：NEF/NRW 仍通过 OpenCine `NikonRawPreviewLocator` 找最大内嵌 JPEG，但扫描头从 256 KB 增至 1 MB 以容纳更靠后的目录/预览；解码上限 1800 → 4096 px。真实内嵌图质量仍取决于机身；没有在 App 内做 RAW 解码。移除「NEF 内嵌预览 · 完整 RAW 未在 App 内解码」及 NEF 路径的说明/失败长句，仅显示文件名、序号、加载状态；读取失败用简短「无法读取预览」。
- **图片切换过渡**：`MediaPreviewOverlay` 保留上一张已完整显示的 `CGImage` 作为底层，直到新图的完整解码到位（或命中邻图缓存）才以 0.28 s 交叉淡入；异步加载不再先画低分辨率缩略图/空黑，再跳到完整图。缓存翻页也经过同一淡入，根级 Modal 仍只有稳定一个实例；移除固定的 72 pt 反向位移与旧 pageTransition，避免异步加载中重复闪动。移除全屏 chrome 中「左右滑动切换照片」等说明；只保留图标及读取期间「正在读取…」。
- **麦克风调节菜单**：点按底部「麦克风信息」打开右侧原生 Liquid Glass 菜单。`Core/MicrophoneControls.swift` 依据 OpenCine `PTPCameraPropertyDecoders`：录音音量 D0A8、输入灵敏度 4 字节 extended D070、麦克风灵敏度 D0A2、风噪 D0AA。仅打开时读取相机描述符，只列机身报告可写且有枚举/开关范围的属性，点按按枚举顺序提交并重读刷新。D070 通过新 `Ptp.ExtendedProperty`（4/2 字节代码回退、边界与选项数量校验）、`NikonCamera.describeExtended` / `setExtendedProperty` 的 Ex 0x943A / 0x943C 往返。没有提供/只读则不显示假选项；新增 DEBUG `-debugPanelMic` 样本仅用于渲染截图，**不是实机麦克风能力证明**。
- **Log LUT 短名**：`LutPreset.all` 的前三个内置条目的短名与标签显示为原始空间 `N-Log`、`Log3G10`、`S-Log3`，不再在名称上显示「→ Rec.709」；`LogConversionLut.title` 与测试同步。实际技术转换目标 Rec.709 在说明/credits 解释，不改变此前 cube 内容与换算。
- **设置顶栏**：改为 `.toolbar(.hidden, for: .navigationBar)` + 固定 `.safeAreaInset(edge: .top)` 的 36 pt Dock：标题「设置」19 pt semibold 居中，右侧原生「完成」按钮 44 pt 最小点击范围；比系统默认约 44 pt 矮但比初稿 30 pt 更舒展。背景完全不透明并处理 List 的顶部安全区，从滚动区外预留，不让设置行从标题背后透出或遮挡。
- **最终复查及复打包**：去掉闪光/对焦卡片标题及分隔线（choices-only）；媒体淡入每个 id/loading 变化先使旧回调失效，避免快速滑动时清掉当前保留图。设置 Dock 在 30 pt 基础上加大到 36 pt、Done 最小点击区 44 pt（1.0.14, build 12）。
- **验证**：Core 104 项通过（补 D070 扩展描述符可写/枚举/范围/只读/错码/截断与 D0A2 标签测试；连拍模式门控更新；LUT 短名更新）；模拟器 Debug build 通过。截图确认顶部与底部 HUD 到边缘同距、左栏右侧无竖线、右栏仅选项/对焦两列、麦克风样本菜单、36 pt 设置标题区遮盖正确、3 张媒体 1/3→3/3 正常切换且不重复弹窗。硬件 USB、真实 NEF 质量、麦克风写入、真机连拍需实测，**未验证**。


## 2026-12-19 第九轮：照片快门 RAW → 当前 LUT → JPEG → 相册；HUD 对称边距（最终 1.0.19，build 17；用户样本验证追加如下）

- **底部 HUD 真正下移**：`LandscapeMonitorView.chrome` 的底部 padding 由 `insets.bottom + 6` 改为 `insets.top + 6`，与顶部信息栏的 `insets.top + 6` 相同——按**物理屏幕边缘**而非底部安全区对齐。模拟器 2622×1206 截图量得顶部亮边 y≈18–20，新底部亮边 y≈1185–1187，距底约 18–21 px（约 6–7 pt）；此前底边 y≈1126 下移约 20 pt。下排现靠近 Home 指示区，只为完成用户要求的等距。设置 Dock 36 pt 保持；上轮闪光/对焦纯选项卡片、麦克风菜单等沿用。
- **照片快门完全替换**：`MonitorModel.shutterTapped` 在照片模式调用 `captureGradedRawToPhotos()`，旧的直发拍一张、按住连拍或直接将取景帧写成成片路径已移除；新流程仅通过内部底层 `capture()` 单帧触发，不调用 `saveMonitorFrame`。视频模式仍调用原 `startMovie/stopMovie`，录制按钮结构保持原白色实心圆/录制红块；**没有修改录像开始/停止逻辑**（新导出进度视觉只作用于照片模式）。移除 `ShutterMode`、`burstHolding`、`ShutterHoldState.swift`、`BurstDelayPolicy.swift`、旧的 press/release/burst loop、`MonitorModel.runShutterPress` 等完整链；移除旧 `capture()` wrapper、NikonCamera `beginBurstBracket/endBurstBracket`（连拍远程上限/模式恢复专用，无其他调用）。释放模式设置仍保留，仅作为机身参数；照片快门不执行连拍。
- **新照片事务**（`UI/MonitorModel.swift`）：主线程校验并独占 busy → worker 读全部对象句柄基线 → 读画质 0x5004 与释放模式 0x5013。若当前不是 RAW-only (7)，仅当相机可写且枚举了 7 才临时切换；若当前不是单张 (1)，仅当可写且枚举 1 才临时切换，并逐项回读确认。失败/断开时恢复（断开时由机身持有其状态，不盲写）。完成后先恢复原释放模式、再恢复原画质；原文 JPEG / RAW+JPEG 模式不会保留成 RAW-only。单帧发送 `capture()`（OpenCine `StillCapturePolicy`），只轮询 `DeviceReady` 完成，无自动重发不确定的释放；超时停止等待但不补拍。
- **新 RAW 与下载**：新的 `Core/RawPhotoExport.swift` 策略：只接受早先基线中不存在的句柄、对象名 .NEF/.NRW、非视频且大小有效；多卡使用不筛选的全卡句柄列表作同一基线，避免过滤列表瞬时失败把旧图当新图。忽略旧文件/JPEG 配对图；轮询新 RAW 的元数据，最多 90 s，确认后才按对象信息**完整字节传输**（非 1 MB TIFF 头、非内嵌 JPEG）。`Ptp.ObjectInfo` 加入 `.NRW` MIME。完整字节数与 `info.size` 严格匹配，失败只重试同一新对象的下载（最多 3 次），不重按快门。该流程不依赖 `ObjectAdded` 事件（与 OpenCine `NikonStillReview` 的 listing diff 原则一致）。
- **真正 RAW 解码而非预览**：`MonitorModel.decodeRawNef` 用 Apple 原生 `CIRAWFilter(imageURL:)`、`.isDraftModeEnabled = false`、scaleFactor=1，从 sensor RAW 解出全尺寸 RGB；不调用 ImageIO 缩略图作为回退。若 iPhone 无该机身/压缩格式的 RAW 支持，则报「这台 iPhone 无法解码该 RAW」；RAW 仍留在机身卡，不能以预览或取景截图冒充成功。解码还校验全尺寸原生像素范围与非全黑内容；不支持/损坏 RAW 不写宣称为成片的黑图。若 iPhone 无该机身/压缩格式的 RAW 支持，则报「这台 iPhone 无法解码该 RAW」；RAW 仍留在机身卡，不能以预览或取景截图冒充成功。Apple 公开支持名单列 Nikon Z30（iOS 26 起）。**实际尝试过的公开 Z5II NEF 夹具仅成功下载到 7.6 MB / 8.875 MB，文件不完整；在本机 macOS 的原生滤镜验证得到 4032×4032 但全黑，App 导出同样为全黑；不完整夹具的全黑输出被新增校验拦截，未作为有效成片或兼容性成功证据。**原生 RAW 解码与完整导出循环尚待完整合法夹具和实机验证。
- **当前 LUT 与导出**：按下时捕获当前 LUT、强度与启用状态；「无」/0 强度导出原解码图。监视器“原画对比”分屏不是照片属性，成片全景应用所选强度。新 `MonitorRenderer.render(cgImage:lut:strength:)`（同 MonitorEffects.metal 的 monitorEffectsKernel 及 padded atlas，直接输出与解码 RAW 同尺寸，关掉取景 zebra/peaking/false-color，不做屏幕缩放/加叠加）。输出 JPEG 0.95，命名 `<相机文件名>_LUT.jpg`，经现有 PHPhotoLibrary 授权路径入系统相册，只有写成功才显示已保存；文件临时落在 app tmp，defer 清理。失败不会把静帧保存到相册。单独“存帧”入口仍存在（辅助监看/设置）；**照片键不再调用它**。
- **进度反馈**：`@Published photoExportStage` (idle/preparing/releasing/waitingFile/downloading/decoding/applyingLut/saving/saved/failed)，简单底部/顶部芯片在照片模式下显示「正在…」和明确失败原因，导出期间相机快门呈 busy，不能重复触发。视频仍同一 busy 门控。**未实机验证**：真实相机 RAW 传输、Z30 压缩 RAW 在 iPhone 上的解码耗时/兼容性、临时画质/释放模式恢复、麦克风写入都需用户上机确认；当前完成到代码、Core 策略单测、模拟器 UI/截图、Release 编译和 ipa，不能把模拟器静帧或 Z5II NEF 宿主片段当实机 Z30 验证。
- **验证**：Core 100 项通过（移走 8 项已删长按状态/延迟测试，新增 RAW-only 需可写枚举、单张选择、基线与新对象识别、NEF/NRW、完整字节数、无/有 LUT和导出命名等）；模拟器截图确认底部 HUD 到物理屏幕边距与顶栏相同、设置页开头不再有连拍延迟、调试导出状态芯片正常；Debug 与 Release 编译通过；无真实 Nikon USB 测试。

## 补充验证：用户提供 Z52_1183.NEF（最终版 1.0.19，build 17）

- 使用用户指定文件 `/Volumes/WD1000-1/融媒体/26.12.17/Z52_1183.NEF`：31,468,742 bytes，Nikon Z5II（固件 1.01.20），MD5 `934ccd93077af56e1ac92a5b9719438c`；验证前后未修改原文件。此前下载的公开夹具不完整，其黑色输出未作为成功证据，已被 blank 校验拦截。
- 实际用 App 的 `MonitorModel.decodeRawNef`（Apple `CIRAWFilter` 原生解码，draft off、scale 1）解码该 NEF，得到 **6048×4032**。随后用 App 的 `MonitorRenderer.render`（与监看同一 33 点 N-Log→Rec.709 LUT 和 Metal kernel，无屏幕缩放/监视器叠加）导出 **6048×4032 RGB JPEG，2,809,101 bytes**。用 Pillow 可完整打开（`FF D8 FF` JPEG 头），RGB 三通道均值约 **188.8 / 176.2 / 154.9**、标准差约 **99.0 / 97.7 / 107.2**，并非全黑；查看成片预览可辨认舞台上的人物与背景文字，确为场景照片而不是取景 UI。
- 用同一文件额外原生解码、不套 LUT、不重采样地导出对照 JPEG（3.0 MB，6048×4032）。三通道均值约 **174.3 / 163.9 / 155.1**，与套 LUT 成片逐像素平均绝对差约 **R19.4 / G18.4 / B20.1**（最大值 R158/G176/B155），说明成片确实经过当前 LUT，不是把原片改名。
- 产物保持在 `build/validation/`：`Z52_1183_LUT.jpg`（App 实际导出原文件）、`Z52_1183_native.jpg`（原生未套 LUT 对照）、`Z52_1183_LUT_preview.jpg`（从成片等比缩小的展示预览）。此验证覆盖**用户真实 NEF 解码 → Metal LUT → JPEG**；不覆盖 USB 拍摄/完整下载、机内画质/释放模式切换恢复、相册权限写入或不同 RAW 压缩，亦不是 Z30 实机验证。


## 2026-12-19 第十轮：EXIF、视频模式连接、示波器玻璃外框、保存提示自动消失、卡槽底块（最终 1.0.20，build 18）

- **保存照片的 EXIF**：新增 `Core/PhotoExif.swift`，从刚下载的 NEF 读取相机原始 TIFF/Exif/ExifAux/IPTC/GPS 标签并随 LUT 后的 JPEG 写入。保留相机厂牌/型号、曝光时间、光圈、ISO、焦距/35mm 等效、镜头型号/序列号、机身序列号、原始拍摄日期/小秒、测光/闪光/白平衡/曝光程序等；排除 CFA/Compression/Photometric/FileSource/SceneType/MakerNote 等 RAW 专属标签；不从界面读数猜补。Software 为明确的 `Nikon Monitor <version>`，UserComment 写明本 App 原生 RAW 解码/LUT/JPEG 导出并标注原机身固件，保留 Artist/IPTC/GPS（原文件有则复制）。写入后回读校验厂牌/型号、原始日期、Software、来源注释，否则不宣称保存。实际用用户 `Z52_1183.NEF` 重跑 App 同一路径：**6048×4032 JPEG，2,813,298 bytes**（无 EXIF 时 2,809,101 bytes）；实读 `NIKON CORPORATION`、`NIKON Z5_2`、`2026:12:17 17:08:56`、`1/80`、`f/4`、ISO 1000、34.5mm（等效 34mm）、`NIKKOR Z 24-70mm f/4 S`、镜头/机身序列号、Artist/IPTC、Software、+08:00 时区。源 NEF MD5 仍为 `934ccd93077af56e1ac92a5b9719438c`。模拟器授予 photos 与 photos-add 后，经同一 PhotoKit 路径保存成功：DCIM/IMG_0007.JPG 与导出文件字节一致。`build/validation/Z52_1183_LUT.jpg` 已更新为带 EXIF 成片。
- **视频模式连接**：`NikonCamera.startLive` 在非显式远程请求前直接 raw 读取 LiveViewSelector(0xD1A6) 及 MovieProhibit(0xD0A4) bit 13；拨杆在视频时不再请求 `CAMERA_MODE[0]`，改请求 OpenCine 所述远程控制 `CAMERA_MODE[1]` 再启动 LiveView。保留 CAMERA_MODE 能力门控；无模式信号沿用原路径；首次 PC 请求遇 A003/Busy 也回退；手动重试仍按 lever 判断，不只依赖 `controlMode`。不把模式探针限制在广告属性集里，因为当部分尼康机身的 GetDeviceInfo 遗漏时，raw GET_PROP 仍可返回。Core 新增真实 wire 顺序断言：视频 lever → GET_PROP(selector) → GET_PROP(movieProhibit) → CAMERA_MODE[1] → LIVE_START，且无 CAMERA_MODE[0]。**这是协议逻辑/离线模拟 PTP 测试修复，视频模式真机 USB 连接仍未验证。**
- **放大示波器液态玻璃外框**：根因不是单纯 padding：`.liquidGlass` 挂在含全屏 `Color.clear` 命中层的 `EnlargedScopeView`，原生 glassEffect 按近全屏 proposal 绘制而罩住全屏。重构为外层透明 ZStack 仅负责点击关闭，原生 `.liquidGlass(tint: cornerRadius:18)` 直接挂到有界 364 pt 图表卡片 VStack；内边距 8×6 pt，去掉旧额外 14×8 pt 外 rim 及额外 8 pt padding。截图确认直方图、波形图两张玻璃卡片均只包住各自内容，不再罩整屏。
- **保存成功提示自动消失**：`announcePhotoSaved` 统一先显示 `.saved` 后 3.5 秒回 `.idle`；`photoSavedDismissToken` 在开始导出/模式切换/重置/新提示/失败时递增，旧计时器不会抹掉新提示。实际保存成功和 DEBUG 同路径使用同一机制；截图核对横幅出现后约 4 秒自动消失、主画面恢复干净。
- **卡槽选择栏底端黑块**：`LandscapeMediaView.slotColumn` 的 `.regularMaterial` 背景原先止于底部安全区高度，留下页面底色长方块。改为显式负 bottom padding + ignoresSafeArea 将 material 与右侧细线覆盖到物理底部，文字/卡槽按原安全区。截图像素核对最底部 y≈1204 槽列为 material 灰 (30,30,33)，相邻图像区保持 (11,13,16)，不再截断。
- **验证**：Core 101 项通过（新增视频模式握手回归测试）；真实 NEF→原生解码→LUT→带 EXIF JPEG 验证通过并成功写入模拟器相册（已验证导出文件与相册副本字节一致）；示波器两类截图、提示自动消失截图、卡槽底部截图；最终 Debug/Release 编译及 ipa 打包。**无真实 Nikon USB 硬件测试**：视频模式连接、USB RAW 下载/相机模式恢复等真机行为仍需上机确认，不能将模拟器/离线 PTP 测试当作真机确认。

## 2026-12-19 第十一轮：优化 README 并加入真实 App 截图（最终 1.0.22，build 20）

- **README 重构**：按「简介 → 截图 → 功能 → 安装 → 使用 → 已知限制 → 常见问题 → 来源 → 文档与开发 → 反馈」重新组织，增加 Release / iOS / 技术栈徽章与目录表；删掉末尾堆积的 v1.0.7–v1.0.15 历史段落，改为链接 `CHANGE_LOG.md`。
- **新增 `docs/screenshots/`**：5 张来自 App 实际运行的模拟器截图（`main`、`histogram`、`waveform`、`lut`、`media`），由 simctl 以 2622×1206 原图截取后转为 1600×736 JPEG。截图使用既有 DEBUG 启动钩子 `-debugFakeFrame`、`-debugScope`、`-debugPage media -debugMediaLibrary`，展示的是 App 内置示例静帧，**未连接相机**——README 图和说明中均已明确标注；不使用合成 / 绘图素材。
- **媒体截图夹具**：`MonitorModel.debugSeedMediaLibrary` 的对象大小原固定 2048 字节，媒体截图每项显示 0.0 MB；现给 8 张示例文件（7 JPG + 1 NEF）设置 6.6–30.0 MB 的示例大小（仅 `#if DEBUG` 截图夹具，不进入 Release），并重截 `media.jpg`。
- **仅 DEBUG 截图入口**：`UI/LandscapeMonitorView.swift` 的 onAppear 调试块新增 `-debugPanelLut`（直接打开 LUT 面板）用于 `lut.jpg` 截图；位于 `#if DEBUG` 内，不进入 Release。
- **修正过时说明**：内置 LUT 数从「43 款」更正为「46 款（43 款风格 + 3 款 Log 还原）」，与 `LutPreset.all` 和 46 个 .cube 资源一致；删除早已移除的「2× 放大 / 双击放大」与相册「Z30 监看」的旧说法；补充 RAW 导出 EXIF、对焦模式 / 区域、闪光灯、HUD 独立开关、陀螺仪记录、NEF 内嵌预览等说明；增加文档与代码目录索引。
- **验证**：Core 101 项检查通过；模拟器 Debug 构建并安装到 iPhone 18 Pro（iOS 27.2）模拟器后逐张截图核对；`./package_ipa.sh` 打包 1.0.22 (build 20) 并交付 iCloud。
