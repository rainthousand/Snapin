# 1.0.5 本地恢复加固（2026-10-29）

- 三 agent 并行开发与主 agent 交叉 review；完整范围见 [本地可靠性验收](1.0.5-local-reliability.md)。
- MCP 直连/升级转接统一响应校验；私有 socket 回归验证断线、只读单次重试、截图不重放、错误响应拒绝、取消中断及后续请求恢复。不连接真实用户 token 或 broker。
- 更新前 1.0.4 实机：独立合成窗口五次 640×360 PNG（90/48/311/44/37ms，第 3 次含正确数字 OCR）；SHA/PNG CRC/像素流、编辑撤销/重做、稳定等待/纯文本/文字定位/裁剪、ping/按 ID 取消/后续明确截图通过。
- 最终常规回归：574 XCTest（1 项显式基准默认跳过）+ 15 Swift Testing，实际 588 项通过，0 失败；最终签名 helper 八工具 stdio 通过。toolset 3 / IPC 1 不变，未改工具 schema、用户授权或客户端配置。
- 已安装 App/helper 1.0.5 / build 70，单一主进程 PID 18697；原证书和授权保留。原 1.0.4 stdio helper PID 18492 始终不变，安装 helper inode 变化确认后，旧连接返回 App 1.0.5、helper 1.0.4、granted、ready，并完成以下实际图片测试。
- 升级后五张合成窗口 1024×576 PNG 均验证 SHA、分块 CRC、解压像素流及原生 image 内容一致，耗时 213/69/218/77/73ms，第 3 次正确数字 OCR；原图 SHA `ea050553a9d71c6ef46e00c9b1f01ae55b4b9f56bcb825cf96a88b694ebb8f52`。该阶段有实时截图，不将旧连接的状态查询当作通过。
- 同一旧连接编辑/撤销/重做为 revision 1/2/3，撤销恢复原图 SHA，重做恢复标注 SHA；稳定等待/纯文本/文字定位/保留像素裁剪通过（合计 604ms）。等待期间 ping 可响应，按 request ID 取消不返回图片，下一次显式截图成功。
- 当前 Codex 原生 MCP 另行实际截图并查看正确合成图、核对相同 SHA/数字 OCR；原生 `find_text` 返回正确行框。当前宿主 helper 保持 1.0.4，App 1.0.5、toolset 3、IPC 1、diagnostics 为空，无需重启或重注册。升级转接不宣称旧客户端目录已经刷新。
- 包精确白名单、arm64/macOS 13.0/系统依赖、strict/deep 签名、App/helper 版本和 DMG 完整性通过。SHA-256：`114545bd3501b5b91b972199b852a16e81c824523e74fcc47043e7a6b5055ee4`。旧 App 在 `dist/installed-backup.GM6el2/Snapin.rollback` 可恢复。
- 四类纯合成 OCR 打包门禁均准确：首请求 397.9/147.3/151.5/393.5ms，预热 p95 23.7/41.5/40.8/322.1ms。旧临时基线已被清理，本轮新建同平台基线；不是相对 1.0.4 或跨设备的提速结论。
- 无剪贴板/历史/实际导出用户文件写入；临时预览私有且按 TTL 清理，独立合成窗口已结束。完整 Chrome/触控板长图拼接、物理休眠/撤权、混合缩放双屏、新 Mac/macOS 13 仍保留实机验收边界。

# 1.0.4 修复记录

日期：2026-10-26。App/helper 1.0.4 / build 69，toolset 3，IPC 协议 1。

