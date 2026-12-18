# Nikon Monitor · 相机通信接口文档

> 代码基线：提交 `9c961f3`（回退到改名前，版本 1.0.4）
> 适用固件：尼康 Z 系列（以 Z5II 为主要测试机型）
> 本文中所有码值均直接取自项目源码，与实现一一对应。

---

## 1. 概述

本项目通过 **USB 数据线** 使用 **PTP（Picture Transfer Protocol，ISO 15740）** 与尼康相机通信，并在标准 PTP 之上使用 **尼康厂商扩展操作码**（`0x9xxx`）实现实时取景、遥控拍摄、录像控制等专有功能。

**关于"接口地址"**：PTP 协议不存在传统意义上的 URL 式地址。与相机通信时使用的"地址"是以下三类数值码：

| 类别 | 作用 | 示例 |
| --- | --- | --- |
| **操作码**（Opcode） | 告诉相机"要做什么" | `0x9203` = 取一帧实时取景画面 |
| **属性码**（Property Code） | 告诉相机"读写哪个参数" | `0x500D` = 快门速度 |
| **响应码**（Response Code） | 相机返回"执行结果" | `0x2001` = 成功 |

本文档按用途列出项目使用的全部码值。

---

## 2. 传输层（iOS 平台接口）

iOS 不向第三方 App 开放 USB bulk 端点，因此项目使用 Apple 的 **ImageCaptureCore** 框架作为唯一通道：

| iOS API | 用途 | 源文件 |
| --- | --- | --- |
| `ICDeviceBrowser()` | 创建设备浏览器，发现 USB 相机 | `Transport/ICPtpTransport.swift` |
| `browsedDeviceTypeMask` | 限定只发现 USB 本地相机（`camera \| local`） | 同上 |
| `controlAuthorizationStatus` / `requestControlAuthorization` | 请求"控制相机"的系统授权 | 同上 |
| `resetControlAuthorization` | 被拒后重置授权以重新弹窗 | 同上 |
| `ICCameraDevice.requestOpenSession` | 打开 PTP 会话（系统代发 OpenSession） | `ICDeviceConnection.open` |
| `ICCameraDevice.requestCloseSession` | 关闭会话 | `ICDeviceConnection.closeSession` |
| `ICCameraDevice.requestSendPTPCommand` | **发送任意 PTP 容器**——所有操作码最终都经此发出 | `ICPtpTransport.transact` |
| `ICCameraDevice.ptpEventHandler` | 接收相机主动上报的 PTP 事件 | 同上 |

**关键约束**：`requestOpenSession` 已代为打开会话，因此应用层的 `PtpSession` 以 `usesExternalSession = true` 运行，**不再自行发送 `OpenSession`**，否则相机会回 `0x201E SessionAlreadyOpened`。

**权限要求**：`Info.plist` 必须包含 `NSCameraUsageDescription`，否则系统直接返回拒绝且不弹窗。

---

## 3. 操作码（Opcode）

### 3.1 标准 PTP 操作（`0x1xxx`）

| 操作码 | 名称 | 用途 |
| --- | --- | --- |
| `0x1001` | GetDeviceInfo | 读取机身型号、支持的操作与属性列表 |
| `0x1002` | OpenSession | 打开会话（**本应用不发送**，见第 2 节） |
| `0x1003` | CloseSession | 关闭会话（**本应用不发送**） |
| `0x1004` | GetStorageIDs | 获取存储卡 ID 列表 |
| `0x1005` | GetStorageInfo | 获取存储卡容量（剩余 / 总量） |
| `0x1007` | GetObjectHandles | 列出存储卡上的对象句柄 |
| `0x1008` | GetObjectInfo | 读取单个对象的元数据 |
| `0x1009` | GetObject | 下载整个对象（文件） |
| `0x100A` | GetThumb | 获取缩略图 |
| `0x1014` | GetDevicePropDesc | 读取属性描述符（类型 / 范围 / 可选值） |
| `0x1015` | GetDevicePropValue | 读取属性当前值 |
| `0x1016` | SetDevicePropValue | 写入属性值 |
| `0x100E` | ResetDevicePropValue | 重置属性为默认值（进入应用模式前调用） |
| `0x101B` | GetPartialObject | 分段下载对象（断点续传） |

