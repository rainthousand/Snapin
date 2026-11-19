# ScreenPin AI Agent 方向决策稿

日期：2026-09-08

## 结论

这是一次好的产品嗅觉，我给方向约 **8/10**。但“截图 + OCR + MCP”已经开始商品化，单独做这三个能力没有足够壁垒。

ScreenPin 应定位为：

> **用户授权优先的 macOS 屏幕上下文 Broker。** 让用户决定 AI 看哪里、看多久；让 Agent 得到可理解、可定位、可验证的屏幕上下文。

这是一次受控转向，不是放弃现有截图工具，也不是立刻做通用自动点击器。

## 为什么值得做

- OpenAI 和 Anthropic 都已把截图作为 Computer Use 的基础观察输入；OpenAI 公开的初期 OSWorld 成功率只有 38.1%，证明桌面 Agent 需求明确但可靠性和监督仍未解决。[OpenAI CUA](https://openai.com/index/computer-using-agent/) · [Anthropic 最佳实践](https://claude.com/blog/best-practices-for-computer-and-browser-use-with-claude)
- Peekaboo 已经提供 macOS CLI/MCP 截图与控制，GitHub 约 5.1k stars；说明开发者需求真实，也说明普通 screenshot MCP 很容易被免费替代。[Peekaboo](https://github.com/openclaw/Peekaboo) · [MCP 文档](https://peekaboo.sh/MCP.html)
- screenpipe 已在销售本地屏幕记忆、MCP 与 API，证明“屏幕上下文给 Agent”有商业尝试；它偏 24/7 记忆，ScreenPin 可以专注一次性、短期、精确授权。[screenpipe](https://screenpipe.com/about)
- CleanShot 官方称已有 25 万以上用户，基础版 $35，说明截图速度和 UX 本身是成熟价值，不能为 AI 功能牺牲。[CleanShot](https://cleanshot.com/) · [定价](https://cleanshot.com/pricing)

## ScreenPin 应占的位置

```text
人类熟悉的快速截图
        ↓
用户框选、标注、打码
        ↓
可见、可撤销的 Agent 授权
        ↓
PNG + OCR/AX + 坐标 + 窗口信息 + 差异 + 证据
        ↓
Codex / Claude Code / Cursor / 任意 MCP Agent
```

核心差异不是“能截图”，而是四件事：

1. 人与 Agent 使用同一份选区和标注。
2. 授权可以是一次、一个窗口、一个区域或十分钟。
3. 结果包含 OCR/AX、DPR 与坐标映射，而不只是 PNG。
4. 原图默认短期存在，用户看得见、能停止、可审计。

MCP 官方也要求清楚展示工具调用、获得用户同意并保留拒绝能力。[MCP Tools](https://modelcontextprotocol.io/specification/draft/server/tools)

## 架构结论

现有截图、OCR、取消、超时、多屏、内存预算和 SCStream 原型约可复用六成。但不能直接把当前 `CaptureController` 暴露给 Agent。

目标结构：

- `ScreenPinCore`：请求/结果、OCR document、坐标、diff、redaction。
- `ScreenPinCapture`：ScreenCaptureKit 与 Vision 的无 UI 引擎。
- `ScreenPinApp`：现有 UX，加授权状态机、观察指示和急停。
- `AgentBroker`：由 app 中的本地授权和资源服务。
- `screenpin-mcp` / `screenpinctl`：薄客户端，本身不获得录屏权限。

ScreenPin.app 必须是唯一截图进程，否则 MCP helper 会以新身份再次触发 macOS 录屏授权，重演此前的签名/TCC 问题。

## 三批路线

### 第一批：只读 Agent 眼睛

- `capture_region`
- `capture_frontmost_window`
- `inspect_capture`
- `get_last_capture`
- `compare_captures`
- 原生授权条：允许一次 / 本次会话 / 拒绝
- 返回 captureID、图片资源、OCR bbox、DPR、屏幕坐标、窗口元数据和 TTL

### 第二批：受限观察

- 仅一个窗口或区域
- 只在画面变化时返回
- 1–2 FPS 或变化触发，而非持续全速抓屏
- 菜单栏持续显示“AI 正在查看”
- 全局紧急停止与自动过期

### 第三批：隐私和治理

- 本地敏感信息识别及发送前打码预览
- AX-first、OCR-fallback，减少视觉 token
- Agent 客户端管理、授权撤销和审计
- 团队策略、数据出口控制和保留周期

点击、输入、远程 Agent 和 24/7 屏幕记忆应等验证后再决定。

## 先验证，再扩大

目标用户先选开发者、QA 和技术支持。Alpha 应用真实数据判定：

- 用户 10 分钟内完成首次 Agent 截图。
- 第二周仍使用，且不是只试一次。
- 与全屏截图、Peekaboo 对比，真实任务成功率提升、图片传输量下降、坐标映射稳定。
- 用户愿意为授权、隐私、证据和可靠性付费，而不是只为 screenshot API 付费。

建议的硬门槛：第二周留存 ≥ 35%；真实工作调用占比 ≥ 50%；30 个对比任务成功率提升 ≥ 15%；图片传输量下降 ≥ 30%；坐标错误率 < 1%。如果达不到，不扩展自动控制。

## 商业方向

- 免费：截图、OCR、贴图、基础只读 MCP。
- 个人 Pro：Agent 工作流、差异、隐私遮挡、证据历史；测试 $29–39 买断。
- Team：策略、审计、数据出口、MDM/SSO；测试 $8–12/人/月。
- 开源协议、CLI/MCP adapter 和示例，产品价值留在原生授权 Broker 与治理层。

公开分发前必须使用 Developer ID 签名和苹果公证。一个要求录屏权限却显示“未知开发者”的 Agent 工具，会直接破坏信任。

## 最终决策

建议绿灯，把接下来约 30–40% 的产品投入放到 Agent 上下文主线，同时继续守住截图速度和 UX。

成功命题不是“AI 能调用 ScreenPin 截图”，而是：

> **当越来越多 Agent 想看用户屏幕时，ScreenPin 替用户管理它们能看什么，并准确记录它们看到了什么。**