- 修复 `UI-MCP-STALE-01`：组件诊断不再接收或保存最近请求 snapshot，也不再拼接相对时间。设置页只有原有的实时标签展示“尚未收到 / 刚刚 / 已过期 / 转接”等活动信息，通知及三十秒定时刷新机制保持不变。
- 保留权限、锁屏、组件版本差异、客户端配置和等待时间的恢复说明；健康检查仍不算作真实客户端请求，没有增加网络请求、权限或配置修改。
- 定向 26 项回归通过；全量 556 个 XCTest（1 项显式性能基准默认跳过）与 15 个 Swift Testing 无失败，常规实际通过 570 项。新增回归覆盖无调用→新请求→十分钟过期→再次请求时，保留的检查结果均不含活动相对时间；设置只存在一个活动标签。
- debug 与最终签名 helper 八工具 stdio、签名策略负例、4 项性能门禁 Node 回归通过。四类合成 OCR 同平台门禁通过；首请求 285.8/179.8/157.6/396.9ms，预热 p95 23.7/35.5/43.5/455.5ms，均通过准确率检查。只代表本机样本，不是时延承诺。
- 最终 App/DMG 检查通过：精确 payload 白名单、arm64、macOS 13.0 deployment target、系统/包内动态依赖、strict/deep 签名、App/helper 版本匹配、磁盘镜像完整性。不包含用户数据或签名材料，不等于已公证或已通过新 Mac 验收。
- 已替换 `/Applications/Snapin.app` 为 1.0.4 / build 69，单主进程 PID 44915，旧包在 `dist/installed-backup.gsneuE/Snapin.rollback` 可恢复。沿用同一证书与 designated requirement，未重置 TCC。当前 Codex 的 helper 1.0.3 实际状态查询返回 App 1.0.4、permission granted、broker ready、toolset 3，未重注册或重启 Codex。
- 最终 DMG：`dist/Snapin-1.0.4/Snapin.dmg`，SHA-256 `e01b63254608f7551b6fd70b4d6a268bd9d1ddd41e8961157703e343eb0fd930`。
- 已完成安装后的真实设置页复验：初始仅实时标签显示“尚未收到客户端请求”；点击“检查连接”后，下方只增加 1.0.4 组件/权限与 Codex 等待配置说明，没有活动时间文案，也没有伪造近期请求。当前 Codex 实际调用 `list_capture_targets` 后，实时标签更新为旧连接转接请求，静态检查结果保持不变；再次点检查也不会生成第二份活动文案。原生窗口画面无重叠、无裁断，设置窗口已关闭。未截取桌面、未复制/保存图片、未改用户偏好或配置。
- `UI-MCP-STALE-01` 在 1.0.4 中关闭。请求过期/再次到达的时间变化另由控时回归覆盖；没有声称本次人工等待了完整十分钟。
- 仅改诊断文案生成及回归测试；截图/OCR/标注/交付流程、协议、toolset、安全校验和客户端配置不变。网站、部署、自动更新继续不在范围内。

# 1.0.3 历史验收记录

日期：2026-10-23。App/helper 1.0.3 / build 68，toolset 3，IPC 协议 1。版本检查/下载更新继续暂缓，未改网站、部署或客户端配置。

- 实现后台复制/导出共用两任务预算、迟到结果清理、保存失败/取消保留编辑状态；标注多选、组操作与右键对齐；MCP 最近请求反馈。实现边界见 [本轮说明](1.0.3-copy-selection-connection.md)。
- 新连接元数据为可选字段，旧 identity 仍可解码。新 helper 对安装转接标记 `installedHelperRelay`，原客户端目录未知；`screen_status` 健康检查不刷新最近调用。诊断只导出白名单状态、版本及有界相对秒数。
- 当前 Codex 工具目录已能发现 `find_text` 与 `text_only`/`wait_for_stable` 参数；实际 `screen_status` 返回 helper 1.0.2、App 1.0.3、toolset 3、permission granted。系统锁屏时明确返回 `broker=stopped` 与 `screen_session_locked`，没有将该结果说成截图成功。
- 最终构建、测试数量、签名包哈希和实机验收状态以 [发布清单](RELEASE_CHECKLIST.md) 为准。1.0.2 的真实截图记录仅为历史证据，不视为 1.0.3 已复测。
- 最终 555 个 XCTest（1 项显式性能基准默认跳过）与 15 个 Swift Testing 无失败，实际常规通过 569 项；四类 OCR 基准与打包比较通过。最终签名 helper initialize、八工具 stdio 回归通过，DMG 完整性、精确文件白名单和静态兼容性通过。
- 已安装最终 build 68，单主进程 PID 26546，权限仍为 granted。安装后当前 Codex 再次查询确认 App 1.0.3、helper 1.0.2、toolset 3，仍为锁屏 stopped；已请求用户解锁，本轮真实图片/OCR/取消恢复与设置页视觉检查仍待验收，不将状态查询当作截图成功。
- 最终 DMG SHA-256：`f30455eff2f1d1f1f2796ae6d3390436e3ec65f8d6acd4e50be99f1ecfb94b11`。

