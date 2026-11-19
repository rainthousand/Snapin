# ScreenPin AI Agent 方向：市场调研与方案 Review

- 受众：ScreenPin 产品与工程决策者
- 日期：2026-09-08
- 范围：macOS 截图、Agent Computer Use、MCP 屏幕上下文、隐私与本地交付
- 假设：先服务使用 Codex、Claude Code、Cursor 等工具的开发者/QA；不在首版提供点击和输入

## 直接结论

这是一次好的产品嗅觉，方向判断约 8/10；但“截图 + OCR + MCP”自身只有约 3/10 的差异性。建议把 ScreenPin 定位为：**用户授权优先的 macOS 屏幕上下文 Broker**。它让用户决定 AI 看哪里、看多久，并向 Agent 返回低延迟、可定位、可脱敏、可追溯的上下文。

不要放弃人类截图产品。现有截图体验是入口、授权界面与分发渠道，也是区别于开发者命令行项目的核心资产。

## 已验证的市场事实

1. 模型厂商已经把截图循环变成标准 Agent 能力。OpenAI 的 Computer-Using Agent 以截图完成感知—推理—动作循环；其公开初期 OSWorld 成功率为 38.1%，也明确建议人类监督。Anthropic 同样把截图作为 Computer Use 的输入，并明确指出超分辨率图片的隐式缩放、Retina DPR 与坐标换算会直接导致点击偏移。[OpenAI CUA](https://openai.com/index/computer-using-agent/) · [Anthropic Computer Use 最佳实践](https://claude.com/blog/best-practices-for-computer-and-browser-use-with-claude)
2. 直接竞争已经出现。Peekaboo 是 MIT 开源的 macOS CLI/MCP 截图与控制层，当前 GitHub 约 5.1k stars，并向 Codex、Claude Code、Cursor 暴露 screenshot/see/click 等工具。[Peekaboo GitHub](https://github.com/openclaw/Peekaboo) · [Peekaboo MCP](https://peekaboo.sh/MCP.html)
3. “屏幕上下文供 Agent 使用”已有商业尝试。screenpipe 采用事件触发、Accessibility 优先/OCR 兜底、本地 SQLite、MCP 与 REST API；官方列出的付费方案从个人到企业覆盖 $25/月、$50/席/月和 $150/席/月。它验证了需求与收费尝试，但产品心智偏 24/7 记忆，而不是用户主动、精确、短期地分享上下文。[screenpipe 官方介绍](https://screenpipe.com/about)
4. 传统截图产品仍有成熟付费市场。CleanShot 官方称服务 25 万以上用户，基础版 $35 买断、Pro $10/用户/月。说明“速度、审美和顺手”本身仍是购买理由，AI 能力不应破坏截图主链路。[CleanShot 官网](https://cleanshot.com/) · [CleanShot 定价](https://cleanshot.com/pricing)
5. MCP 官方安全原则与该定位一致：用户应明确同意数据访问、看见工具何时被调用，并能拒绝或停止调用；本地 stdio 传输不等于已经解决 Agent 身份和授权。[MCP Tools](https://modelcontextprotocol.io/specification/draft/server/tools) · [MCP Authorization](https://modelcontextprotocol.io/specification/2025-06-18/basic/authorization)

## 市场版图

| 类别 | 代表 | 强项 | ScreenPin 不应正面复制 |
|---|---|---|---|
| 模型厂商 Computer Use | OpenAI、Anthropic | 模型、动作规划、安全分类器 | 自研模型和通用 Agent |
| macOS Agent 控制层 | Peekaboo | CLI/MCP、截图、点击、开源生态 | screenshot/click 命令集合 |
| 屏幕记忆层 | screenpipe | 24/7 采集、搜索、音频、历史 | 常驻记录一切与第二大脑 |
| 浏览器基础设施 | Browserbase/Stagehand | 云浏览器、身份、会话、自动化 | 浏览器云与代理网络 |
| 人类截图工具 | CleanShot、Snipaste、Shottr | 速度、选区、编辑、分享 | 放弃人类工作流去做纯 API |

## 真正的产品空白

- 人类截图工具懂交互，却不懂 Agent 的坐标、token、结构化结果和会话协议。
- Agent 工具懂 API，却通常缺少成熟的框选、标注、打码、预览和可见授权体验。
- 24/7 记忆产品的隐私心智很重；“仅一次、仅这个窗口、仅这个区域、仅十分钟、仅变化时”的授权仍有产品空间。
- 全图 PNG 会浪费带宽和视觉 token。Agent 更需要图像、OCR/AX 元素、DPR/坐标映射、窗口元数据、变化区域与证据散列的组合。

## 推荐定位

> ScreenPin is the consent-first visual context bridge between your Mac and any AI agent.

中文表达：**让用户决定 AI 看哪里、看多久；让 Agent 得到可理解、可定位、可验证的屏幕上下文。**

北极星体验不是“Agent 能截图”，而是：用户或 Agent 提出观察意图后，两秒内获得恰当范围的可信上下文，用户始终知道分享了什么。

## 架构 Review

现有底座约可复用 60%：ScreenCaptureKit 多显示器并发、像素预算、取消/超时、Vision 后台 OCR、PNG 编码、默认关闭的本地历史以及滚动截图 SCStream 原型都可继续使用。

当前不能直接把 `CaptureController` 包成 MCP：它和主线程、窗口、选区、剪贴板、历史生命周期耦合；`Snapshot` 缺少窗口、显示器、DPR 和来源元数据；OCR 把 bounding box/confidence 丢弃；静态 busy 也不足以承载多客户端队列。

目标分层：

1. `ScreenPinCore`：CaptureRequest/Result、OCRDocument、坐标变换、diff、redaction、协议版本。
2. `ScreenPinCapture`：CaptureEngine actor、WindowInventory、Vision OCR、编码与 SCStream。
3. `ScreenPinApp`：现有 UI，加 ConsentCoordinator、状态指示与急停。
4. `AgentBroker`：由已经取得 TCC 权限的 ScreenPin.app 持有本地 socket 和策略。
5. `screenpin-mcp` / `screenpinctl`：无录屏权限的薄客户端，只通过 Broker 请求。

必须坚持 ScreenPin.app 是唯一采集进程，否则 helper 会以新的进程/签名身份申请录屏权限，重演此前的 TCC 问题。

建议的结果协议：

```json
{
  "captureID": "cap_...",
  "createdAt": "...",
  "source": {"app": "Chrome", "window": "..."},
  "logicalFrame": {"x": 0, "y": 0, "width": 1280, "height": 720},
  "pixelSize": {"width": 2560, "height": 1440},
  "scale": 2,
  "imageResource": "screenpin://capture/cap_...",
  "textBlocks": [{"text": "Submit", "screenBounds": {}, "pixelBounds": {}, "confidence": 0.99}],
  "redactions": [],
  "sha256": "...",
  "expiresAt": "..."
}
```

## 三批产品路线

### 第一批：眼睛，不做手

- `capture_region`：Agent 请求后由用户框选。
- `capture_frontmost_window`：展示应用和窗口名，允许一次或拒绝。
- `inspect_capture`：返回 OCR block、条码、DPR 与坐标。
- `get_last_capture`：读取用户刚刚主动完成的截图，不重新录屏。
- `compare_captures`：返回变化区域和两张证据。
- 原图默认不进历史、剪贴板或永久磁盘；资源 0600、短 TTL。

### 第二批：受限观察

- 仅指定窗口/区域，1–2 FPS 或变化触发。
- SCStream 复用，先做缩略图/tile diff，变化后才编码和 OCR。
- 授权绑定客户端、应用、范围、次数和期限。
- 菜单栏持续显示“AI 正在查看”，提供全局急停。

### 第三批：隐私与治理

- 本地敏感信息检测、用户确认后的自动打码。
- 客户端管理、授权撤销、审计记录和团队策略。
- AX-first/OCR-fallback；只在视觉 grounding 必需时返回图片。
- 点击、输入、远程 Agent 只有在只读需求得到验证后再决定。

## 验证门槛

先以开发者、QA 和技术支持为目标用户做小规模 Alpha：

- 10 分钟内首次成功率 ≥ 40%。
- 激活用户第二周留存 ≥ 35%，留存用户每周中位调用 ≥ 5 次。
- 至少一半调用进入真实调试/工作任务，而不是只试一次。
- 对 30 个真实任务，与全屏截图和 Peekaboo 对比：任务成功率提升 ≥ 15%，图片传输量降低 ≥ 30%，坐标错误率 < 1%。
- 热态单屏无 OCR P95 目标 < 250ms；选区 OCR P95 < 1.5s；受限观察空闲 CPU < 3%。这些是工程目标，需要在目标机器上校准基线。
- 在收费前验证真实支付：活跃个人用户预付率 ≥ 10%，或取得 3 家五人以上团队的付费设计伙伴。

任何一组核心门槛明显失败，都应先修正定位，而不是扩展点击、长期记忆或云服务。

## 商业策略

- 免费：日常截图、OCR、贴图、基础只读 MCP，降低安装与生态门槛。
- 个人 Pro：Agent 工作流、变化比较、隐私遮挡、可搜索证据历史；测试 $29–39 买断，而不是立即锁定价格。
- Team：策略、审计、数据出口控制、保留周期、MDM/SSO；可测试 $8–12/人/月。
- 开源协议 schema、CLI/MCP adapter 和示例；保留原生授权 Broker、隐私与治理能力作为产品层。

公开分发前必须购买 Apple Developer 账号，使用 Developer ID 签名和公证。要求录屏权限的 Agent 产品如果显示未知开发者，会直接伤害最重要的“可信”定位。

## 决策

建议绿灯，但约束为“受控转向”：接下来把 30–40% 的产品投入放在 Agent 上下文主线，继续维护截图速度与核心 UX。先证明用户会反复让 Agent 看屏幕，再扩展持续观察和商业治理。

不做：24/7 记忆、内置大模型聊天、通用自动点击、Windows 优先、云同步。至少在第一批验证前不做。

## Claim-to-source ledger

- Computer Use screenshot loop / OSWorld 38.1%：OpenAI，2025-01-23，https://openai.com/index/computer-using-agent/
- Retina、分辨率与坐标风险：Anthropic，访问于 2026-09-08，https://claude.com/blog/best-practices-for-computer-and-browser-use-with-claude
- Peekaboo MCP/CLI 与 GitHub 信号：OpenClaw/Peekaboo，访问于 2026-09-08，https://github.com/openclaw/Peekaboo 与 https://peekaboo.sh/MCP.html
- screenpipe 能力、性能与定价：Negentropy Labs，访问于 2026-09-08，https://screenpipe.com/about
- CleanShot 用户与定价：Make The Web，访问于 2026-09-08，https://cleanshot.com/ 与 https://cleanshot.com/pricing
- MCP 授权和 human-in-the-loop：Model Context Protocol，访问于 2026-09-08，https://modelcontextprotocol.io/specification/draft/server/tools 与 https://modelcontextprotocol.io/specification/2025-06-18/basic/authorization
- macOS 录屏权限：Apple，访问于 2026-09-08，https://support.apple.com/guide/mac-help/mchld6aa7d23/mac