### 3.2 尼康厂商操作（`0x9xxx`）

#### 实时取景

| 操作码 | 名称 | 用途 |
| --- | --- | --- |
| `0x9201` | StartLiveView | 启动实时取景 |
| `0x9202` | EndLiveView | 结束实时取景 |
| `0x9203` | GetLiveViewImage | **取一帧实时取景 JPEG**（主循环核心） |
| `0x9205` | ChangeAfArea | 指定对焦点位置（触控对焦） |

#### 拍摄与录像

| 操作码 | 名称 | 用途 |
| --- | --- | --- |
| `0x9207` | CaptureCard | 释放快门（存卡拍摄） |
| `0x920C` | TerminateCapture | 终止长曝光 / 连拍（已拍帧保留） |
| `0x920A` | StartMovie | 开始录像 |
| `0x920B` | EndMovie | 结束录像 |

#### 模式与状态

| 操作码 | 名称 | 用途 |
| --- | --- | --- |
| `0x90C2` | ChangeCameraMode | 切换相机工作模式 |
| `0x9435` | ChangeApplicationMode | **进入应用 / 控制模式**（参数写入与遥控录像的前提） |
| `0x90C8` | GetDeviceReady | 查询相机是否就绪 |
| `0x90CA` | GetVendorPropNames | 获取厂商属性名列表 |
| `0x90C7` | GetEvent | 主动拉取事件 |

#### 文件与存储

| 操作码 | 名称 | 用途 |
| --- | --- | --- |
| `0x9209` | GetVendorStorageIDs | 尼康专有存储卡 ID（应用模式下标准 `0x1004` 返回占位 ID，故优先用此码） |
| `0x9421` | GetObjectSize | 获取对象大小 |
| `0x9428` | GetLiveViewImageEx | 取帧（扩展版） |
| `0x9431` | GetPartialObjectEx | 分段下载（扩展版，大文件用） |

#### 优化校准与扩展属性

| 操作码 | 名称 | 用途 |
| --- | --- | --- |
| `0x90CC` | GetPicCtrlData | 读取单个优化校准数据 |
| `0x9443` | GetPicCtrlDataList | 读取全部已注册优化校准名称 |
| `0x943A` | GetDevicePropDescEx | 4 字节扩展属性的描述符 |
| `0x943B` | GetDevicePropValueEx | 读取 4 字节扩展属性 |
| `0x943C` | SetDevicePropValueEx | 写入 4 字节扩展属性 |

---

## 4. 属性码（Device Property Code）

### 4.1 照片 / 视频模式通用

| 属性码 | 名称 | 说明 |
| --- | --- | --- |
| `0x5001` | BatteryLevel | 电池电量 |
| `0x5004` | ImageQuality | 画质 |
| `0x5005` | WhiteBalance（照片） | 白平衡模式 |
| `0x5007` | FNumber | 光圈 |
| `0x5008` | FocalLength | 焦距（mm） |
| `0x500B` | ExposureMeteringMode | 测光模式 |
| `0x500C` | FlashMode | 闪光灯（`0x0002` 关 / `0x8010` 前帘同步 / `0x0001` 自动） |
| `0x500D` | ExposureTime | 快门速度 |
| `0x500E` | ExposureProgramMode | 模式（P / A / S / M） |
| `0x500F` | ISO | 感光度 |
| `0x5010` | ExposureBiasCompensation | 曝光补偿 |
| `0x5013` | StillCaptureMode | 释放模式（单拍 / 连拍 / 自拍） |
| `0x5018` | BurstNumber | 连拍张数 |
| `0x5019` | BurstInterval | 连拍间隔（速度） |
| `0x501C` | FocusMeteringMode | 对焦区域模式 |

