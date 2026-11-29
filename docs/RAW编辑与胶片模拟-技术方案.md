# RAW 编辑 + 胶片模拟切换 · 技术实现路径

版本 v0.1 · 2026-11-28 · 对应代码：FujiLive（iOS 17+ / SwiftUI / Core Image / ImageCaptureCore）

---

## 0. 一句话结论

**能做，但要分层看：**

- **RAW 编辑：100% 可行。** iOS 自带 `CIRAWFilter` 能直接解 X-M5 的 RAF（需求文档 §6.1 已用真机样张验证：6240×4160，细节真实），零第三方依赖。
- **切换胶片模拟：只能做到「近似」。** 富士的模拟本体是机身固件里的私有 3D LUT，文件里没有、Apple 不给、也没有公开实现。能做到「看起来就是那个味道」的路径有两条：**参数化近似**（先做）和**用机内 JPEG 配对校准 LUT**（后做，保真度更高）。

不要对用户承诺「等同于机内直出」。承诺「近似，可对比，可回退」是诚实的上限。

---

## 1. 需求拆解

用户说的两件事，实际是三条能力叠加：

| # | 能力 | 现状 | 目标 |
|---|---|---|---|
| A | 打开并解码 RAW（RAF） | 只抽内嵌 JPEG（13MP，带富士影调） | 全分辨率解码（26MP，中性），保留动态范围 |
| B | 编辑参数（曝光/WB/高光/暗部/质感） | 只有自动直出（`AutoDevelop`，只做补偿） | 手动可调 + 实时预览 + 可回退 |
| C | 切换胶片模拟 | 只读取、只显示（`FujiFilmSim`） | 可选 8–12 种模拟 + 强度，所见即所得 |

现有代码可复用的部分很多：`AutoDeveloper` 的 Core Image 管线与色彩空间策略、`MotionRenderer` + `LivePhotoBuilder`（导出 Live 图）、`RAFStore`（RAF 原件缓存）、`WatermarkRenderer`（水印）、`DebugLog`（性能与失败留痕）。

---

## 2. 能力边界（先把预期钉死）

| 能力 | 可行性 | 依据 / 说明 |
|---|---|---|
| 解 X-M5 未压缩 RAF | ✅ | 需求文档 §6.1 实测：`CIRAWFilter` decoder 8，6240×4160 |
| 解压缩 RAW（LOSSLESS / LOSSY） | ❓ 待真机验证 | Apple 对 X-M5 标注 “Uncompressed RAW only”；失败必须优雅降级到内嵌 JPEG |
| 读机内当前配方（模拟名、WB 偏移、Tone、颗粒…） | ✅ | `FujiFilmSim` 已能解析 MakerNote；联机时还能直接读 PTP 属性 |
| 复刻「机内当前这一种」模拟 | ✅ 可做到几乎一致 | 内嵌 JPEG 本身就是该模拟的输出，可做参考/迁移 |
| 切换到「另一种」模拟 | ⚠️ 只能近似（70–90% 观感） | 每种模拟是不同私有 LUT，没有公开数据 |
| 逐像素对齐机内直出 | ❌ | 私有 LUT + X-Trans 私有去马赛克细节，不可复现 |
| 导出静图 / Live 图 | ✅ | 静图走 ImageIO；Live 图复用 `MotionRenderer`（运镜）+ `LivePhotoBuilder`（配对标记） |

---

## 3. 三条路线对比

### 路线 A：继续只用内嵌 JPEG 调色（不推荐做主线）

- 优点：零风险，现有代码直接延伸。
- 缺点：**上限只有 13MP，而且富士影调已经被烘焙进去**。在富士曲线之上再叠「另一种模拟」，等于二次调色，颜色会脏、暗部会糊；也不能真正做曝光/白平衡恢复。
- 定位：**降级兜底**（压缩 RAW 解不开、或老机型不支持时）。

### 路线 B：CIRAWFilter 中性解码 + 参数化模拟引擎（推荐 v1）

- 流程：`CIRAWFilter` 出中性 26MP 图 → 按「模拟 → 编辑参数」顺序走 Core Image 链。
- 每种模拟 = 一组参数：影调曲线控制点、3×3 通道矩阵、饱和度、WB 偏置、高光/黑点滚降、Color Chrome 强度、颗粒。
- 优点：可控、可调强度、可单测、启动快、无数据依赖。
- 缺点：观感是「像」，不是「等」。需要一轮主观调参（拿机内成片对照）。

