# LiveTether

**富士 X 系列相机 ↔ iPhone，USB-C 有线联机；拍完直接进相册，还能让机身重新渲染 RAW 的胶片模拟。**

[English](README.md) | 中文

---

本项目为独立开发的非官方工具，与富士胶片（FUJIFILM Corporation）无隶属、背书或赞助关系。"FUJIFILM" 与各机型名称仅作描述性使用，用来说明本软件能与哪些相机通信。详见 [NOTICE](NOTICE)。

## 它能做什么

**直出是买富士的理由**：选好胶片模拟、按快门、颜色就对了。但只要手机是相册，这条链路就是断的——
官方 App 只能 Wi-Fi 联机；拍完想换模拟又必须上电脑（X RAW Studio 得把 RAF 交回机身渲染）。

这个 App 用一根 USB-C 线把这两件事补上，全程本机：不联网、不要账号、不上传。

- **联机直出到相册**：机身按快门，相机渲染好的 JPEG 直接进相册——不重编码、不套滤镜，因为它就是相机直出那一张。每 1.5 秒扫一次卡，不依赖机身主动通知；断线会自愈。
- **拍完再换胶片模拟，仍由相机渲染**：把 RAF 交回机身，只改转换配置里的 4 个字节（模拟那一格），让 X-Processor 重新出片。和 X RAW Studio 同一机制，**不是参数近似的滤镜**；拍摄时的 DR / 影调 / WB 偏移 / 颗粒全部保留。
- **为分享做的便利**：视频转 Live 图（真实片段 + `still-image-time` 元数据）、水印版式。这两个是附加能力，不是主线。

| | |
|---|---|
| 语言 / 框架 | SwiftUI，iOS 17+，Xcode 27+ |
| 相机通道 | 主：USB-C（Apple `ImageCaptureCore`）；备：Wi-Fi PTP-IP（192.168.0.1:55740） |
| 第三方依赖 | 无 |
| 测试 | 72 个，无外部素材 |
| 多语言 | 英文 / 简体中文（786 条） |

---

## 一、先说清楚一件事

**富士相机不会拍 Live Photo。** 只有 iPhone 会。富士机身输出的是 JPEG / HEIF / RAF，不存在「静图 + 配对视频」这组文件。

所以这类 app 的本质是**合成**，不是导出。系统相册认 Live 图的规则只有两条：

| 文件 | 需要写入的标记 |
|---|---|
| 静图（HEIC） | EXIF 里 `MakerApple[17]` = 一个 UUID |
| 视频（MOV） | metadata `com.apple.quicktime.content.identifier` = 同一个 UUID |

两个 UUID 对上，iOS 就当它是 Live 图。`FujiLive` 做的就是：把相机传回的静图当画面帧，渲染一段 2 秒的缓慢运镜 MOV，打上同一个 UUID，用 `PHAssetCreationRequest` 把 `.photo` 和 `.pairedVideo` 一起交给相册。

**注意**：动态是「运镜」，不是「你按下快门前后的真实画面」。这一点无法绕过——相机里没有那段素材。

---

## 二、跑起来

```bash
open FujiLive.xcodeproj
```

1. 选中 `FujiLive` target → **Signing & Capabilities** → 勾上 *Automatically manage signing*，Team 选你自己的 Apple ID（免费账号即可）。工程里**不写死 Team**，第一次打开由你选，换机器不会因为别人家的 Team ID 报签名错误。
2. Bundle Identifier 默认是 `com.livetether.app`，如果被别人占用，改成 `com.你的名字.livetether`。

   > 签名提示：全新的 Bundle ID 需要 Xcode 先替你在账号下注册 App ID。命令行编译如果报
   > *"No profiles for 'com.livetether.app' were found"*，用 Xcode 打开工程跑一次，
   > 或者命令行加 `PRODUCT_BUNDLE_IDENTIFIER=com.你的名字.livetether` 覆盖即可。
3. 插上 iPhone，选设备，⌘R。

**必须真机。** 模拟器没有到相机的 USB / Wi-Fi 链路，也写不了相册的配对资源。

> **编译状态**：已在 Xcode 27.1 / iOS SDK 27.1 下验证通过，模拟器架构与真机 arm64 架构均 `BUILD SUCCEEDED`，0 error。SDK 27 有两处签名变化已适配：`ICDeviceBrowser.browsedDeviceTypeMask` 的 mask 构造器变成可失败形式；`requestOpenSession()` / `requestCloseSession()` 变成 `async throws`。

首次运行会依次弹两到三个权限：

| 权限 | 什么时候弹 | 说明 |
|---|---|---|
| **相机**（外接相机/存储卡） | 走 USB 通道时 | 必须允许，否则读不到存储卡。拒绝后要去「设置 → FujiLive → 相机」手动打开 |
| **本地网络** | 走 Wi-Fi 通道时 | 必须允许，否则连不上 192.168.0.1 |
| **照片（添加）** | 第一次保存 | 必须允许，否则存不进相册 |

---

## 三、连接相机

App 里有两个通道，拍摄页顶部可以切换。**默认是 USB-C。**

### 3.1 USB-C 直连（推荐）