### 4.2 尼康厂商属性

| 属性码 | 名称 | 说明 |
| --- | --- | --- |
| `0xD030` | CropArea | 画幅裁切 |
| `0xD054` | AutoISO | 自动 ISO（照片） |
| `0xD061` | FocusMode | 对焦模式（照片） |
| `0xD068` | 连拍速度（低速） | 尼康自定义连拍属性 |
| `0xD069` | 连拍张数（尼康） | `0x5018` 不可写时的备用码 |
| `0xD1B4` | 连拍附加属性 | 探测连拍扩展设置时读取 |
| `0xD100` | ExposureTime（精确） | 快门速度精确值 |
| `0xD138` | VR | 防抖开关 |
| `0xD14E` | ActiveDLighting | 动态 D-Lighting |
| `0xD15E` | 自然自动白平衡微调 | — |
| `0xD186` | 连拍速度（高速） | 自定义连拍属性 |
| `0xD1A2` | LiveViewStatus | 实时取景状态 |
| `0xD1A4` | LiveViewProhibition | 实时取景禁止条件（位域） |
| `0xD1A6` | LiveViewSelector | **机身照片 / 视频拨杆**（`0` 照片 / `1` 视频） |
| `0xD1F0` | ApplicationMode | 应用模式（照片 / 视频） |
| `0xD1F1` | RemainingShots | 剩余可拍张数 |
| `0xD200` | ActivePicCtrlItem | 优化校准（照片） |
| `0xD315` | 静音拍摄 | — |

### 4.3 视频模式专用（照片模式用标准码，视频模式用 `0xD1xx`~`0xD2xx`）

| 属性码 | 名称 | 对应的照片模式码 |
| --- | --- | --- |
| `0xD0A0` | MovieRecordScreenSize | —（8 字节：宽 / 高 / 帧率） |
| `0xD0A4` | MovieProhibitCondition | 录像禁止条件（位域；bit 10 = 正在录像） |
| `0xD0AD` | MovieAutoISO | `0xD054` |
| `0xD0AF` | MovieFileType | —（编码 / 位深 / 容器） |
| `0xD1A8` | MovieExposureTime | `0x500D` |
| `0xD1A9` | MovieFNumber | `0x5007` |
| `0xD1AA` | MovieISO | `0x500F` |
| `0xD1AB` | MovieExposureComp | `0x5010` |
| `0xD1AF` | MovieMeteringMode | `0x500B` |
| `0xD1F8` | MovieFocusMeteringMode | `0x501C` |
| `0xD1F9` | MovieVR | `0xD138` |
| `0xD1FA` | MovieFocusMode | `0xD061` |
| `0xD20F` | MovieCropArea | `0xD030` |
| `0xD237` | MovieActivePicCtrlItem | `0xD200` |
| `0xD23A` | MovieWhiteBalance | `0x5005` |
| `0xD23B` | MovieActiveDLighting | `0xD14E` |

### 4.4 白平衡色温与微调

| 属性码 | 名称 | 说明 |
| --- | --- | --- |
| `0xD01E` | WhiteBalanceColorTemperature | 色温 K 值（照片） |
| `0xD21A` | MovieWbColorTemp | 色温 K 值（视频） |

**白平衡微调**（线格式：`UInt16`，值为 `row × 100 + column × 2`，`612` = 中性）：

| 白平衡模式 | 照片模式微调码 | 视频模式微调码 |
| --- | --- | --- |
| 自动 `0x0002` | `0xD017` | `0xD212` |
| 白炽灯 `0x0006` | `0xD018` | `0xD213` |
| 荧光灯 `0x0005` | `0xD019` | `0xD215` |
| 晴天 `0x0004` | `0xD01A` | `0xD216` |
| 闪光灯 `0x0007` | `0xD01B` | — |
| 阴天 `0x8010` | `0xD01C` | `0xD218` |
| 阴影 `0x8011` | `0xD01D` | `0xD219` |
| 色温 `0x8012` | `0xD150` | `0xD21B` |
| 自然自动 `0x8016` | `0xD15E` | `0xD23C` |