### 路线 C：B + 用机内 JPEG 配对生成 LUT（v2 保真度升级）

- 原理：同一场景拍 RAW+JPEG。RAW 中性解码结果当 source、机内 JPEG 当 target，配对求一张 3D LUT（或用直方图/局部色调映射近似），此后「该模拟」用 LUT 而不是手调参数。
- 优点：保真度显著提升，尤其是肤色和暗部色彩。
- 代价：需要一次性采集（色卡 + 多光源/多 ISO）；只能覆盖「相机支持的模拟」；LUT 体积与运行时性能要评估（可以做成 17³ 或 33³ 的 .cube 内嵌）。
- 定位：M4 里程碑，v1 上线后再做，不影响主链路。

### 路线 D：拿真机内 LUT

不可行。固件里的 LUT 不对外，逆向提取有法律与技术双重风险，不做。

**结论：v1 走 B，A 做兜底，C 作为后续增强。**

---

## 4. 关键技术选型

### 4.1 解码：`CIRAWFilter`

> 以下属性名已对着 iOS 27.1 SDK 的 `CIRAWFilter.h` 逐条核对并用 `swiftc -typecheck` 验证过（不是凭记忆写的）。

```swift
guard let filter = CIRAWFilter(imageURL: url) else {   // 返回可选；也支持 imageData:identifierHint:
    throw RawError.decoderUnavailable
}

filter.decoderVersion = .version8        // 可选；默认选最新，越界会返回 nil
filter.isDraftModeEnabled = true         // 预览用：更快、画质略降
filter.scaleFactor = 0.33                // 预览缩到约 1/3 长边；1.0 = 全尺寸
filter.exposure = 0                      // RAW 域曝光（用 baselineExposure 对齐机内曝光）
filter.neutralTemperature = 5600         // 白平衡（K），neutralTint = -150...150
filter.neutralTint = 0
filter.isLensCorrectionEnabled = true
filter.luminanceNoiseReductionAmount = 0.3   // 0...1
filter.colorNoiseReductionAmount = 0.3
filter.sharpnessAmount = 0.2
filter.contrastAmount = 0
filter.orientation = .up                 // 直接改属性，不要自己旋转像素

// iOS 26+ 才有；部署目标是 17，必须 #available 兜住
if #available(iOS 26.0, *) {
    filter.isHighlightRecoveryEnabled = true
}

let image = filter.outputImage            // 中性渲染，不带富士曲线
```

其他可用但 v1 不一定要动的开关：`boostAmount` / `boostShadowAmount`、`detailAmount`、`localToneMapAmount`、`extendedDynamicRangeAmount`、`moireReductionAmount`、`isGamutMappingEnabled`、`neutralChromaticity` / `neutralLocation`（按色度坐标而不是色温做白平衡）。

**能力探测**（M1 第一件事）：

```swift
CIRAWFilter.supportedCameraModels          // 是否包含 "FUJIFILM X-M5"
filter.supportedDecoderVersions            // 该文件能用的 decoder 版本
filter.nativeSize                          // 全尺寸像素
filter.previewImage                        // 相机内嵌预览，可作为秒开的缩略图
```

要点：

- **RAW 域操作尽量放在 `CIRAWFilter` 属性上**（曝光、白平衡、降噪、锐化、镜头校正），比在 8bit 图上拉曲线保留的信息多得多。
- `CIRAWFilter` 的输出**没有富士影调**，所以模拟必须先「补基础影调」，再谈风格差异。这也是为什么路线 A（直接用内嵌 JPEG）在「换模拟」上看起来更省事、实际更糟：它把两件事混在一起了。
- `isHighlightRecoveryEnabled` 是 iOS 26 才有的属性（旧系统上只能靠 `boostAmount` / 曲线压高光），部署目标 17 时必须有 `#available` 分支——这也是本项目第一次需要 `@available` 标注。
- 失败路径：`CIRAWFilter` 初始化返回 nil / `outputImage == nil` / 压缩 RAW 解不开 → 回退 `RAWPreview.jpeg(from:)`，并在 UI 上明确写「当前用内嵌 JPEG 编辑（13MP，可调范围有限）」。**不静默降级。**

### 4.2 胶片模拟：`FilmSimLook` 参数化引擎

每种模拟的数据结构（纯值类型，可单测）：

