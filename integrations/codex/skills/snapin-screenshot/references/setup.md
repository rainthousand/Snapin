# 仅在 Snapin 工具不可用时读取

Skill 负责按意图选择截图能力，不能自行安装或启用 MCP。

1. Snapin.app 应位于 `/Applications/Snapin.app`，打开应用，在设置中开启“允许本机 AI Agent 通过 Snapin 获取截图”，并完成 macOS 录屏授权。
2. 优先让用户在 Snapin 设置中点“连接 Codex”，同时配置 MCP 和截图 Skill；已有冲突配置会被保留。如果需要命令行接入，在用户要求接入/安装的范围内，可用 `codex mcp add snapin -- /Applications/Snapin.app/Contents/Helpers/snapin-mcp` 注册。先检查 `codex mcp get snapin`；已有配置不要覆盖，不打印其他服务或凭据。
3. 重新载入 MCP 连接后调用 `screen_status`。缺少权限时停止并给出设置入口，不循环请求授权。

本地 skill 安装后会被 Codex 自动发现并按描述匹配；如果未出现，重启 Codex。自动匹配不是每一轮强制加载全部正文，也不保证任意含糊表达都会触发。无需 `$snapin-screenshot`，但显式调用仍可用。

截图 API 默认只返回内存图片。需要在回复中展示图片时，新版支持 `preview_file: true`，返回私有目录内的临时 PNG 路径；约 10 分钟后由运行中的 Snapin 或下次启动清理。这不是历史记录或永久保存，也不会写入剪贴板。

参考：[OpenAI 官方 skills 文档](https://learn.chatgpt.com/docs/build-skills)。