1. 相机菜单 → 连接设置 → **USB 模式**，两种都行：
   - `USB CARD READER`：把相机当读卡器用，能看到卡里所有照片、视频、RAW。机身按快门后自动侦测新文件。
   - `USB TETHER SHOOTING AUTO`：**联机拍摄**。相机不暴露存储，列表是空的，但 app 里的快门按钮能直接触发拍摄并取回照片。
   > 之前这里写过「tether 模式下 iOS 看不到相机」，**那是错的**。实测（X-M5 / iOS 27）
   > 切换模式后第一次连接，`ICDeviceBrowser` 0.4 秒就枚举到了设备，日志里明确是 `X-M5 · ICTransportTypeUSB`。
   > 真正的失败原因有两个：① 会话没等关闭就重连，导致相机侧还挂着旧会话，第二次搜索设备数为 0；
   > ② 代码把「对象列表为空」直接当错误抛出，而 tether 模式本来就没有对象列表。
   > 两个都已在 2026-10-27 夜间修掉，见 §3.8。
2. 用**数据线**把相机接到 iPhone（iPhone 15 及以后是 USB-C 口）。
3. 打开 app，点「连接」。首次会弹「允许访问相机」，点允许。
4. 连上后：
   - 读卡器模式 → **直接在机身上按快门**，照片会自动回传并生成 Live 图
   - 联机模式 → 在 app 里按快门按钮，拍完自动回传并出图

为什么 USB 这条更靠得住：

- 走 Apple 官方的 `ImageCaptureCore`，PTP 主机端由 iOS 自己实现，我们只说「列文件、下载、发指令」
- 拿到的是真正的文件列表，有文件名、大小、拍摄时间，不是按序号去猜
- 传输速度取决于线材，一般比 Wi-Fi 快 3–5 倍
- 全程不碰富士私有协议，机身固件升级不会把它打挂

**几个常见坑：**

| 现象 | 原因 |
|---|---|
| 插上完全没反应 | 用的是充电线（只有电源针脚）。换一根数据线 |
| 提示「没找到相机」 | 相机没开机；USB 模式被设成 RAW 转换 / 备份还原；或者刚切过模式但没重新插线（切模式会重新枚举 USB 设备） |
| 提示「没读到照片」 | 首次授权的弹窗还没点；卡里确实没照片；或者相机在 tether 模式但 PTP 通道没通（看日志里的 `GetDeviceInfo` 返回码） |
| 列表里有照片但打不开 | 机身只输出了 RAF 且取不到内嵌预览。改成 `RAW+JPEG` 或仅 JPEG 再拍 |
| 想边拍边传 | 相机切 `USB TETHER SHOOTING AUTO`，用 app 里的快门（§3.8）；或者走 Wi-Fi 通道遥控快门 |

关于「软件快门」：`requestTakePicture()` 在 Apple 文档里只标了 macOS。代码里做了运行期探测，调不到就退回发 PTP `0x100E`（InitiateCapture）。在 `CARD READER` 模式下机身不接受拍摄指令，`TETHER` 模式下才有效。

### 3.2 Wi-Fi

1. 相机开机 → 按机身上的 **无线通信** 按钮，进入 Wi-Fi 热点模式。
2. iPhone 打开「设置 → 无线局域网」，加入 `FUJIFILM-XXXX-xxxx` 这个热点。
3. 回到 FujiLive，把通道切到 Wi-Fi，点「连接」。
4. **首次连接时机会在屏幕上弹出「是否连接此设备」——按 OK。** 这一步只做一次，之后相机会记住。

连接成功后，机身进入遥控模式，屏幕会变暗，这是正常的。

⚠️ Wi-Fi 通道没有「列目录」指令，只能按序号逐张问，所以默认只读前 8 张。

### 3.3 视频转 Live 图（剪辑器）

相机存储卡里的视频会以「播放标记 + 时长」出现在胶卷里，点它进入剪辑器。这条路和照片不同：动态不再靠运镜合成，而是**视频里真实存在的那几秒**。

界面从上到下是：

| 区域 | 作用 |
|---|---|
| 大预览 | 显示当前封面帧，右上角是源片总时长 |
| 时间轴 | 一条尺子上同时画出「选中的片段」（红色）和「封面帧位置」（竖线） |
| 快速定位 | 截取位置（开头/中间/结尾）+ 封面帧（起点/中点/结尾/结束前 N 秒），一下到位 |
| 三个滑块 | 封面帧时间 / 片段起点 / 片段时长（锁在 2–3 秒） |
| 胶片条 | 按片段区间均匀抽 8 帧，用来判断这段动态值不值得要 |

打开剪辑器时不再从 0 秒开始，而是直接落在**设置里的预设**上（默认「最后 2.5 秒 + 封面取结尾帧」），用户要做的只是确认或微调。

生成时做三件事：

1. 用 `AVAssetImageGenerator` 在封面时间点精确截一帧（`tolerance = .zero`），写成带 `MakerApple[17] = UUID` 的 HEIC
2. 用 `AVMutableComposition` 裁出所选区间，`AVAssetExportSession` 导出 MOV，写入 `com.apple.quicktime.content.identifier = 同一个 UUID`
3. `PHAssetCreationRequest` 一次性提交 `.photo` + `.pairedVideo`

**两个刻意的约束：**

- **时长锁在 2–3 秒。** 超过 3 秒 iOS 不会把它当 Live 图，长按只会得到一段普通视频。
- **封面可以落在片段里任意位置。** 默认取结尾帧：相册里是「定格收尾画面」，长按回放前 2.5 秒。封面与片段起点不一致时，长按仍从片段起点开始播，不会跳帧。

音轨会一并保留（Live 图可以有声音）。竖拍视频的 `preferredTransform` 会带到导出轨上，否则封面是竖的、视频是横的，长按播放会突然转 90 度。

封面正好取「最后一帧」时按 `duration` 去 seek 会拿不到画面（文件里没有那个时间点），所以 `VideoLivePhotoBuilder` 里统一留了 0.05 秒余量；同理，从结尾往前截的区间终点会正好等于素材时长，浮点误差会让 `insertTimeRange` 抛错，所以裁切前又按素材实际长度收了一次口。