```swift
struct FilmSimLook {
    let id: String            // "classicNeg"
    let displayName: String   // "CLASSIC Neg."
    let curve: [SIMD2<Float>] // 影调曲线控制点 5–7 个
    let matrix: [Float]       // 3×3 通道混合（R/G/B 交叉项）
    let saturation: Float     // 0.6–1.3
    let temperatureBias: Float // 冷/暖偏置（RAW 域之后）
    let tintBias: Float
    let colorChrome: Float    // 高饱和区额外饱和（模拟 Fuji Color Chrome）
    let grain: SIMD2<Float>   // 强度 / 颗粒大小
    let vignette: Float
    let isMonochrome: Bool
}
```

v1 先做 10 种，名称与倾向：

| 模拟 | 倾向 | 近似要点 |
|---|---|---|
| PROVIA / STANDARD | 中性基准 | 曲线接近线性，轻微 S |
| VELVIA / VIVID | 高饱和高对比 | 通道增益 + 饱和度 + 高光滚降 |
| ASTIA / SOFT | 柔和、肤色优先 | 抬暗部、降对比、橙红通道保护 |
| CLASSIC CHROME | 低饱和冷调 | 整体降饱和 + 蓝青偏移 |
| CLASSIC Neg. | 高对比、暗部暖 | 阴影加暖、青绿压暗 |
| PRO Neg. Std / Hi | 低饱和、肤色准 | 矩阵偏中性，饱和 −15% |
| ETERNA | 电影感、低饱和 | 高光平、黑点抬、饱和 −25% |
| ACROS | 黑白高对比 | 去色 + 红/蓝通道混合 + 颗粒 |
| MONO / SEPIA | 黑白/棕褐 | 去色 + 棕褐色矩阵 |
| REALA ACE | 新一代均衡 | 中低饱和、亮部自然 |

**强度**：0–100% 不是简单 mix，而是「所有参数向中性值插值」——曲线点线性插值、饱和/颗粒线性缩放、黑点保持不动。用户拖到 0 时应当**逐字节等于未套模拟的 RAW 渲染**（这点写进单测）。

### 4.3 编辑参数模型 `RawAdjustments`

```swift
struct RawAdjustments: Codable, Equatable {
    var filmSim: String = "provia"
    var simStrength: Double = 100     // 0...100
    var exposureEV: Double = 0        // -2...+2（RAW 域）
    var temperature: Double = 0       // -100...+100（相对机内 WB）
    var tint: Double = 0
    var highlight: Double = 0         // 0...100 高光恢复
    var shadow: Double = 0            // 0...100 暗部提亮
    var contrast: Double = 0          // -50...+50
    var saturation: Double = 0        // -50...+50
    var clarity: Double = 0           // -50...+50
    var grain: Double = 0             // 0...100
    var vignette: Double = 0          // 0...100
}
```

- 硬限幅写在模型里（与 `DevelopPlan.Cap` 同风格），**不允许 UI 绕过**。
- 非破坏：RAF 原件不动；参数写 sidecar JSON（`RAFStore/Raw/xxxx.RAF.json`），随时重进编辑器继续调。

### 4.4 输出

- 静图：`CGImageDestination` 写 HEIC（q0.95）或 JPEG，带上原 EXIF（拍摄时间、镜头、机型、GPS），写 `UserComment` 记录「模拟 + 参数」，方便回溯。
- Live 图：编辑器产出的静图 → `MotionRenderer` 生成 2 秒运镜 MOV → 打同一 UUID → `PHAssetCreationRequest` 提交 `.photo + .pairedVideo`。**复用现有全链路，不新增协议工作。**
- 尺寸：RAW 全尺寸 26MP 输出；Live 图按现有 2–3 秒约束，静图长边不变（有相册兼容性风险的话可先限 4000 长边）。

---

## 5. 管线顺序（顺序错了颜色会崩）

```
① CIRAWFilter 解码（中性，RAW 域：曝光 / WB / 高光恢复 / 降噪 / 镜头校正）
② 方向烘进像素（EXIF orientation → 1）
③ 模拟的影调曲线（先补基础影调，再做风格）
④ 模拟的通道矩阵 + 饱和度 + Color Chrome
⑤ 用户调节：对比 / 清晰度
⑥ 颗粒 / 暗角（按输出尺寸归一化，预览与全尺寸观感一致）
⑦ 水印（在最终色彩空间里画）
⑧ 编码（HEIC/JPEG，一次编码）+ 写 sidecar
```

规则：

