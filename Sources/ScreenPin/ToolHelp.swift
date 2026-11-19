import Foundation

/// User-facing guidance for an icon-only capture toolbar item.
///
/// Keep this model independent from AppKit so it can be tested without creating
/// windows and reused by future toolbar, menu, and onboarding surfaces.
struct ToolHelp: Equatable, Sendable {
  let id: String
  let title: String
  let explanation: String
  let shortcut: String?

  var toolTip: String {
    title
  }

  var accessibilityHelp: String {
    if let shortcut {
      return "\(explanation) 快捷键：\(shortcut)。"
    }
    return explanation
  }
}

enum ToolHelpCatalog {
  /// The identifiers are deliberately the same as `NSButton.identifier` values
  /// in the capture toolbar, making wiring a single lookup instead of another
  /// parallel switch statement in the view.
  static let all: [ToolHelp] = [
    ToolHelp(
      id: "none", title: "选择与编辑", explanation: "拖动选区或标注进行移动和调整；方向键微调，按住 Shift 可加速。",
      shortcut: "V"),
    ToolHelp(
      id: "rect", title: "矩形", explanation: "拖动绘制矩形边框，用来圈出需要关注的区域。", shortcut: "R"),
    ToolHelp(
      id: "roundedRect", title: "圆角矩形", explanation: "拖动绘制圆角边框，适合柔和地标出界面内容。", shortcut: "⇧R"),
    ToolHelp(
      id: "ellipse", title: "椭圆", explanation: "拖动绘制圆形或椭圆，用来突出按钮、头像等内容。", shortcut: "E"),
    ToolHelp(
      id: "line", title: "直线", explanation: "从起点拖到终点绘制直线，可在样式栏切换虚线。", shortcut: "L"),
    ToolHelp(
      id: "arrow", title: "箭头", explanation: "从起点拖向目标，指明阅读方向；可切换为双向箭头。", shortcut: "A"),
    ToolHelp(
      id: "pen", title: "画笔", explanation: "按住并拖动进行自由绘画，适合手写圈画和批注。", shortcut: "P"),
    ToolHelp(
      id: "highlighter", title: "高亮笔", explanation: "拖过文字或区域添加半透明高亮，不会完全遮住原内容。", shortcut: "H"),
    ToolHelp(
      id: "text", title: "文字", explanation: "点击截图中的位置，然后输入说明文字。", shortcut: "T"),
    ToolHelp(
      id: "number", title: "步骤编号", explanation: "依次点击即可放置自动递增的编号，方便说明操作顺序。", shortcut: "N"),
    ToolHelp(
      id: "spotlight", title: "聚光灯", explanation: "拖动突出重点区域，其他部分柔和变暗；支持多个区域。", shortcut: "S"),
    ToolHelp(
      id: "mosaic", title: "马赛克", explanation: "拖动框选敏感内容，将区域像素化后再复制、贴图或保存。", shortcut: "B"),
    ToolHelp(
      id: "blur", title: "模糊", explanation: "拖动框选敏感内容，以柔和模糊隐藏细节，边缘比马赛克更自然。", shortcut: "U"),
    ToolHelp(
      id: "picker", title: "取色", explanation: "移动到截图中的像素查看颜色，点击即可复制 HEX 色值。", shortcut: "I"),
    ToolHelp(
      id: "delete", title: "删除标注", explanation: "删除当前选中的标注，不会删除截图或改变选区。", shortcut: "Delete"),
    ToolHelp(
      id: "undo", title: "撤销", explanation: "撤销上一步选区调整或标注操作。", shortcut: "⌘Z"),
    ToolHelp(
      id: "redo", title: "重做", explanation: "恢复刚刚撤销的选区调整或标注操作。", shortcut: "⌘⇧Z"),
    ToolHelp(
      id: "copy", title: "复制并完成", explanation: "将当前选区和标注复制到剪贴板，然后结束本次截图。", shortcut: "Return / ⌘C"),
    ToolHelp(
      id: "pin", title: "贴到屏幕", explanation: "将当前截图悬浮在桌面上，便于对照查看或继续截图。", shortcut: "Space"),
    ToolHelp(
      id: "ocr", title: "识别文字", explanation: "识别选区中的文字并直接复制到剪贴板。", shortcut: "⌘O"),
    ToolHelp(
      id: "save", title: "保存图片", explanation: "将当前选区和标注导出为图片文件。", shortcut: "⌘S"),
    ToolHelp(
      id: "project", title: "保存可编辑项目", explanation: "保留原图、选区和标注，之后可重新打开并继续编辑。", shortcut: nil),
    ToolHelp(
      id: "cancel", title: "取消截图", explanation: "退出当前截图流程，不复制或保存任何内容。", shortcut: "Esc"),
  ]

  private static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

  static func help(for id: String, pinShortcut: String? = nil) -> ToolHelp? {
    guard var help = byID[id] else { return nil }
    if id == "pin", let pinShortcut, !pinShortcut.isEmpty {
      help = ToolHelp(
        id: help.id, title: help.title, explanation: help.explanation,
        shortcut: "Space / \(pinShortcut)")
    }
    return help
  }
}