## 2026-10-24 本机实测补验

- 用户解锁后，当前 Codex 真实工具返回 App/helper 均为 1.0.3、toolset 3、permission granted、broker ready，diagnostics 为空。本轮不是只运行 `initialize` 或安装组件诊断。
- 独立合成窗口 PID 15683，仅按该进程的窗口和几何匹配唯一 target token，不截用户前台或整屏。已安装签名 helper 连续五张真实 PNG 的尺寸、字节、SHA、CRC、解压像素流、MCP image 与私有预览一致性检查通过。耗时 180/55/317（含 OCR）/46/53ms；均为 1024×578。原图 SHA `51752b795203d5418c8fda66626bd253a2bee9adcdd62e5e20529fce4666a08d`。
- add/undo/redo 实测通过：revision 1/2/3，撤销回到原图 SHA，重做恢复标注图 SHA。`text_only`、画面稳定等待、`find_text`、保留原像素裁剪的组合链路通过（本机合成样本 487ms）。
- 真实等待期间 stdio ping 响应；按请求 ID 取消后返回 CANCELLED、没有图片，下一次显式截图成功。没有把取消测试简化成状态查询。
- 当前 Codex 的原生 `capture` 也实际返回可渲染图片，OCR 正确返回合成内容；原生 `find_text` exact 成功定位数字，confidence 1，坐标类型为 recognized_line。这分别验证了安装 helper 与当前客户端连接，而非只验证一个新开子进程。
- `deliver_capture action=edit` 返回 completed，WindowServer 确认合成图编辑窗口显示；随后系统再次锁屏，窗口级 AX/面板操作无法可靠继续。因此**标注多选、保存取消恢复的真实手势及设置页视觉检查仍待验收**，不把现有自动回归当作本机手势通过。
- 没有调用复制、贴图或实际导出，没有改用户剪贴板、截图历史、权限、客户端配置或安装包。临时预览文件权限 600，约十分钟过期。只补记文档，不重打包。合成图编辑窗口未保存，后续解锁可按 Esc 关闭。
- 数值仅为本机本次样本，不是任意页面、冷系统缓存或跨设备 SLA。其他物理设备与触控板场景继续按发布清单保留待验收。

## 2026-10-26 UI 实机补验

环境：已安装 App/helper 1.0.3 / build 68，toolset 3，权限 granted、broker ready。本机会话枚举到两块 1920×1080 / 1× 显示器；本次只在一个显示器的合成编辑窗口操作，不代表混合缩放、跨屏移动或插拔验收。

### 已通过

- 原生编辑器连续绘制两个矩形；Shift 增选后出现组边界，拖动一个矩形时两个矩形共同移动，保持相对位置。右键菜单启用对齐、禁用只适用于单选的复制样式；两项选择时等距分布禁用，符合最少三个标注的约束。未把菜单可用性当作所有对齐/分布动作均已实测。
- Command+D 将两个所选矩形复制为四个；Command+Z 一次还原为两个。Command+A 后批量改色，两处同时变色。删除所选后两处消失，点击撤销一次恢复两处及颜色。
- 点击“保存图片”，系统 Save 面板显示；点击 Cancel 后回到同一合成编辑窗口，原选区、两处标注和选择状态仍在。
- 点击“保存可编辑项目”，默认文件名带 `.screenpin`；Cancel 后标注、颜色及选区仍在，可继续编辑。两次都未点击 Save、未向用户目录写入文件。
- Escape 关闭合成编辑窗口后主进程仍为 PID 26546，MCP 状态仍 ready/granted，无新进程替代、无重新授权。设置窗口也已通过关闭按钮结束；独立合成窗口进程已退出。
- 设置页文案确实从“最近 10 分钟未收到客户端请求”随真实 `list_capture_targets` 更新为“刚刚收到客户端请求；工具列表以客户端为准”。单点“检查连接”不会制造客户端调用；健康检查返回组件、权限、配置就绪，并保留“检查不代表旧会话已刷新”的说明。按钮和文字在 620×712 的实际窗口内无重叠、无裁断。