- RAW 域操作（①②）永远在最前，否则信息已经丢了。
- 模拟曲线在 WB 之后：WB 未纠正时压曲线会把色偏一起压进去。
- 颗粒按**输出像素尺寸**换算，不能按屏幕点，否则预览和成片颗粒粗细对不上。
- 编码只做一次；水印与颗粒都在这之前完成。

---

## 6. 性能与交互预算（iPhone 15 Pro 估算）

| 阶段 | 预算 | 手段 |
|---|---|---|
| 预览解码（长边 ~2000px） | 30–80ms | `isDraftMode` + `scaleFactor` |
| 预览整链渲染 | 50–120ms | Core Image + Metal，复用 `AutoDeveloper` 的 `CIContext` 策略 |
| 拖动响应 | P95 < 120ms | 滑块 16–50ms 防抖 + **取消上一次渲染**（渲染 token） |
| 全尺寸 26MP 渲染 + 编码 | 0.8–2.5s | 异步队列，UI 显示进度；必要时 `CIContext.writeHEIFRepresentation` |
| Live 图额外运镜 | 0.6–1.2s | 现有数据（60 帧 1440 长边） |
| 内存峰值 | 预览 < 100MB；全尺寸 < 600MB | 不缓存中间结果；全尺寸分阶段释放；必要时分块 |

关键交互设计：

- 拖动时只渲染 draft；松手 150ms 后再出全质量预览（避免每次都跑 26MP）。
- 切换模拟走同一个 draft 通道，**不重新解码 RAW**（`CIRAWFilter` 的 `outputImage` 是懒加载的，保留 filter 实例即可）。
- 前后对比：长按显示「未套模拟的 RAW 渲染」；对比的是同一解码结果，不是原 JPEG。

---

## 7. 架构改动（文件级）

新增目录 `FujiLive/Raw/`：

| 文件 | 职责 |
|---|---|
| `RawImage.swift` | RAF 来源（URL/Data）、`CIRAWFilter` 解码、内嵌 JPEG 降级、元数据与方向、能力探测（是否可解） |
| `FilmSimLook.swift` | 模拟参数表 + Core Image 应用链（纯逻辑部分可测） |
| `RawAdjustments.swift` | 参数模型 + 限幅 + 插值 + Codable |
| `RawDeveloper.swift` | 预览渲染 / 全尺寸渲染 / 编码 / sidecar 读写 |
| `RawEditorModel.swift` | `@MainActor` 状态机：当前参数、渲染防抖与取消、导出进度、错误 |
| `UI/RawEditorView.swift` | 胶片模拟横条、滑块组、前后对比、导出按钮、降级提示 |

改动现有文件：

| 文件 | 改动 |
|---|---|
| `AppState.swift` | 新增 `openRAWEditor(for:)`、`exportEditedRAW(...)`；RAW 点击改为「下载整份 RAF → 进编辑器」（现在只取内嵌 JPEG） |
| `BrowseView.swift` | RAW 单元格点击进编辑器；长按菜单加「用内嵌 JPEG 编辑」兜底 |
| `USBCameraSource.swift` | 复用现成 `downloadFile` 拉整份 RAF；加进度文案 |
| `RAFStore.swift` | 增加 sidecar 目录与「最近编辑」查询；保留策略不变 |
| `SettingsView.swift` | 新增「RAW 编辑」区块：能力探测结果、模拟列表预览、清晰度/颗粒默认值 |
| `docs/` | 需求文档 §6 从「可行性判断」升级为「已实现 + 近似说明」 |

测试（延续现有 55 个用例的规模）：

- `FilmSimLookTests`：10 种模拟参数合法（曲线单调、矩阵行列式非 0）、强度 0 = 中性、强度插值边界。
- `RawAdjustmentsTests`：限幅、Codable 往返、sidecar 版本迁移。
- `RawImageTests`：非法/截断 RAF 不崩溃、内嵌 JPEG 降级路径、方向处理。
- 现有 `RAWPreviewTests` / `FujiFilmSimTests` 不动。

---

## 8. 验收指标

| 维度 | 指标 |
|---|---|
| 记录模拟保真 | 与机内内嵌 JPEG 同模拟对比，ΔE2000 中位数 < 3（不做 LUT 时的现实目标） |
| 切换可辨识 | ≥ 8 种模拟肉眼可区分；盲测偏好率 > 80% |
| 交互 | 拖动 P95 < 120ms；切换模拟 < 700ms 出图 |
| 导出 | 26MP 静图 P95 < 3s；Live 图 P95 < 5s |
| 非破坏 | RAF 原件 SHA256 不变；sidecar 可完整回滚 |
| 兼容 | 未压缩 RAF 必过；压缩 RAW 明确提示并降级，不报错弹窗卡死 |
| 入口 | 从胶卷到编辑器 ≤ 2 次点击 |