### 4.5 扩展属性（4 字节，`0x0001_Dxxx`）

经 `0x943A / 0x943B / 0x943C` 读写，用于色调模式：

| 属性码 | 名称 | 值 |
| --- | --- | --- |
| `0x0001D000` | ProRes 色调模式 | `0` SDR · `1` N-Log · `2` HLG |
| `0x0001D001` | H.265 10-bit 色调模式 | 同上 |
| `0x0001D01C` | ToneMode（照片） | 同上 |
| `0x0001D028` | N-RAW 12-bit 色调模式 | 同上 |
| `0x0001D029` | ProRes RAW HQ 色调模式 | 同上 |

---

## 5. 事件码（相机主动上报）

| 事件码 | 名称 | 用途 |
| --- | --- | --- |
| `0x4002` | ObjectAdded | 有新对象（照片 / 视频写入） |
| `0x4003` | ObjectRemoved | 对象被删除 |
| `0x4006` | DevicePropChanged | 属性值变化（触发读数刷新） |
| `0x4007` | ObjectInfoChanged | 对象元数据变化 |
| `0xC105` | 录像已停止 | 尼康专有事件 |
| `0xC108` | 录像已停止（备用） | 尼康专有事件 |
| `0xC10A` | 录像已开始 | 尼康专有事件 |

事件通过 `ptpEventHandler` 到达，重新封装为 type-4 容器，在下一次读取时注入。

---

## 6. 响应码（相机返回）

| 响应码 | 含义 |
| --- | --- |
| `0x2001` | **OK** —— 操作成功 |
| `0x2005` | OperationNotSupported —— 相机不支持此操作 |
| `0x2007` | DataTransferIncomplete —— 数据传输不完整 |
| `0x2008` | InvalidStorageID —— 无效的存储卡 |
| `0x2009` | InvalidObjectHandle —— 相机没有此文件 |
| `0x200A` | InvalidDevicePropCode —— 相机不支持此属性 |
| `0x200D` | StoreWriteProtected —— 存储卡写保护 |
| `0x200E` | StoreFull —— 存储空间不足 |
| `0x200F` | AccessDenied —— 当前模式或设置不允许 |
| `0x2019` | **DeviceBusy** —— 相机忙（可重试） |
| `0x201B` | InvalidDevicePropValue —— 属性值格式不被接受 |
| `0x201C` | InvalidDevicePropValue —— 机身不接受此参数值 |
| `0x201D` | InvalidDevicePropFormat —— 参数不受支持 |
| `0x201E` | SessionAlreadyOpened —— 会话已打开 |
| `0x201F` | TransactionCanceled —— 传输已取消 |
| `0xA003` | 相机处于远程控制模式 |
| `0xA004` | 相机当前状态不允许（检查拨杆 / 机身提示） |
| `0xA00B` | 相机尚未进入实时取景 |
| `0xA00C` | 相机取景无法放大 |

**容错策略**：`0x2019 DeviceBusy` 与 `0xA004` 会自动重试（间隔 0.09 s、0.18 s，最多 3 次）；其余响应码立即报错。

---

## 7. 关键数据格式

### 7.1 实时取景帧

`GetLiveViewImage (0x9203)` 返回的数据 = **尼康取景头（大端）** + **JPEG 图像**。

- 取景头包含对焦框坐标等信息，由 `LiveFrame.focusGeometry` 解析，用于把 iPhone 上的触控位置映射到相机的对焦区域。
- 应用先定位 JPEG 的结束标记 `FF D9`，之前的部分即为取景头。

### 7.2 视频规格（`0xD0A0` MovieRecordScreenSize，8 字节）