### 3.3.1 视频自动出图（预设）

不想每次都拖三个滑块时，到「设置 → 视频 → Live 图」把「视频自动出图」打开。参数只有三个：

| 参数 | 取值 | 默认 |
|---|---|---|
| 截取位置 | 结尾 / 开头 / 中间 | 结尾 |
| 截取时长 | 2.0–3.0 秒 | 2.5 |
| 封面帧 | 片段起点 / 中点 / 结尾 / 结束前 N 秒 | 结尾 |

打开后，以下三条入口都会**跳过剪辑器**，直接按预设截好存进相册：

- 相机胶卷里点一段视频（`AppState.autoConvertCameraVideo`）
- 相册导入视频（`importVideoFromLibrary`）
- SD 卡 / 文件批量导入里的视频（`importFiles`，一段失败不影响其余）
- 机身快门回调带回来的视频（`handleNewUSBAsset` 里的 `isVideo` 分支）

想单独调某一条：在「相机胶卷」长按那段视频 →「用剪辑器挑帧」，进去仍然用预设做起点，再拖滑块。

预设存在 `UserDefaults`（`fujilive.videoPreset.v1`，JSON），改一下立刻落盘，杀进程重开还在。

### 3.4 相册导入视频

不连相机也能用：胶卷页左上角的 `photo.badge.plus` 按钮（未连接时页面中间也有一个「从相册导入视频」）→ 系统选择器里挑一段视频 → 开了「视频自动出图」就直接出图，否则进**同一个剪辑器**。区别只在源文件从哪来：

- 相机视频：`ICCameraDevice` 分块下载到临时目录
- 相册视频：`PhotosPicker` + `Transferable`，在 `FileRepresentation` 的 importing 闭包里**立刻复制**到自己的临时目录

复制这一步不能省。相册交出来的只是一个指向别的 app 容器的临时 URL，系统随时回收；不复制的话，剪辑器里 seek 到一半文件就没了。

选择器只筛 `.videos`，且走进程外的系统面板，**不需要相册读取权限**（只用到「添加到相册」那项，脚本启动时的授权提示还是原来那两个）。另外传了 `preferredItemEncoding: .current`，避免系统为了「兼容」把 4K 视频转码成 720p 再给你。

### 3.5 SD 卡 / 文件 App 导入

胶卷页左上角 `+` →「从 SD 卡 / 文件导入」。插上读卡器后，SD 卡会出现在「文件 → 位置」里，和 U 盘、iCloud Drive、外接硬盘走同一个入口。

和相册那条路相比，这里有四件事必须单独处理：

| 问题 | 处理 |
|---|---|
| 文件 URL 是 security-scoped | 先 `startAccessingSecurityScopedResource()`，用完 `stop`。不做的话读出来是「无权访问」，UI 上看着像文件不存在 |
| iCloud 上的条目还没落到本机 | 用 `NSFileCoordinator` 协调读取（会触发下载），不用裸 `copyItem` |
| 一次要选一批（半天的照片） | `allowsMultipleSelection: true`，逐张处理，**单张失败不中断整批**，最后统一汇报 |
| 卡里一定有 RAW | RAW 也能处理：取文件里内嵌的全分辨率 JPEG（见 3.7），取不到才报明确原因 |

类型判定刻意**先看扩展名再看 UTI**：RAF 在系统里可能被归到 `public.image` 下，先问 UTI 会把 RAW 当成普通照片送进解码器，最后报一个语焉不详的错误。

批次结束时的提示形如：

```
12 张已存入相册 · 其中 3 张 RAW 用内嵌 JPEG 出图 · 1 张失败
```

如果整批一个都处理不了，会抛错说明原因（RAW 全部取不到预览 / 全是不支持的格式），不会只弹一句「完成」让人以为成功了。

照片走的是和相机照片完全相同的合成路径，所以竖拍 JPG 的 EXIF 方向由 `uprightCGImage` 处理，不会出现「封面是横的」。视频按预设自动出图（默认关掉预设则进剪辑器），批次提示里会单独报「N 段视频已出图」。

### 3.6 能不能「拍完手机里自动就有」

能，但只有两条路，第三条是死的：

| 路径 | 能做到什么 | 卡在哪 |
|---|---|---|
| **Wi-Fi 遥控** | app 里按快门 → 相机拍 → 自动等新图 → 回传 → 出 Live 图 | 需要用户先在系统设置里连相机热点（iOS 不允许 app 切 Wi-Fi） |
| **USB 看门狗** | 机身上按快门 → 1.5 秒内被侦测到 → 自动出图 | 取决于该机型在 CARD READER 模式下还允不允许释放快门 |
| **USB TETHER 联机** | app 里按快门 → 相机拍 → 轮询新对象 → 取回 → 出 Live 图 | 三步都要相机配合：接受 `0x100E`、把新照片登记成对象、允许 `GetObject` 取走 |

针对前两条，代码里做了两件事：

**1. USB 新文件看门狗（`startWatchingForNewFiles`）。**
之前只依赖相机的 `cameraDevice(_:didAddItems:)`，但 CARD READER 模式下相机不一定发这个事件。现在每 1.5 秒主动重新枚举一次，比较 id 集合；有事件时约 0.2 秒响应，没事件时 1.5 秒兜底。两条路都汇到 `onNewAsset`，重复触发由 `lastAutoImportedID` 挡住。日志每分钟一条 `USB 轮询中 · 卡内 N 个文件` 心跳。