---

## 9. 里程碑

| 阶段 | 内容 | 预估 | 风险 |
|---|---|---|---|
| **M1** 解 RAW 通 | `RawImage` + `CIRAWFilter` + 内嵌 JPEG 兜底 + 只读预览；真机测解码耗时与压缩 RAW 行为；能力探测（`supportedCameraModels` 里有没有 X-M5、`supportedDecoderVersions` 有哪些） | 1–2 天 | 中（压缩 RAW 可能解不开） |
| **M2** 模拟可切 | `FilmSimLook` 10 种 + `RawAdjustments` + 交互预览（防抖/取消）+ 单测 | 2–3 天 | 中（调色观感需要来回对） |
| **M3** 能出片 | 全尺寸静图导出 + Live 图导出 + sidecar + 浏览入口 | 1–2 天 | 低（复用现有链路） |
| **M4** 保真升级 | 机内 JPEG 配对校准 LUT、参数重放、批量套用 | 后续 | 中（要采集数据） |

建议先做 M1 的「能力探测」：在设置→诊断里加一项，拿一张真机 RAF 跑一遍 `CIRAWFilter`，把 decoder 版本、全尺寸、耗时、是否成功打到日志里。**这一项通了，后面全是常规工作量；不通就要重新评估路线。**

---

## 10. 风险与待确认

**技术风险**

1. **压缩 RAW 解码**：设备侧若返回 nil，只能降级到内嵌 JPEG（13MP）。需要用户拍一张压缩 RAW 实测。
2. **模拟保真度预期**：UI 上必须写「近似」。建议每个模拟加一行小字说明差异方向（例如「近似 Classic Neg.：暗部更暖，饱和略低」）。
3. **色彩管理**：RAW 中性解码默认落在什么空间、输出用 sRGB 还是 Display P3，需要定一次并全局统一（现有 JPEG 链路是 sRGB）。
4. **Live 图尺寸**：26MP 静图 + 2 秒 1440 视频，相册能收，但体积会到 8–10MB；用户可能在意。
5. **与现有「直出」冲突**：编辑器产出的图必须跳过 `AutoDevelop`，否则会被再调一次；在 `deliverPhoto` 入口按「已编辑」标记短路。
6. **性能兜底**：iPhone 12/13 上 26MP RAW 全链路可能超过 5s，需要「预览分辨率」与「导出分辨率」分离，并允许导出降采样。

**产品待你确认**

1. **目标机型**：只保 X-M5，还是要兼容 X-T5 / X100VI / X-H2？（不同机身的 RAF 结构、模拟列表、压缩格式都可能不同）
2. **保真期望**：「近似 + 明确标注」可以接受，还是希望我做 M4 的校准 LUT（需要你配合拍一组 RAW+JPEG 样张）？
3. **编辑范围**：v1 只做全局（曝光/WB/影调/模拟/颗粒），还是必须带裁剪、局部调整、拉直？
4. **输出形态**：静图 / Live 图 / 都要？编辑后是否需要在相册里能「重新打开继续调」（需要 sidecar + 索引，工作量 +1 天）？
---

# 附录 A · 业界实现调研（2026-11-28）

> 调研问题：后期软件是怎么实现「换富士胶片模拟」的？富士官方文档怎么说？

## A.1 一句话结论

**真模拟只有一种实现方式：让相机自己算。** 富士的官方路径是「机内 RAW 转换」和「X RAW STUDIO 借相机处理器算」，LUT 永远不出机身。其余所有后期软件（Adobe、Capture One、SILKYPIX、开源工具）都是**自研近似**，区别只在近似做得多细、有没有官方合作授权。

## A.2 富士官方文档怎么说

**① 机内 RAW 转换（播放菜单 → RAW CONVERSION）**
X-M5 官方手册原文：*"Even if you don't have a computer, you can use the camera to modify RAW pictures and save them in other formats."*
可选设置项明确包含：`FILM SIMULATION`、`MONOCHROMATIC COLOR`、`GRAIN EFFECT`、`COLOR CHROME EFFECT`、`WHITE BALANCE`、`WB SHIFT`、`TONE CURVE`、`COLOR`、`SHARPNESS`、`HIGH ISO NR`、`CLARITY`、`COLOR SPACE`、`HDR MODE` 等。
→ 即：**换模拟是 RAW 转换的一个参数**，由机身图像处理器执行。