| 位段 | 含义 |
| --- | --- |
| 48–63 | 宽度（像素） |
| 32–47 | 高度（像素） |
| 16–23 | 帧率 |

### 7.3 视频文件格式（`0xD0AF` MovieFileType）

按字节打包：`[未使用 u8][编码 u8][位深 u8][容器 u8]`。例：`0x0001_0A00` = H.265、10-bit、MOV。

### 7.4 录像禁止条件（`0xD0A4` MovieProhibitCondition，位域）

| 位 | 含义 |
| --- | --- |
| 10 | **已经在录像**（用于同步录像状态） |
| 13 | 实时取景选择器不在视频（= 照片模式） |
| 14 | 未进入应用模式 |
| 18 | 序列错误 |
| 19 | 镜头警告 |
| 20 | 编码需要高速卡 |

---

## 8. 典型通信流程

### 8.1 连接与监看

```
requestControlAuthorization          → 系统授权（首次）
ICDeviceBrowser.start()              → 发现相机
requestOpenSession                   → 打开会话（系统代发 OpenSession）
GetDeviceInfo            0x1001      → 读取机型与能力
ChangeApplicationMode    0x9435      → 进入控制模式
StartLiveView            0x9201      → 启动取景
┌─ GetLiveViewImage      0x9203      → 取一帧（循环，上限 60 fps）
│  GetDevicePropValue    0x1015      → 分摊读取机身参数
└─ （事件 0x4006 到达 → 刷新对应读数）
```

### 8.2 触控对焦

```
ChangeAfArea             0x9205      → 发送归一化后的对焦坐标
```

### 8.3 拍照 / 录像

```
拍照：CaptureCard        0x9207      → 释放快门（按住连拍时持续发送）
      TerminateCapture   0x920C      → 中止连拍
录像：StartMovie         0x920A      → 开始
      EndMovie          0x920B      → 结束
      事件 0xC10A / 0xC108            → 状态同步
```

---

## 9. 安全约束

以下行为在代码中是硬性约束，任何修改都不得破坏：

1. **断线、后台释放、关闭监看时，不发送 `EndLiveView` / `EndMovie` / 模式切换指令**——录像状态以机身为准。
2. **拍照指令在模糊失败后绝不自动重试**。
3. **所有尼康厂商操作均先检查机身声明的能力**（`GetDeviceInfo` 返回的操作列表），未声明则不发送。
4. **传输或容器失步立即释放连接**，不继续发送拍摄命令。
5. **解析严格检查容器长度、事务号、操作码、数组与字符串边界**。

---

## 10. 源文件索引

| 文件 | 内容 |
| --- | --- |
| `Z30Monitor/Core/Ptp.swift` | 全部操作码、属性码常量；容器编解码；游标；DeviceInfo / Property / ObjectInfo 解析 |
| `Z30Monitor/Core/PtpSession.swift` | 单 worker 事务循环；短读、连续容器、事件注入 |
| `Z30Monitor/Core/NikonCamera.swift` | 能力门控的尼康操作（监看 / 对焦 / 拍照 / 录像 / 属性 / 事件） |
| `Z30Monitor/Core/LiveFrame.swift` | 取景帧解析（JPEG 切片 + 尼康取景头） |
| `Z30Monitor/Core/CameraReadout.swift` | 机身参数中文解码（23 项） |
| `Z30Monitor/Core/MonitorProbe.swift` | 读数轮询（事件驱动 + 稳态降频） |
| `Z30Monitor/Core/NikonWhiteBalanceTint.swift` | 白平衡微调线格式 |
| `Z30Monitor/Core/NikonPictureControlNames.swift` | 优化校准名称读取 |
| `Z30Monitor/Transport/ICPtpTransport.swift` | ImageCaptureCore ↔ PtpSession 桥接；设备发现；会话 |

---

*本文档由源码直接整理，码值与实现一一对应。修改协议相关代码后请同步更新。*