**2. Wi-Fi 拍完等新图落盘。**
原来触发快门后立刻取 1 号位——这是竞态，相机还没写完，取回来的可能是上一张。现在先记下拍照前 1 号位的 `objectID`，拍完轮询 `imageInfo(index: 1)` 直到它变化（上限 12 秒），再按新的 `objectID` 下载。

### 3.7 RAW（RAF）怎么处理

**不解马赛克，直接取相机自己写进去的那张全分辨率 JPEG。**

iOS 没有 X-Trans 解码器，真要解 RAF 就得自己实现去马赛克。但 Live 图需要的只是一帧静图，而富士在每张 RAF 里都存了一张**全传感器分辨率**的 JPEG 预览（不是缩略图），画质等价于机身直出 JPEG。所以直接拿它，省掉整个解码器。

RAF 头部只有几个字段有用（大端 uint32）：

| 偏移 | 含义 |
|---|---|
| 0x00 | 魔数 `FUJIFILMCCD-RAW` |
| 0x54 | 内嵌 JPEG 起始偏移 |
| 0x58 | 内嵌 JPEG 长度 |
| 0x5C–0x68 | CFA 头/数据的偏移与长度（本 app 不用） |

因此在 USB 通道上可以**只读两段**：先读头部 128 字节拿到偏移和长度，再按范围读 JPEG（通常 3–6 MB）。一张 30 MB 的 RAF 不需要整段回传。头部字段不可信、相机不支持随机读、K 数不对时，自动退回「整段下载 + 扫描 SOI/EOI」。

列表行为：

- 设置 → USB-C 里有「列表里显示 RAW」，关掉就只列 JPEG。
- `RAW+JPEG` 模式下同一张会存两份，文件名只差扩展名。默认**只列 JPEG**（RAW 的内嵌预览就是同一张画面），相机信息行会注明「N 张 RAW 与 JPEG 同名，已折叠」。
- 只有 RAW 的机身设置下，RAF 会正常出现在列表里，缩略图由相机生成，右上角有 `RAW` 标记。
- DNG 这类 TIFF 系 RAW 走 ImageIO 的缩略图（`CGImageSourceCreateThumbnailAtIndex`，长边 4000）兜底。

`RAWPreview.swift` 里的解析逻辑用合成 RAF 做过回归：头部偏移正确 / 偏移被写坏走扫描 / 非 RAF 不误判 / `Data` 切片 `startIndex` 非 0 时索引仍正确。

### 3.8 TETHER 探测：为什么还差这一步

**问题在抽象层，不在权限。**

`ImageCaptureCore` 有两层：

| 层级 | API | 能做的事 |
|---|---|---|
| 文件层 | `mediaFiles` / `requestDownloadFile` | 列文件、取文件。等于把相机当读卡器 |
| 命令层 | `requestSendPTPCommand(_:outData:)`（iOS 13+） | 自己拼 PTP 容器发给相机，opcode 任意 |

tether 模式下相机不暴露存储卡，文件层拿到的对象列表是空的 —— 这就是之前「连接失败 / 没读到照片」的来源。
真正的通道在命令层，`requestSendPTPCommand` 允许发厂商私有 opcode，`Core/PTPTether.swift` 就是这层的编解码。

**容器格式**（ISO 15740，USB 上小端）：

```
offset 0   UInt32  length          含头与参数的整包长度
offset 4   UInt16  type            1=命令 2=数据 3=响应
offset 6   UInt16  code            opcode
offset 8   UInt32  transactionID
offset 12  UInt32… 参数（最多 5 个）
```

以前软件快门直接发 `0E 10 01 00 …`，少了两层：没有 12 字节头，opcode 也不在 offset 6。
相机把整包当畸形数据丢掉，回调里既无数据也无明确报错，看起来就是「发了没反应」。现已修正。

**富士那边需要的命令**（opcode 与属性号出自 libgphoto2 的公开逆向结果）：

| 动作 | 命令 | 性质 |
|---|---|---|
| 触发快门 | `0x100E InitiateCapture` | 标准 PTP |
| 半按对焦 | `0x1016` 写 `0xD208` = `0x0200` | 私有属性 |
| 对焦结果 | `0x1015` 读 `0xD209`（1 进行中 / 2 成功 / 3 失焦） | 私有属性 |
| 实时取景 | 读 `0xD174` + `0xD173` 后拉流 | 私有属性 |
| 新文件通知 | **不发 ObjectAdded 事件**，只能轮询对象句柄 | 富士特性 |

**现在的探测做什么**：

连接时自动跑，不需要手动点（设置 → 诊断 →「TETHER 探测」也能单独重跑）：

1. 先等上一个会话真正关掉再建新会话。以前是「发个 close 就立刻 open」，
   相机侧旧会话还挂着，新一轮连设备都枚举不到 —— 这就是「第一次能看到 X-M5、
   12 秒后重试却是 0 个设备」的直接原因。
2. 连上后如果对象列表为空，不再直接报错，而是发一次 `0x1001 GetDeviceInfo` 来区分
   「卡真的空」和「相机在 tether 模式」。能解析出合法 DeviceInfo = PTP 通道确实通 = 联机会话成立。
3. 然后依次发：`0x1004 GetStorageIDs` → 读 `0xD209` / `0xD212` / `0xD207` / `0xD174` / `0xD173`。
4. 报告里直接回答四个问题：是不是富士厂商扩展（`VendorExtensionID == 0x0E`）、
   支不支持 `0x100E`、支不支持 `0x902B`、每个私有属性返回 `OK` 还是错误码。

全程只读，不发 `SetDevicePropValue`，不会改相机设置。结果同时写进协议调试日志，可一键分享。