### 发现：UI-MCP-STALE-01（1.0.3 复现；后由 1.0.4 修复）

以下是修复前的验收记录，当前修复结果见顶部 1.0.4 章节。MCP 反馈的实时标签与旧诊断结果可能互相矛盾，属于状态展示缺陷，不是连接或截图失败。

复现：先在无近期请求时点“检查连接”，结果包含“最近 10 分钟未收到客户端请求”；随后当前 Codex 真正调用 `list_capture_targets`，上方实时标签变为“刚刚收到客户端请求”，下方检查结果仍保留“最近 10 分钟未收到客户端请求”。反向也已观察到：实时标签过期，上次诊断还写“刚刚收到请求”。重新检查能暂时同步，但之后仍会过时。

源码原因：`CodexIntegration.diagnose` 在调用开始时取 activity snapshot，再把相对时间拼成普通字符串；`SettingsPanel.checkAgentConnection` 持续显示这个字符串，而 `refreshRecentClient` 只更新另一个实时标签。建议检查结果只保留组件/权限/配置，最近请求仅由一个实时标签展示；本次仅验收和定位，未修改产品代码。

### 范围与清理

- Snapin 的屏幕采集会排除自己的普通窗口，因此没有用它的区域采集作为自身 UI 的视觉证据；一次此类临时区域预览已清理，不纳入验收。原生 UI 的后续验证使用原生控件状态及应用窗口画面，没有把后方应用内容写入验收文档。
- 未点击连接/重新注册、未改快捷键/偏好/权限，没有复制或贴图，没有写截图历史或实际导出。只更新验收文档，安装包及源码未重建，DMG SHA-256 仍为 `f30455eff2f1d1f1f2796ae6d3390436e3ec65f8d6acd4e50be99f1ecfb94b11`，已安装 App strict/deep 签名复核通过。
- 多选及两种保存取消的本机主要交互已补验，但 MCP 状态文案仍有上述一项未修复缺陷，不能把这一项标成完全通过。历史 569 项回归计数未作为本次重新运行的测试数量。

## 1.0.2 历史验收记录

日期：2026-10-19，App/helper 1.0.2 / build 66，toolset 3，IPC 协议 1。性能与 MCP 两批已实现；第三批版本检查/下载更新按用户最新要求暂缓，没有新增更新入口、网络请求、manifest 或网站改动。