**② X RAW STUDIO（电脑端）**
X-M5 手册「RAW Processing」页原文：*"Using X RAW STUDIO, you can harness the power of the camera's image processing engine when processing RAW pictures on a computer."*
使用前提：`CONNECTION MODE` 选 `USB RAW CONV./BACKUP RESTORE`，USB 连相机后由相机执行转换。
第三方报道（凤凰网 2017 / CSDN）也一致：X RAW STUDIO 用的是机身 X-Processor Pro 计算，不是电脑 CPU；机内 RAW 转换的全部参数（含胶片模拟）都能在软件里调。

**③ 官方认可的软件清单（X-M5 手册「Software and Services」）**
- `RAW FILE CONVERTER EX powered by SILKYPIX`（由 Adwaa 提供）
- `FUJIFILM RAW Converter`（**由 Capture One A/S 提供**）
- `Capture One`
- `FUJIFILM X RAW STUDIO`

→ 富士的电脑端 RAW 转换能力，一部分是**授权给第三方引擎**做的（SILKYPIX / Capture One），一部分是「借相机算」（X RAW STUDIO）。

## A.3 后期软件的实现分类

| 类别 | 代表 | 做法 | 保真度 |
|---|---|---|---|
| 官方 · 借相机算 | X RAW STUDIO | 电脑把 RAF 交给相机，相机用 X-Processor 转换后回传 JPEG | **等于机内** |
| 官方 · 授权引擎 | SILKYPIX 版 RAW FILE CONVERTER EX、Capture One 版 FUJIFILM RAW Converter | 厂商级实现，闭源 | 很接近（官方背书） |
| 第三方 · 自研配置文件 | Adobe Lightroom / ACR | `Camera Matching` 配置文件（.dcp），官方描述是 *"designed to mimic your camera JPEG"*，且**并非所有机型都有** | 近似（观感接近，非逐像素） |
| 第三方 · 社区 LUT | abpy/FujifilmCameraProfiles、RawTherapee / darktable 的 HaldCLUT 工作流 | 从 Adobe 的 Fuji profiles 反推 DCP + 3D LUT（.cube / HaldCLUT PNG） | 近似（依赖参考样本质量） |
| 元数据绕过 | chr1sc2y/fujifilm-converter | 改写 RAW/DNG 的 EXIF 机型，让 Lightroom 以为是富士机身，从而解锁富士 profiles | 仍是 Adobe 的近似，只是「骗门禁」 |

**关键旁证**：社区项目 abpy/FujifilmCameraProfiles 的 README 明确写「这些 LUT/DCP 基于 Adobe Camera Raw / Lightroom 里富士的 camera matching profiles」，并列出 Provia / Velvia / Astia / Classic Chrome / Pro Neg Std & Hi / Eterna / Reala Ace 等——说明**连 Adobe 的富士模拟也是自研反推**，不是富士官方数据。

## A.4 RAW 文件里到底有什么（ExifTool 证据）

ExifTool 官方标签库 `FujiFilm.pm`：

```
0x1401 FilmMode：0x000 F0/Standard (Provia) · 0x200 Velvia · 0x300 Studio Portrait Ex
                0x500/0x501 Pro Neg Std/Hi · 0x600 Classic Chrome · 0x700 Eterna
                0x800 Classic Negative · 0x900 Bleach Bypass · 0xa00 Nostalgic Neg · 0xb00 Reala ACE
0x1003 Saturation：黑白系（B&W / ACROS / SEPIA 的编码位置）
```

标签注释还写了 *"this doesn't seem to work for the X100"* —— 说明**机型相关、不保证所有机身都齐**。
本仓库 `docs/自动P图直出-需求分析.md` §6.1 也实测过：X-M5 的 RAF 里 MakerNote 有 77 条 IFD，含锐度、饱和、WB 微调、Clarity、颗粒。

→ 结论：**文件里有「用了哪种模拟」的枚举和一组参数，没有「那个模拟长什么样」的 LUT。**

## A.5 对我们 App 的结论（方案更新）