**联机拍摄链路**（`USBCameraSource.tetherCapture`），时序照 libgphoto2 的富士分支：

1. 写 `0xD38C = 1`（libgphoto2 注释为 **PC Mode**），把机身切进电脑拍摄态。写不进就跳过
2. 写 `0xD208 = 0x0200`（S1 半按）→ 发一次 `InitiateCapture(0, 0)` 把它踢进对焦
3. 每 0.2 秒读 `0xD209 AFStatus`，**只要 ≠ 1 就退出等待**（1 = 进行中；2 合焦 / 3 失焦 / 4 就绪）
4. 写 `0xD208 = 0x0304`（S2 全按）→ `InitiateCapture`，最多试 4 次
5. 等 `0xD212 CurrentState` ≠ 0（相机开始处理曝光）
6. 每 0.5 秒 `0x1007 GetObjectHandles` 比对，找出新句柄 → `0x1009 GetObject` 取回

`0xD208` 在 libgphoto2 里连正式名字都没有，注释写着「某种位掩码控制，上报得像枚举」。
取值：`0x0200` = S1 对焦，`0x0304` = 全按拍摄，`0x0004` = 松开 S1，`0x0600` = 一次性 AF。

> **两个必须知道的实情**
>
> - 第 2 步那个 `InitiateCapture` 返回 `DevicePropNotSupported` 是**正常的** ——
>   相机此时还没合焦，自然拒绝。它的作用只是触发对焦，不能拿它判成败。
> - `0xD208` 在部分固件上是**只读**的（写回 `AccessDenied`）。写不进去时整条软快门
>   就走不通，这不是参数调错。此时错误提示会明确写出「S1 写入 失败」，并引导改用
>   机身快门 —— 机身按下后看门狗会在 1.2 秒内发现新照片并自动出图，功能上等价。

**实时取景**：富士把每一帧画面挂成固定对象句柄 **`0x80000001`**，全程只用标准命令：

```
0x100C InitiateOpenCapture
  → 等 0x1008 GetObjectInfo(0x80000001) 出现（InvalidObjectHandle 属正常，重试）
  → 循环 { 0x1009 GetObject → 0x100B DeleteObject }
  → 0x100D TerminateOpenCapture
```

取完必须 `DeleteObject`，否则下一帧不会出现。目标约 9 fps。

> **这里踩过一个坑**：`0x100C` 的响应容器经常是**空的**，`requestSendPTPCommand` 的
> `response` 长度为 0。早期版本把「没有响应容器」当成失败，于是三次之后就放弃了，
> 界面永远停在「正在接收画面…」。实际相机是接受了这条命令的，只是 USB 层不转响应。
> 现在改成**不据响应容器判成败**，而是看 `0x80000001` 能不能读到 —— 这才是真相。

**机身上按快门**：富士不发 `ObjectAdded` 事件，所以挂了一个 1.2 秒一次的句柄比对看门狗，
发现新对象就自动回传并出图 —— 和 CARD READER 模式下的文件看门狗是同一条思路。

**视频录制**：`0xD208 = 0x0304` 按两次（开始 / 停止）。**机身档位必须放在「视频」上**，
否则同样的指令拍的是照片。停止后相机把 MOV 写进卡，看门狗发现新对象后按「视频 → Live 图」
的预设自动截帧。

### 3.9 DeviceInfo 的 AUINT16：一个值两种含义

这是**界面满屏乱码**的根因，也是最容易看错的一处。

ISO 15740 规定 `AUINT16` 的前缀是 **UInt32 字节数**。但 X-M5 实际填的是**元素个数**：

```
18 00 00 00 | 01 10 02 10 ... 0e 10 | 14 10 15 10 ...
   ↑ 0x18 = 24
```

- 按「字节数」读 → 24 字节 = 12 个操作，游标停在偏移 83，之后把 `14 10 15 10` 当成
  下一个数组长度（≈2.7 亿），越界 → 后面所有字段错位
- 按「元素个数」读 → 24 个操作 = 48 字节，第 13 个正好是 `0x1014`，对得上

**决定性证据**：日志里 `0x1015 GetDevicePropValue` 明明能调通、能读出 `0xD209` 的值，
但按字节数解析出来的 12 个操作里**根本没有 `0x1015`**。所以只有元素个数这一种解释成立。

错位的后果很具体：后面四个 PTP 字符串（厂商 / 机型 / 固件 / 序列号）会从视频或 JPEG
字节里读，UTF-16 一解就是一大串卡纳达文、蒙古文、私用区字符 —— 界面上就是乱码。

**现在的做法**（`parseDeviceInfo`）：两种语义各解一遍，**选能一路走到底的那个**；
都不完整就回退到规范语义并标出断点。另外所有要上屏的字符串都过一遍 `displaySafe`：
只留 ASCII 可打印、中日韩、全角标点，丢掉的比例过高就返回空串，界面宁可不显示也不显示乱码。

顺带修掉一个相关的小 bug：PTP 字符串长度 `1`（只有终止符）是合法情况，占 2 字节。
早期实现直接 `return`，游标没前进，后面所有字段跟着错位两格。

---

### 3.10 断线自愈：杀进程 / 拔插线 / 相机休眠之后

这一节记录的是「杀进程后连不上」那类问题的成因和现在的做法。

**症状**：App 在相机连着的情况下被划掉（或者在取景时被系统杀掉），重开后
点「连接」→ 搜索 55 秒 → 「没发现 USB 相机」；再点一次，可能还是失败。
拔插一次数据线通常就好了。