- 最终全量：506 XCTest（1 项显式性能基准默认跳过）+ 14 Swift Testing，0 失败，常规实际通过 519 项。包括两项隔离真实 Codex 配置 RPC。新增 async copy 10 项、OCR 调度 6 项、长截图/生命周期 6 项、smart capture 13 项及样本预算校验。
- 独立性能基准确实执行：数字、中英混排、小字、30 行长图，各新进程首请求 + 5 次预热，均正确。首请求 225.9 / 139.5 / 132.1 / 360.9ms；预热 p95 17.8 / 32.4 / 37.9 / 247.1ms。不是清除系统模型缓存的冷启动，也不是跨硬件延迟保证。
- 打包时再次真实比较同平台基线并通过：首请求 293.6 / 150.5 / 147.6 / 387.4ms，预热 p95 17.9 / 31.0 / 38.0 / 259.2ms，全部准确。性能门禁 Node 单元测试 4 项通过；合成报告仅数字/布尔/固定 ID，未把报告或样本放进包内。
- debug 与已安装签名 helper 的 stdio 初始化、八工具列表/参数验证、通知、分帧、超限恢复、EOF 均通过。内置 Skill 校验通过。全量测试未操作真实剪贴板，复制回归只用注入接口或独立私有 pasteboard。
- 最终 App 与 DMG 门禁通过：精确八文件白名单、arm64、最低系统 13.0、系统/包内依赖及 rpath、strict/deep 签名、版本一致、磁盘镜像完整性。沿用原证书与 bundle ID，未修改钥匙串、TCC、用户历史或网站。
- 已替换 `/Applications/Snapin.app`，主进程 PID 74868。解锁后新 helper 返回 App/helper 1.0.2、granted、ready。当前 Codex 原 helper 1.0.1 的真实 capture + OCR 也成功，返回可查看的 1024×578 PNG，正确识别合成数字，证明旧连接跨版本衔接不只是状态查询。旧会话仍为 toolset 2，新工具/参数需客户端重连，不声称目录已刷新。
- 解锁前明确返回 `screen_session_locked`，未误导重新授权；解锁后本轮真实受控窗口验收全部通过，不沿用历史图片结果。仅采集独立合成窗口、按应用+几何匹配唯一 token，不回退用户前台或整屏，测试窗口已关闭；没有复制、贴图、导出或写入截图历史。
- 新 1.0.2 helper 连续 5 张真实 PNG 的尺寸/SHA/CRC/解压像素流、原生 MCP image 和私有预览一致性通过。请求耗时 509 / 57 / 364（含 OCR）/ 62 / 50ms；首次采集较慢也如实保留，不宣称所有截图均低于 100ms。add/undo/redo 的 revision 与图像校验通过，撤销还原原图 SHA，重做恢复标注 SHA。
- 新工具真实链路通过：`text_only` 无 image/Base64/URI/预览且保留可裁剪 captureID；有界 `wait_for_stable` 后识别文字；`find_text` exact 返回真实数字行框；随后从保留像素裁剪得到新的有效 PNG。该组合样本合计 564ms，仅代表本机合成静止窗口。
- 真正发送等待 3 秒的采集请求期间，stdio 仍响应 ping；发送匹配 request ID 的 `notifications/cancelled`，返回 CANCELLED 且无图片，随后新的显式截图成功。不是仅测试 token 状态的单元用例。临时预览目录 700 / 文件 600，约十分钟自动过期。
- 新 Mac、macOS 13、混合缩放双物理屏、Chrome 真实触控板、实机休眠/撤权仍需对应设备/操作；本地签名包未公证，未做外部分发或网站部署。

最终 DMG：`dist/Snapin-1.0.2/Snapin.dmg`，SHA-256：`cdb667a1f4d7f3d8e60129f0cb709d5e253770708278aabbbcc8eef58ad931a1`。

# 1.0.1 历史验收记录

日期：2026-10-19。已安装 `/Applications/Snapin.app`，版本 1.0.1 / build 65。本轮完成稳定性/诊断/性能回归与长截图、标注、贴图、按需提示两批工程；不是另一台设备的兼容性背书。