1. **主路径不变**：近似引擎（12 种 look），这是 Adobe / 社区都在走的路，方向没错。
2. **新增可选研究项「借相机算」**：
   - 若相机连着（USB），按 X RAW STUDIO 的模式（`USB RAW CONV./BACKUP RESTORE`）把 RAF 交给相机、指定模拟，取回 JPEG → **100% 真模拟**。
   - 代价：需要逆向该模式下的 PTP 命令（USB 抓包 X RAW Studio ↔ 相机），且必须相机在场。
   - 额外价值：可以让相机按 12 种模拟各渲一张参考图，作为**校准真值**来拟合我们的近似引擎（比人工拍色卡更准），直接喂给 M4 的 LUT 校准。
3. **不做**：EXIF 伪装（让 Lightroom 认富士）那条路——对 App 内渲染没有帮助，且属于破坏元数据的 hack。
4. **保真度表述**：UI 上继续标注「近似」，因为连 Adobe 的 camera matching 都只是 *mimic*，不是 equals。

## A.6 参考链接

- X-M5 手册 · RAW CONVERSION：https://fujifilm-dsc.com/en/manual/x-m5/playback/menu_playback/
- X-M5 手册 · RAW Processing（X RAW STUDIO）：https://fujifilm-dsc.com/en/manual/x-m5/connections/raw/
- X-M5 手册 · 官方软件清单：https://fujifilm-dsc.com/en/manual/x-m5/technical_notes/software/
- Adobe 相机配置文件（Camera Matching 说明，Lightroom Queen）：https://www.lightroomqueen.com/camera-profiles/
- 社区 DCP/LUT 项目：https://github.com/abpy/FujifilmCameraProfiles
- 元数据绕过的社区工具：https://github.com/chr1sc2y/fujifilm-converter
- ExifTool 富士标签表：https://github.com/exiftool/exiftool/blob/master/lib/Image/ExifTool/FujiFilm.pm

---

# 附录 B · 「借相机算」真机验证结果（2026-11-28）

> 器材：FUJIFILM X-M5（VID 0x04CB / PID 0x030C，USB 3.0）+ macOS 27.2
> 样本：`DSCF0006.RAF`（57,425,152 字节，拍摄时 CLASSIC Neg.，内嵌 JPEG 4.4MB）

## B.1 结论

**完全可行，且 iOS 的 ImageCaptureCore 路径已实测跑通。** 不需要 libusb、不需要越狱、不需要相机 SDK。

## B.2 协议实测（rawji / libusb）

| 步骤 | 结果 |
|---|---|
| SendObjectInfo(0x900C, format=0xF802, "FUP_FILE.dat") | OK |
| SendObject2(0x900D, 54.8MB) | OK |
| GetDevicePropValue(0x1015, 0xD185) | 629 字节（X-M5 的转换配置） |
| SetDevicePropValue(0x1016, 0xD185) 写 632 字节标准格式 | OK |
| SetDevicePropValue(0x1016, 0xD183, [1,0]) 触发 | OK |
| GetObjectHandles → GetObject(0x1009) | 拿到 6240×4160 全尺寸 JPEG |
| **单张总耗时（含 55MB 上传+转换+下载）** | **2.2–2.3 秒** |
| 外来 RAF（X-T30） | `0xD185` 读回 `0x2002` → 同机身限制确认 |

输出 EXIF 校验：
- 指定 `velvia` → `FilmMode 0x1401 = 0x200` ✔
- 指定 `classicneg` → `0x800` ✔
- 指定 `acros` → `Saturation 0x1003 = 0x500`（黑白系不放 FilmMode）✔
- 同模拟重出（CLASSIC Neg.）对比机内内嵌 JPEG：平均绝对差 **0.74/255**（95 分位 3.0）→ 基本逐像素一致
- 换 VELVIA/ACROS 对比原图：9.31 / 7.22（确实换了风格）

## B.3 iOS 同款 API 实测（ImageCaptureCore）

用和 App 完全相同的 `ICDeviceBrowser` + `requestSendPTPCommand` 写探针，X-M5 上完整跑通 8 步：

```
[1] 0x1001 GetDeviceInfo           → OK, 365B
[2] 0x900C SendObjectInfo          → OK
[3] 0x900D SendObject2(54MB)       → OK, 1.6s
[4] 0x1015 [0xD185] 读配置          → OK, 629B
[5] 0x1016 [0xD185] 写 VELVIA 配置  → OK（632B 标准格式被接受）
[6] 0x1016 [0xD183] 触发转换        → OK
[7] 0x1007 轮询句柄                 → handle=2
[8] 0x1009 GetObject               → OK, 11,088,920B JPEG
```

