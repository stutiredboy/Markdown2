import Foundation
import Testing
@testable import MD2App

@MainActor
struct ModeShortcutLocalizationTests {
    @Test func storedFunctionKeyFallsBackToDefaultModeShortcuts() throws {
        let suite = "ModeShortcutLocalizationTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var stored = ModeShortcutConfiguration.default
        stored[.read] = .command("\u{F700}")
        stored[.split] = .command("9")
        defaults.set(try JSONEncoder().encode(stored), forKey: "MD2.ModeShortcuts")

        #expect(ModeShortcutValidator.restoring(stored) == .default)
        #expect(AppSettings(defaults: defaults).modeShortcuts == .default)
    }

    @Test func allCommandAndSystemConflictsUseTheSelectedLanguage() throws {
        let suite = "ModeShortcutLocalizationTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let english = AppSettings(defaults: defaults)
        english.language = .english
        let chinese = AppSettings(defaults: defaults)
        chinese.language = .zhHans

        func check(_ error: ModeShortcutValidationError, _ en: String, _ zh: String) {
            let enMessage = english.modeShortcutValidationMessage(error)
            let zhMessage = chinese.modeShortcutValidationMessage(error)
            #expect(enMessage == en)
            #expect(zhMessage == zh)
            #expect(enMessage.range(of: #"\p{Han}"#, options: .regularExpression) == nil)
            #expect(zhMessage.range(of: "[A-Za-z]", options: .regularExpression) == nil)
        }

        let commands: [(ModeKeyboardShortcut, String, String)] = [
            (.command("+"), "Zoom In", "放大"),
            (.command("="), "Zoom In", "放大"),
            (.init(key: "=", modifiers: [.command, .shift]), "Zoom In", "放大"),
            (.init(key: "+", modifiers: [.command, .shift]), "Zoom In", "放大"),
            (.command("-"), "Zoom Out", "缩小"),
            (.init(key: "0", modifiers: [.command, .option]), "Actual Size", "实际大小"),
            (.command("n"), "New", "新建"),
            (.command("o"), "Open", "打开"),
            (.init(key: "o", modifiers: [.command, .shift]), "Open Folder", "打开文件夹"),
            (.init(key: "p", modifiers: [.command, .shift]), "Quick Open", "快速打开"),
            (.init(key: "t", modifiers: [.command, .shift]), "Reopen Closed File", "重新打开关闭的文件"),
            (.command("s"), "Save", "保存"),
            (.command("w"), "Close", "关闭"),
            (.command("p"), "Print", "打印"),
            (.command("f"), "Find", "查找"),
            (.init(key: "f", modifiers: [.command, .option]), "Find and Replace", "查找与替换"),
            (.command("g"), "Find Next", "查找下一个"),
            (.init(key: "g", modifiers: [.command, .shift]), "Find Previous", "查找上一个"),
            (.command(","), "Settings", "设置"),
            (.command("a"), "Select All", "全选"),
            (.command("c"), "Copy", "拷贝"),
            (.command("v"), "Paste", "粘贴"),
            (MarkdownPasteCommand.plainShortcut, "Paste as Plain Text", "粘贴为纯文本"),
            (.command("x"), "Cut", "剪切"),
            (.command("z"), "Undo", "撤销"),
            (.init(key: "z", modifiers: [.command, .shift]), "Redo", "重做")
        ]
        let formatting = MarkdownFormatCommand.items.map {
            ($0.shortcut, english.text($0.title), chinese.text($0.title))
        }
        for (shortcut, en, zh) in commands + formatting {
            let error = try #require(ModeShortcutValidator.validate(shortcut, for: .write, in: .default))
            check(error, "This shortcut is already used by “\(en)”.", "该快捷键已被“\(zh)”使用。")
        }

        var reserved: [(ModeKeyboardShortcut, String, String)] = [
            (.command("space"), "Spotlight", "聚焦搜索"),
            (.command("tab"), "App Switcher", "应用切换器"),
            (.command("`"), "Cycle Through Windows", "切换窗口"),
            (.command("h"), "Hide Application", "隐藏应用"),
            (.command("m"), "Minimize Window", "最小化窗口"),
            (.command("q"), "Quit Application", "退出应用"),
            (.init(key: "escape", modifiers: [.command, .option]), "Force Quit", "强制退出")
        ]
        for key in 3...5 {
            reserved.append((.init(key: String(key), modifiers: [.command, .shift]), "Screenshot", "截屏"))
        }
        for key in 1...9 {
            reserved.append((.init(key: String(key), modifiers: [.control]), "Switch Spaces", "切换桌面"))
        }
        for (shortcut, en, zh) in reserved {
            let error = try #require(ModeShortcutValidator.validate(shortcut, for: .read, in: .default))
            check(error, "macOS uses this shortcut for “\(en)”.", "系统已将该快捷键分配给“\(zh)”。")
        }

        for mode in EditorMode.allCases {
            check(.duplicate(existingMode: mode),
                  "This shortcut is already assigned to \(english.modeLabel(mode)) mode.",
                  "该快捷键已用于切换到“\(chinese.modeLabel(mode))”模式。")
        }
        check(.malformed, "Press a key with at least one modifier.", "请在按键时同时按住至少一个修饰键。")
    }
}