**成因**（对着日志逐个排掉的）：
1. 会话被掐断后 X-M5 会重新枚举 USB 接口，实测要 ~30 秒才重新出现在系统里；
2. 取景（`0x101C` OpenCapture）是**只有主机能关**的会话。App 被杀时一行代码都跑不到，
   相机就停在取景态、缓冲区里压着没删的帧 —— 下一次 `0x101C` 只会回 `0xA002(BUSY)`；
3. 旧代码每次连接都新建一个 `ICDeviceBrowser`，一失败就 `stop()`。
   相机刚好在「浏览器已经停了」的那几秒里回来，就再也没人知道它回来了。

**现在的做法**：
| 位置 | 做法 |
|---|---|
| `enterBackground()` | 进后台就把取景流关掉（`0x1018`）并等它真的关完。被杀时相机就不会卡在取景态 |
| `browserStarted` | `ICDeviceBrowser` 全生命周期只建一个，连接失败也**不停**。它是唯一能告诉我们「相机回来了」的眼睛 |
| `bootstrap()` | 上次退出时连着相机（`fujilive.wasConnected`），冷启动就自己去接管，不弹窗、不挡界面 |
| `scheduleReconnect()` | 断开后自动重试 4 轮（等 1.5 / 4 / 8 / 12 秒，每轮搜 20 / 30 / 45 / 55 秒），第 3 轮换一只新浏览器重枚举；界面显示「正在自动重连（n/4）」，随时可停 |
| `disconnect()` | 先关取景流、再关 PTP 会话、最后清本地状态。顺序反了相机就停在半开状态，下一次必然黑屏 |
| `connect()` 的失败分支 | 不再 `stopBrowser()`；`usbEmptyCatalog` 那条路会把会话关掉再报错，不留占用 |

日志里认这几行：`启动自愈` / `自动重连 n/4` / `USB 换一只新浏览器重新枚举` / `自动重连成功`。

---

## 四、iOS 端部署的三条路

| 方式 | 成本 | 有效期 | 适合 |
|---|---|---|---|
| **免费个人证书** | 0 | 7 天，到期重签 | 自己用、调试 |
| **付费开发者账号 + TestFlight** | $99/年 | 每次构建 90 天 | 给朋友内测 |
| **上架 App Store** | $99/年 + 审核 | 长期 | 公开分发 |

### 免费证书（自己用）

上面「跑起来」那三步就是。7 天后 app 会打不开，重新 ⌘R 一次即可。设备上限 3 台。

### TestFlight（给朋友用）

