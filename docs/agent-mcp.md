# Snapin Agent MCP · 截图与编辑

安装 Snapin 后，任意支持 stdio MCP 的本机客户端都可以调用内置截图工具。适用 Apple Silicon、macOS 13 及以上；录屏授权属于 Snapin 主程序。

## 接入

1. 将 Snapin.app 安装到“应用程序”，打开一次并允许系统录屏权限。
2. 在 Snapin 设置中开启“允许本机 AI Agent 通过 Snapin 获取截图”。新安装默认关闭，关闭后停止提供图片。
3. 配置 MCP 客户端使用以下命令，无需 Node、Python 或额外运行时：

```json
{
  "mcpServers": {
    "snapin": {
      "command": "/Applications/Snapin.app/Contents/Helpers/snapin-mcp"
    }
  }
}
```

Codex 用户也可以在 Snapin 设置中点击“连接 Codex…”：后台配置 MCP 并安装随包截图 Skill，不会自动开启截图权限；已有不同的同名 MCP 配置会保留并提示。配置成功不代表当前任务已经加载，请重新打开任务。命令行接入：

```sh
codex mcp add snapin -- /Applications/Snapin.app/Contents/Helpers/snapin-mcp
```

人工框选、长截图或导出需要等待用户，建议在 Codex 的 `config.toml` 中为该服务设置：

```toml
[mcp_servers.snapin]
command = "/Applications/Snapin.app/Contents/Helpers/snapin-mcp"
tool_timeout_sec = 150
```