- 全量测试：469 个 XCTest + 14 个 Swift Testing，合计 483 项，无失败。包括两项隔离临时 `CODEX_HOME` 的真实 Codex 官方配置 RPC 集成（保留无关设置、较长超时、自定义/停用服务），没有创建模型会话或改写用户配置。
- 已安装签名 helper 的 stdio 初始化、七工具列表/参数校验、通知、拆分/合并帧、超限恢复与 EOF 通过。签名策略负例测试通过。
- 最终产物兼容性门禁通过：精确八文件白名单、无 symlink、主程序/helper arm64、最低 macOS 13.0、动态依赖及 rpath 仅系统/包内、strict/deep 签名、App/helper 版本均 1.0.1、DMG 镜像校验。修正 1.0.0 helper 残留的 Xcode Swift 工具链 rpath；不需要用户安装 Xcode/Node/Ruby。
- 安装沿用原证书及 `local.screenpin.app`，仅一个主进程，录屏权限仍为 granted。当前 Codex 保持原 1.0.0 helper 连接，解锁后返回 1.0.1 App 的 ready 状态、真实 1024×578 PNG、正确 OCR 与可视圆角矩形编辑结果；实际查看返回图像，未为此次复测重连客户端。旧连接经签名升级衔接成功，不是只通过状态查询。
- 真实截图首次失败定位为主机锁屏（系统 SCK 错误 -3811）。补充只读取锁屏位的 best-effort 检查，保留系统截图权限边界，未知状态仍交给 SCK；复用协议既有 stopped 状态，旧 helper 不因新增 enum 解码失败。最终包锁屏状态明确返回 `screen_session_locked`，不误导用户重装或重开权限。
- 当前硬件：Mac16,1，macOS 26.3.1(a)，单屏 1512×982 / 2×。最终解锁后，本轮真实 MCP 图片/OCR/编辑复测通过，不沿用 1.0.0 图片结果。目标仅为独立合成 fixture，按唯一应用窗口 token 采集，不回退到用户前台或整屏；测试窗口已关闭，没有复制、贴图、导出或写入截图历史。
- 新 1.0.1 helper 连接：无效 token 返回 EXPIRED 后恢复正常；连续 5 张 1024×578 图片的 PNG CRC、解压像素流、SHA、原生 MCP image 和预览一致性通过。样本总请求耗时 72 / 48 / 165（含 OCR）/ 52 / 51 ms；第 3 次正确识别合成测试数字 `921878`。这是单台机器的预热后样本，不是 OCR 冷启动/任意中英文场景或通用延迟保证。
- 同一新连接的标注 add / undo / redo 全通过，revision 1 / 2 / 3，undo 还原原图 SHA，redo 恢复标注 SHA。临时预览显式 opt-in，目录 700 / 文件 600；另外核对当前 Codex 返回的原图/编辑预览 SHA 与实际落盘预览一致。预览约十分钟有效，不作为永久保存或版本包内容。
- 设置操作栏几何/不重叠测试通过。锁屏期间生成的离屏 UI 位图全黑，不能当作视觉验收证据。
- 外部边界：全新 Apple Silicon Mac、macOS 13 实机、混合缩放双物理屏、真实 Chrome 触控板长截图及休眠唤醒未覆盖，见 [发布矩阵](RELEASE_CHECKLIST.md)。本地证书包未公证；没有发布网站或执行桔页部署。

最终 DMG：`dist/Snapin-1.0.1/Snapin.dmg`。SHA-256：`1f03eceddf1a298a7b57d7ed646d8572dcb756eb593d3b6d4923fb8e4f267bdb`。`dist/Snapin-1.0.1-pre-session-guard` 是被保留的中间候选，不是本轮交付版本。

# 1.0.0 历史验收记录

日期：2026-10-17。已安装 `/Applications/Snapin.app`，版本 1.0.0 / build 64。此记录为本机签名包验收，不代表已在另一台全新 Mac 上完成验收。