1. [App Store Connect](https://appstoreconnect.apple.com) 新建 App，Bundle ID 要与工程里一致。
2. Xcode → Product → Archive → Distribute App → App Store Connect → Upload。
3. 在 App Store Connect 的 TestFlight 页签里添加测试人员（邮箱），对方装 TestFlight 就能收到。

内测包不需要完整审核，一般 15 分钟内可分发。

### 上架前必须处理的两件事

1. **`NEHotspotConfiguration` 用不了。**
   想做成「一键连相机」需要 `com.apple.developer.networking.HotspotConfiguration` 这个 entitlement，Apple 只发给 MFi 硬件厂商。所以现在的设计是让用户手动去系统设置连 Wi-Fi——这不是偷懒，是唯一合规路径。
2. **隐私清单（已内置）。**
   工程里已放入 `FujiLive/PrivacyInfo.xcprivacy`：申报 `NSPrivacyAccessedAPICategoryUserDefaults`（CA92.1，存预设/上次连接状态）和 `NSPrivacyAccessedAPICategoryFileTimestamp`（C617.1，读临时文件属性），不追踪、不上传、不采集数据。后续若新增 API 类别，记得同步这个文件。

---

## 五、代码结构

```
FujiLive/
├── Core/
│   ├── CameraSource.swift       通道无关的模型：Transport / CameraLinkState / CameraAsset
│   ├── USBCameraSource.swift    USB-C 通道，基于 ImageCaptureCore
│   ├── PTPTether.swift          裸 PTP 编解码：12 字节容器、DeviceInfo 解析、TETHER 探测
│   ├── FujiProtocol.swift       报文结构、opcode 常量表、编解码
│   ├── PTPIPConnection.swift    Network.framework 定长分帧传输层
│   └── FujiCameraClient.swift   Wi-Fi 通道：握手序列、快门、按序号取图
├── LivePhoto/
│   ├── MotionRenderer.swift     逐帧渲染运镜，AVAssetWriter 出 MOV
│   ├── LivePhotoBuilder.swift   写带 MakerApple[17] 的静图 + 打包
│   ├── VideoLivePhotoBuilder.swift  视频转 Live 图：精确截帧 + 裁 2–3 秒 + 打标记
│   ├── VideoAutoPreset.swift        「截多长 / 从哪截 / 封面取哪帧」预设 + UserDefaults 持久化
│   ├── LibraryVideoImporter.swift   相册导入：Transferable 落地成本地临时文件
│   ├── SDFileImporter.swift         SD 卡 / 文件导入：security-scoped、批量、RAW 识别
│   ├── RAWPreview.swift             RAF 头解析 + 取内嵌 JPEG（不解马赛克）
│   └── PhotoLibrarySaver.swift  一次性提交 .photo + .pairedVideo
├── UI/
│   ├── AppState.swift           通道切换、业务流程编排
│   ├── VideoLiveEditorView.swift 视频剪辑器：封面帧 / 片段 / 胶片条
│   ├── RootView / CaptureView / BrowseView / SettingsView / DebugLogView
└── Support/
    ├── DataLE.swift             小端序读写
    ├── DebugLog.swift           逐帧十六进制日志（两条通道共用）
    ├── FujiError.swift          错误文案（都是人话）
    └── Theme.swift

FujiLive/Raw/
├── RawConversion.swift          机身转换协议：模拟编码、0xD185 配置、上传 ObjectInfo
├── USBCameraRawConvert.swift    借相机算：上传 → 改配置 → 触发 → 下载（会话式）
└── RAWAlbumImporter.swift       相册里筛出 RAW 原件（PHAssetResource）

FujiLiveTests/
├── TestDataBuilders.swift       测试数据构造：PTP 数据集 / 合成 RAF / 合成 MakerNote JPEG
├── PTPTetherTests.swift         容器编解码、ObjectInfo、DeviceInfo 两种长度语义
├── RAWPreviewTests.swift        RAF 头解析、内嵌 JPEG 提取、扫描兜底
├── FujiFilmSimTests.swift       胶片模拟识别（彩色系 / 黑白系）
├── DevelopPlanTests.swift       自动 P 图规则：跳过、低调构图、硬上限
├── RawConversionTests.swift     机身模拟编码、配置只改一格、ObjectInfo 布局
└── VideoLivePhotoMetadataTests.swift  视频转 Live 的元数据轨（content id + still-image-time）
```

---

## 六、协议这块，你需要知道的

> 这一节只涉及 **Wi-Fi 通道**。USB-C 通道走 Apple 官方框架，完全不碰下面这些东西 —— 这也是它更可靠的原因。

富士的 Wi-Fi 协议是社区逆向出来的（`fuji-cam-wifi-tool`、`malc0mn/ptp-ip`）。报文长这样：

```
[uint32 总长度（含自身）][uint16 index][uint16 type][uint32 消息id][payload]
```

- `index = 1` 请求，`2` 分段/带数据的响应，`3 + type 0x2001` 成功回执
- 三个端口：`55740` 控制、`55741` 异步事件、`55742` Live View 的 MJPEG 流

握手七步写在 `FujiCameraClient.handshake()` 里，每一步都有日志。

**换机型的风险，我直说：**

这套流程在 X-T1 / X-T2 / X-T10 世代验证充分。X-T5 / X100VI / X-H2 这些新机身可能改了握手细节（GitHub 上有 X-T5 连不上的 issue）。

真遇到了，按这个顺序排查：

1. 打开 app 里 **设置 → 协议调试日志**，看第一帧 `hello` 有没有回执。
2. 如果 hello 就被拒（日志里出现 `type 0x2019`），说明机身固件不认这个 GUID，需要在机身的「已注册设备」里清掉旧记录重试。
3. 如果卡在某一步的超时，把日志里的十六进制抓下来，和 `FujiCameraClient.handshake()` 里那七步逐一比对——差异大概率在 `singlePart` 那两条 `24 df` 参数上（`0x24` 是遥控模式，`0x21` 取图模式，`0x22` 浏览模式）。
4. 改常量只需动 `FujiProtocol.swift` 的 `FujiOp` 和 `handshake()` 里的 payload 字面量，不影响其他模块。

日志可以直接在调试页右上角复制全部，粘给同事或者贴到 issue 里都行。

---

## 七、已知限制 / 下一步

| 项目 | 现状 | 下一步 |
|---|---|---|
| 动态来源 | 照片走合成运镜（4 种风格）；**视频走真实片段**（剪辑器里选 2–3 秒） | 接相机连拍（CH/CL）做多帧合成，让照片也有真实瞬间动态 |
| 照片来源 | USB：完整文件列表 + 机身快门自动导入；Wi-Fi：按序号取 + 遥控快门 | 加 Live View 取景（USB 侧还没公开接口，Wi-Fi 侧是 55742 的 MJPEG） |
| 视频来源 | 相机 USB 通道 + 系统相册 + **SD 卡 / 文件 App（批量）** | 从 Files 直接拖放；多段视频拼接 |
| 软件快门 | USB 侧为「尽力而为」：先试 `requestTakePicture`，再退回 PTP `0x100E` | 拿到一台真机后确认哪条能通，再删掉另一条 |
| RAW | 已支持：取 RAF 内嵌的全分辨率 JPEG，USB 只回传那一段（见 3.7） | 若要做曝光/高光恢复，再上 CIRAWFilter + 自研 X-Trans 去马赛克 |
| 关键帧定位 | 未写 `still-image-time` 元数据轨 | 加上之后长按播放会精确冻结在封面帧；现在因为第 0 帧就等于封面帧，观感上已经对齐 |

### 体积参考

| 参数 | 文件大小 |
|---|---|
| 2 秒 / 1080 / H.264 8Mbps | 静图 ~1.2MB + 视频 ~1.8MB |
| 2 秒 / 1440 / H.264 8Mbps | 静图 ~1.8MB + 视频 ~2.1MB |

一段 Live 图大约 3–4MB，和 iPhone 原生 Live 图（约 3MB）同一量级。

---

## 八、生成速度

iPhone 12 及以上实测（1440 长边 / 2 秒 / 30fps = 60 帧）：

- 解码 + 写静图：约 0.2 秒
- 60 帧渲染：约 0.6–1.2 秒
- 写入相册：约 0.3 秒

整条链路 2 秒内完成。**真正的瓶颈是回传原图**，这一段完全取决于通道：

| 通道 | 一张 26MP JPEG（约 15MB）回传 |
|---|---|
| USB-C | 1–3 秒，取决于机身 USB 版本和线材 |
| Wi-Fi | 3–8 秒 |

所以 USB 不只是「更稳」，日常用起来也更快 —— 拍完几乎立刻就能在相册里长按播放。

---

## 8.5 多语言

界面支持**英文 / 简体中文**，用标准 String Catalog 管理（[`FujiLive/Localizable.xcstrings`](FujiLive/Localizable.xcstrings)，786 条，其中 203 条带 `%@` / `%lld` 格式符，源语言为中文）。

| English | 中文 |
|---|---|
| ![en](docs/images/en/raw.png) | ![zh](docs/images/en/raw-zh.png) |

新增语言只要在 Catalog 里加一列，不用改代码。两个注意点：

- 枚举标题、错误描述、toast 这类返回 `String` 的文案已用 `String(localized:)` 包裹；SwiftUI 的 `Text("…")` 字面量会被自动收录（中文本身就是 key）。
- 带插值的文案会变成格式 key：`String(localized: "第 \(n) 张")` 实际查的是 `"第 %lld 张"`。格式符由参数类型决定（String→`%@`、Int→`%lld`、Double→`%lf`），翻译时必须原样保留。
- 11 条含嵌套表达式的文案（如 `\(ids.joined(separator: ", "))`）仍保留普通插值（格式 key 表达不了），这部分在英文界面下会显示中文。

---

## 九、测试

```bash
# 命令行（任意一台装了 Xcode 的 Mac，任选一个已安装的模拟器）
xcodebuild test -project FujiLive.xcodeproj -scheme FujiLive \
  -destination 'platform=iOS Simulator,name=iPhone 17'

# 或者在 Xcode 里直接 ⌘U
```

55 个用例、4 个 suite，全是纯逻辑：不碰相机、不写相册，跑完约 0.3 秒。

| Suite | 覆盖内容 |
|---|---|
| `PTPTetherTests` | 12 字节命令容器、参数上限 5、响应码表、取景帧 JPEG 截取、ObjectInfo、**DeviceInfo 的两种 AUINT16 长度语义**、乱码过滤 |
| `RAWPreviewTests` | RAF 头解析、按偏移取内嵌 JPEG、**头部写坏时扫描兜底**、Data 切片 startIndex 非 0、命名规则 |
| `FujiFilmSimTests` | FilmMode 彩色系、Saturation 黑白系（ACROS / B&W / SEPIA）、表外值不猜、非富士签名直接放弃 |
| `DevelopPlanTests` | 好照片必须判「不动」、低调构图不误判欠曝、强度系数、**各项硬上限**、白平衡只回退 45%、人话摘要 |

测试数据全部现造（`TestDataBuilders.swift`）：PTP 数据集、合成 RAF 头、带 MakerNote 的 JPEG —— 不依赖样张文件，也不依赖真机。

> 注意：UI 与真实相机链路仍然没有自动化测试（`ICDeviceBrowser`、相册写入、PTP 联机都需要真机），那部分只能按 §三 的手工流程回归。


---

## 十、图库与 RAW 换模拟（2026-11 新增）

App 的操作入口按「素材从哪来、要做什么」重新分了工，避免一个入口干好几件事。

### 10.1 三个 Tab

```
拍摄    ── 联机取景 / 快门 / 出图模式（Live 图、直出、原图）
图库    ── 相机卡（导入素材）｜视频转 Live｜RAW 后期
设置    ── 出图选项 / 水印 / 诊断 / 视频预设
```

### 10.2 图库三段

| 分段 | 做什么 | 相机要求 |
|---|---|---|
| **相机卡** | 勾选卡里素材，原样导入相册：JPEG 原图 / 视频原样 / RAF 归档并尝试存相册 | `USB CARD READER` |
| **视频转 Live** | 从系统相册选视频（可多选）→ 截 2–3 秒 → Live 图。自动（预设可调）/ 手动（剪辑器） | 不需要相机 |
| **RAW 后期** | RAF 列表、相册/文件导入、单张换模拟（相机真渲染预览）、批量换模拟 | `USB RAW CONV./BACKUP RESTORE` |

### 10.3 RAW 换模拟怎么做的

不是滤镜近似，是**把 RAF 重新交给相机、用机身 X-Processor 按指定模拟重出一张**：

```
0x900C SendObjectInfo(FUP_FILE.dat) → 0x900D SendObject2(RAF)
→ 0x1015 读 0xD185 转换配置 → 只改写 FilmSimulation 那一格 → 0x1016 写回
→ 0x1016 触发 0xD183=1（全尺寸）/ 0（缩略预览）→ 0x1009 取回 JPEG
```

要点：
- **预览也是相机渲染**（640×480 缩略图，0.3–0.5s），和成片同源，不会「预览一个色、成片另一个色」
- 相机只接受**自己拍的 RAW**（别机的在 0xD185 读回 `0x2002`），App 会先比对机型，避免白传 55MB
- 单张约 2–4 秒（上传 55MB ≈1.5s + 渲染 ≈0.7s）
- 会话必须关干净：中途失败会让相机卡在「已开会话」，只能拔线——所有失败路径都强制 `requestCloseSession`

### 10.4 视频转 Live 的封面

原生 Live 图的「封面」其实就是静图本身；相册还读一条定时元数据轨 `com.apple.quicktime.still-image-time`，用来把播放停在封面帧。

我们导出的 MOV 现在也写这条轨（`AVAssetReader/Writer` 重封装 passthrough 注入，不重编码），所以：
- 封面选在片段中间时，长按播放不再从片段起点开始
- 相册里的「设为关键照片」定位和原生一致

### 10.5 RAW 归档

- 默认保留最近 40 张（`RAFStore.keepLimit`），超出自动淘汰最旧
- 图库 → RAW 后期：左滑删除、菜单清空、长按导出到文件/隔空投送
- 删的是 App 内归档，相册里已导出的成片不受影响