输出与 rawji 路径的 VELVIA 结果平均绝对差 **0.298/255**（仅 JPEG 编码差异）→ 两条实现等价。

## B.4 工程注意事项（血泪）

1. **会话必须关干净**：ICC 侧会话若中途中止（进程被杀/命令失败未收尾），相机会停在「会话已打开」状态，之后 ICC **永远枚举不到它**，必须让用户拔插 USB 或重启相机。App 里所有失败路径都要 `requestCloseSession`。
2. **必须切 USB RAW CONV./BACKUP RESTORE 模式**：这个模式下 ICC 能枚举（拔插后），但无法列文件；CARD READER 模式不能做转换。
3. **同机身限制**：只接受本机拍过的 RAF，外来 RAF 在 `0xD185` 读回 `0x2002`（上传阶段不拒，别把上传成功当成功）。
4. **配置写回格式**：读是 629 字节，标准写 632 字节（header n_props=29 + IOPCode + 参数区 offset 0x201，29×UInt32）。FilmSimulation 是第 7 项（offset 0x201+28）。取值：Provia=1、Velvia=2、Astia=3、ProNegHi=4、ProNegStd=5、B&W=6…（Monochrome Ye/R/G=7/8/9）、Sepia=0xA、ClassicChrome=0xB、ACROS=0xC（+Ye/R/G=0xD/E/F）、Eterna=0x10、ClassicNeg=0x11、BleachBypass=0x12、NostalgicNeg=0x13、RealaAce=0x14。
5. **as-shot 保留策略待定**：rawji 用「默认参数 + 指定模拟」重建 profile，会覆盖拍摄时的其他配方参数（所以默认跑出来是 PROVIA）。若要「只换模拟、保留当时的配方」，需要改为读取 629B 原配置后只改模拟那一格再写回（629 字节写回在 X-T50 上有成功记录，X-M5 待测）。
6. **速度**：单张 2–4 秒（含上传），10 张约 25–40 秒；相机电池会消耗，批量时注意电量。
7. **相机必须在场**：这条路线无法做到「回家没相机也能换」，只能「相机连着时批量重出」。

---

# 附录 C · 落地完成（2026-11-29）

> 本方案已按「借相机算」路线落地，正文里的「近似引擎（FilmSimLook）」被真机路线取代，保留仅作背景。

## C.1 最终实现

| 能力 | 状态 | 说明 |
|---|---|---|
| RAW 真机换模拟 | ✅ | 上传 RAF → 0xD185 只改模拟格 → 触发 → 下载，单张 2–4s |
| 相机真预览 | ✅ | 0xD183=0 出 640×480 缩略图，0.3–0.5s，与成片同源 |
| 默认「拍摄时模拟」 | ✅ | 从 0xD185 配置里读 FilmSimulation 作默认选中 |
| 批量换模拟 | ✅ | 多选 → 统一风格 → 串行转换，进度/失败清单 |
| 别机身防护 | ✅ | 先比对 RAF 机型与当前相机，避免上传后才 0x2002 |
| 会话卫生 | ✅ | 失败/后台/关闭都强制 `requestCloseSession` |
| 电量提示 | ✅ | 读 0xD36A；批量前低于 25% 提醒 |
| 视频转 Live 元数据 | ✅ | 写入 `still-image-time` 定时元数据轨，与原生一致 |

## C.2 关键常量（已真机验证）

- 上传文件名 `FUP_FILE.dat`，ObjectFormat `0xF802`
- 转换配置 `0xD185`：读 629B、写回 629B（补零到 632）即可，**只改 offset `0x201+7*4` 的 4 字节**
- 触发 `0xD183`：`1` 全尺寸、`0` 缩略图（`2` 被拒，`0x201C`）
- 模拟编码：Provia=0x01 … ClassicNeg=0x11、Bleach=0x12、Nostalgic=0x13、RealaAce=0x14
- 同机身限制：外来 RAF 在上传后读 `0xD185` 时返回 `0x2002`

## C.3 未采纳

- ✗ 参数化近似引擎（FilmSimLook）：实测相机真渲染后无必要
- ✗ 校准 LUT：真机路线已是逐像素一致（同模拟重出 vs 内嵌 JPEG 平均绝对差 0.32/255）
- ✗ EXIF 伪装让 Lightroom 认富士：对 App 内渲染无帮助