- 全量测试：385 个 XCTest + 14 个 Swift Testing，合计 399 项通过；新增 64 项涵盖采集回调超时/取消、连接信任与升级策略、缓存清理竞态、严格 PNG 校验、测试通知隔离。
- stdio：debug 与已安装签名 helper 的初始化、七工具列表、通知、拆分/合并帧、超限恢复及 EOF 退出通过。
- 签名沿用原证书，bundle ID 保持 `local.screenpin.app`。安装后仅一个主进程；录屏权限保持 granted，状态 ready，App/helper 同为 1.0.0，toolset 2，diagnostics 为空。
- 真实 WindowServer / ScreenCaptureKit 链路：独立合成窗口，按 PID 定位并匹配唯一窗口 token，不回退到前台窗口或整屏。连续 5 次采集有效 1024×578 PNG，逐张验证尺寸、SHA、分块 CRC、像素流和原生 MCP image 内容。无效 token 返回 EXPIRED 后，后续有效截图正常。
- 新连接样本：5 次耗时 74 / 47 / 219（含 OCR）/ 58 / 54 ms；OCR 对合成数字校验通过。仅为本次本机样本，不是延迟保证。
- 原 stdio helper 保持运行时，再次用安装器替换签名 App；确认 helper 文件 inode 已变、原 stdio PID 不变，随后状态查询、5 次真实截图、OCR、标注 add/undo/redo 全部通过。升级衔接样本 259 / 143 / 296（含 OCR）/ 177 / 169 ms。不是只测试信任策略的模拟用例。
- 预览仅显式 opt-in，文件 600、目录 700，内容与原生 MCP PNG 一致；测试没有复制、贴图、导出或写入截图历史。测试窗口已关闭。
- 本机 Codex 为 snapin 设置 `tool_timeout_sec = 150`，避免默认 60 秒截断 120 秒人工长截图。既有 0.12.x helper 首次升级仍需重连，未声称旧 Codex 会话已刷新。
- DMG 白名单及镜像校验通过，仅含应用与安装界面资源，不打入本机历史、凭据、临时预览、测试脚本或诊断图片。包未进行 Developer ID 公证；网站未发布新版本，未做桔页部署。
- 边界：本轮未验证第二台全新 Apple Silicon Mac、macOS 13 实机、双物理显示器或人工长截图完整交互；保留为发布验证事项。

DMG：`dist/Snapin-1.0.0/Snapin.dmg`，SHA-256：`61254a59255f8f6cad09565ff8fd076f86ca853a643bffbfaddab8236775848d`。

独立复测：

```sh
swiftc -parse-as-library scripts/fixtures/AgentCaptureFixture.swift \
  -o /私有临时目录/SnapinCaptureFixture -framework AppKit
# 启动 fixture，再使用其输出的 PID；不要传其他应用 PID。
node scripts/check-agent-reliability.mjs --fixture-pid PID
# 加 --wait-for-upgrade 保持 stdio，外部安全替换 App 后输入 CONTINUE。
# --preview 明确允许私有的十分钟临时 PNG。
```

# 0.9.1 历史验收记录

日期：2026-09-13。已安装 `/Applications/Snapin.app`，版本 0.9.1 / build 49。

- 全量测试：225 个 XCTest + 3 个 Swift Testing 通过。后续超时、关闭框选和图标集成改动已通过 Agent 定向测试、release 构建和安装包验证。
- MCP stdio：保持 stdin 打开的初始化、四工具列表、通知、拆包/合包、64KB 超限后恢复、EOF 退出通过。
- 安装后验证：系统录屏权限继续有效；Agent 开关默认关闭时返回 `CONSENT_REQUIRED`，开启后返回 `ready`。
- 安装后真实截图：当前显示器 1024×665 PNG，177ms；前台窗口 1024×665 PNG，76ms；区域截图 640×320 PNG，OCR 返回 3 个文本块。时间为本次单次样本，不代表性能保证。
- 失效 token 返回错误；无最近人工截图时 `get_last_capture` 返回空结果。
- 真实人工框选：能够展示 Snapin 截图界面，Esc 后返回 `CANCELLED`。自动化界面连接不稳定，人工拖选后完成的端到端动作未获得稳定验收结果。
- 当前连接 1 个显示器。负坐标及多屏几何有自动测试；双物理显示器和 macOS 13 实机运行本次未验证。
- Agent 图片没有落盘；运行目录仅凭据和 socket，目录 700、凭据/socket 600。
- 图标由原生 AppKit 矢量构图生成，源文件 `scripts/render-icon.swift`；`scripts/build-icon.sh` 导出 16–1024 像素 ICNS。Info.plist、安装包和关于页引用同一图标。
- DMG 1.7MB，签名深度校验和磁盘镜像校验通过，包白名单没有历史、凭据、测试输出。
- Codex 已配置 `snapin` stdio MCP，工具超时 90 秒；客户端需要重新载入 MCP 配置。

DMG SHA-256：`48e116de21390b62e1a70f9c04feb50e4d742e6aaba718b546beec95ce50ff6e`。