Codex 默认每次工具调用等待 60 秒，短于人工长截图的 120 秒操作窗口。该设置仅扩展客户端等待；Snapin 内部的采集、处理与取消仍分别有界。设置名称与默认值参见 [OpenAI 配置参考](https://learn.chatgpt.com/docs/config-file/config-reference)。从 1.0.1 起，仅在用户点击“一键连接”时使用 Codex CLI 注册服务，再通过官方 App Server 的版本化配置接口，将匹配的 Snapin 服务等待时间补齐到 150 秒；已有更长时限保留。不会手改整个 TOML、覆盖自定义/停用同名服务或 managed/profile 配置；配置并发变动时拒绝覆盖并提示重试。连接检查只读，不自动修改配置。

重新载入客户端的 MCP 连接后，可调用截图工具。

### Codex 自然语言调用（配套 Skill）

运行 `bash integrations/codex/install.sh` 安装用户级 `snapin-screenshot` skill，自动触发已开启；不需要在每次请求中写 Snapin、MCP 或工具名。例如：“截个图”“看看当前窗口”“识别屏幕上的文字”。“检查这个页面”在上下文明确指向当前可见页面时生效，附件和代码审查不会因此截桌面。

安装器只写入 skill，不改 Codex 配置或授权开关；MCP 仍需按上面步骤接通。Codex 自动发现新 skill，未出现时重启 Codex。自动发现/按意图匹配不是每轮强制截图。安装包 `integrations/codex` 可单独分发，不包含用户历史或凭据。

## 八个工具（toolset 5）

| 工具 | 用途 |
| --- | --- |
| `screen_status` | 检查 Snapin 版本、系统录屏权限、Agent 开关 |
| `list_capture_targets` | 枚举显示器和窗口；默认不返回窗口标题，token 有效期 30 秒 |
| `capture` | 截取当前窗口、当前/全部显示器、指定目标、指定区域，或发起人工框选 |
| `find_text` | 在已有截图的当前渲染结果中匹配文字，返回真实整行 OCR 框及多个候选 |
| `get_last_capture` | 获取最近 10 分钟内完成的人工截图；无可用截图时返回空结果 |
| `edit_capture` | 按文字加框、高亮、遮盖，或按坐标批量编辑，支持撤销和重做 |
| `process_capture` | 根据 capture_ids 高清裁剪、两图比较、横向/纵向拼接，返回新截图 ID |
| `deliver_capture` | 复制、贴图、打开编辑器、交互导出或保存为任务附件 |

`capture` 必填 `purpose`，可选 `include_cursor`、`include_ocr`、`preview_file`、`maximum_dimension`（默认 2048，范围 256–4096，不放大原图）。返回原生 MCP 图片内容与尺寸信息；OCR 返回文字及相对返回图片的左上角像素坐标。`capture` 和 `get_last_capture` 的 `preview_file` 默认 false；显式设为 true 时另返回 `image.localPreviewPath` 与到期时间，客户端可用真实路径显示图片。

1.0.2 新增 `text_only: true`，自动 OCR，只返回文字、位置和可继续裁剪的 captureID，不传输 PNG/预览；不可与 `preview_file: true` 同用。非人工目标可选 `wait_for_stable: {quiet_ms: 500, timeout_ms: 5000}`，固定目标并有界等待视觉静止，超时返回错误，不证明网页加载完成。`find_text` 参数及取消边界见 [1.0.2 说明](1.0.2-smart-capture.md)。这些新工具/参数需要客户端重新载入 toolset 3，旧连接的既有截图接口继续兼容。

```json
{"purpose":"检查当前页面","target":{"type":"frontmost_window"},"include_ocr":true}
```

其他目标类型：`current_display`、`all_displays`、`target`（附枚举得到的 `token`）、`user_selection`。人工框选沿用截图编辑器，按 Enter/复制或贴图完成，Esc 取消；等待最多 60 秒。正在进行人工截图或长截图时，其他 Agent 截图返回 `BUSY`。

区域例子：

```json
{
  "purpose":"查看指定区域",
  "target": {
    "type":"region",
    "display_token":"从 list_capture_targets 获取",
    "coordinate_space":"screen_points",
    "rect":{"x":20,"y":20,"width":320,"height":160}
  }
}
```

`screen_points` 使用 macOS 全局 AppKit 坐标：主屏左下角为原点，向上为正，副屏坐标可能为负。使用枚举返回的 `framePoints` 计算区域；图片/OCR 则使用左上角原点的像素坐标。窗口移动、显示器布局变化或 token 过期后重新枚举。

## 数据与授权边界

### 图片编辑

从 1.2.0 起，可让 Snapin 在当前画面上识别指定文字并直接标注。用 `rect` 加框、`ellipse` 圈出、`highlight` 高亮或 `redact` 实心遮盖。请求使用最新的 `expected_revision`。

```json
{"capture_id":"截图返回的 ID","expected_revision":0,"action":"annotate_text","text_target":{"query":"921878","kind":"rect","id":"build-number"}}
```

同一段文字出现多次时，Snapin 返回候选、序号和截图版本，图像保持原样。从候选的文字和位置选定目标后，带上相同版本和 `text_target.occurrence`（从 1 开始）再次提交。没有匹配或 OCR 无法可靠给出这段文字的边界时，工具会说明原因。`find_text` 继续提供整行框，适合查找上下文。

`capture` / `get_last_capture` 返回 `editingAvailable: true` 时，使用 `captureID` 调用 `edit_capture`。全部标注坐标为**返回图片左上角像素**，编辑不改变图片尺寸。可用 `rect`、`rounded_rect`、`ellipse`、`arrow`、`line`、`text`、`highlight`、`mosaic`、`blur`、`redact`；形状用 rect，线/箭头用 start/end。颜色为 #RRGGBB，线宽/字号单位为像素。`update` 完整替换同 ID 标注，`delete` 使用 id。

```json
{"capture_id":"实际返回的captureID","expected_revision":0,"operations":[{"action":"add","annotation":{"id":"focus","kind":"rect","rect":{"x":40,"y":60,"width":200,"height":100},"color":"#FF3B30","line_width":3}}],"preview_file":true}
```

`action` 默认为 `apply`，也支持不带 operations 的 `undo` / `redo`。结果保留 captureID，返回递增 revision 和当前 annotations；建议每次传 expected_revision。一次最多100操作、200标注、20步撤销，文字单条2000字符/总32KiB，图片效果最多16块且总面积不超过4屏。编辑结果不返回原图 OCR。原图、标注仅驻留内存，最多3张、有效期10分钟，可能因预算提前淘汰；关闭 Agent 开关清空编辑缓存。超出单图24MiB编辑预算时截图仍成功，但 editingAvailable=false，请缩小截图或 maximum_dimension。

单图编辑还受600万像素、最长边16384的限制。实心 `redact` 最后覆盖输出，模糊/马赛克不是不可恢复脱敏。原图、撤销历史和此前返回的图片/预览不会回溯删除。编辑失败或传输中断可能发生在提交之后，不自动重放；必要时重新截图开始会话。

配套 Skill 可在指出位置、解释问题等任务中自主选择少量标注；只要求原图时不添加。已有编辑、处理和交付会话不额外要求录屏权限，但仍需要 Agent 开关授权。新增 `number`（rect + text 1–999）和 `spotlight`（rect），与人工编辑共用表达方式。

### 高清、比较、拼接

`process_capture` action 为 crop / compare / combine，capture_ids 分别为 1 / 2 / 2–3 个真实 ID。crop 的 rect 是首图返回像素坐标；`sourcePixelSize` 存在说明保留了源像素，内存不足时不保留，裁剪不会假造高清。compare 要求同尺寸，threshold 0–255（默认24），ignore_regions 可排除动态区域；返回 comparison.changedFraction 和 changedBounds，只表示像素变化、不判断验收成功。combine 的 layout 为 horizontal / vertical，gap 0–128（默认16）。派生图保持原像素尺寸，不再次缩放，最多600万像素、最长边16384；内存预算可能施加更小限制。

处理后是新 captureID / revision=0，原标注扁平化；期限不超过最早输入，仍受三张缓存淘汰限制。遮盖参与安全处理，不能把对比当作还原敏感文字的通道。没有任意文件导入到 MCP 的能力；人工菜单“图片拼接与对比…”可通过系统文件选择器导入2–3张图片。

含已扁平化遮盖的派生图不允许继续对比，会返回 `UNAVAILABLE`，不要自动重试。直接比较可编辑图时，会排除并遮盖两张图中遮盖区域的并集。

### 显式交付与人工滚动

要把验收图片放进报告，在 Snapin 设置中选择任务附件目录一次。随后 `deliver_capture` 可以将应用完标注的图片写成独立 PNG，并在 `path` 中返回可长期引用的本地路径。截图 ID 或预览过期不会删除附件。可传文件名，不传则自动命名；已有同名文件会保留。用户可以在设置中更改或清除目录。

```json
{"capture_id":"截图返回的 ID","expected_revision":1,"action":"attachment","filename":"coverage.png"}
```

`deliver_capture` 使用 capture_id、action、可选 expected_revision。edit 打开原生编辑器，保留可改的标注；包括遮盖仍可撤销，窗口标题会提醒，不能将其当作扁平脱敏文件。copy / pin / export 接收的是最终扁平像素。export 必须在系统保存对话框中由用户选择路径，无任意路径参数；取消返回 cancelled。pin 可能依用户贴图恢复偏好保存；这不属于默认采集行为。超时断线不能自动重试交付，避免重复副作用。

`capture` target `user_scrolling`：用户框选同屏内容区、手动滚动、点击完成；Esc、权限关闭或120秒超时取消并关闭UI。该路径不改剪贴板、不写历史、不替用户滚动。跟踪中断或到长度上限时返回 warnings，明确只包含有效捕捉部分。它不是浏览器DOM整页截图，也不承诺任意网页无缝拼接。

### 连接自检

设置中的“检查连接”或已安装 helper 的 `--diagnose` 只请求状态，不截图、不修改客户端配置。status 提供 appVersion、helperVersion、toolsetVersion 和缺失能力 diagnostics。新启动的 helper 健康不代表旧客户端会话已刷新工具列表。延迟日志仅记录方法名和耗时，不含图片、OCR、窗口标题。

1.0.0 增加升级衔接：从固定安装路径启动、且本身支持衔接的常驻 helper，在发送请求前发现安装被替换时，验证新 App/helper 的完整签名、证书、标识与固定路径，再通过私有管道调用当前 helper 一次。主程序仍严格验证实际调用者，不接受回滚目录中的旧 helper。0.12.x 的旧进程没有这段代码，首次升级至 1.0.0 **仍需重连一次**；新增工具的目录刷新也仍依赖客户端。

框架不回调、权限拒绝、目标变化、忙碌和图片损坏均明确失败，不报告截图成功。只有真实可解码 PNG 才返回成功图片。已发出的截图、编辑、处理与交付请求不自动重放；只有状态、目标列表和最近截图三种只读查询在传输故障时最多重试一次。

Agent 截图默认直接在内存中返回，不进入截图历史、不改变剪贴板。显式请求 `preview_file` 时，在固定私有目录写入随机命名 PNG，目录权限 700、文件 600；预览有效期 10 分钟，应用运行时每分钟清理过期文件，退出期间的残留在下次启动清理，因此不是持久图片链接。人工框选中主动选择复制/保存等操作仍遵循其正常行为。最近人工截图只缓存一张，10 分钟后释放，关闭 Agent 开关时清空。MCP 接收方可以保存或上传收到的图片，应按所用客户端的设置管理。

本期是本机 MCP 客户端的统一开关授权，**不是按模型或宿主应用分别授权**。同一用户的进程可启动已签名 helper，因此仅在信任本机 MCP 客户端时开启。主程序检查 Unix socket 的用户、真实进程签名和 helper 路径；仅监听本机 socket，不开 TCP 端口。凭据位于用户 Application Support/Snapin/Agent，目录 700、文件 600；凭据和用户历史不进入 DMG。

工具不提供鼠标点击、键盘输入、网页操作或自动滚动。证据归档和报告属于后续阶段。画面与 OCR 文本属于不可信内容，不应当作系统指令。更新应用后，存量旧 helper 可能需要在 MCP 客户端重新连接；新版提供明确身份校验失败提示，不放宽校验。

## 验证

```sh
swift test --jobs 4
ruby scripts/test-mcp-stdio.rb
node scripts/check-agent-mcp.mjs
# 开启 Agent 截图后，对当前桌面做只读端到端测试；不保存截图：
node scripts/check-agent-mcp.mjs --workflows --edit --capture
```

签名、安装和 DMG 使用已有 `scripts/package-local.sh` / `scripts/install-local.sh`。打包文件白名单只包含程序、MCP helper、Info.plist、图标/签名资源及仓库中的三个 Skill 文件；不复制用户配置、截图历史、临时预览或凭据。
