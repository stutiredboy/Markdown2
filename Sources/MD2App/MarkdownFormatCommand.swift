import MD2Core
import Foundation

/// One definition drives menu shortcuts, editor interception, and conflict
/// validation, so a formatting shortcut cannot silently become a mode switch.
struct MarkdownFormatCommand: Equatable {
    let action: MarkdownEditing.Action
    let token = UUID()

    struct Item {
        let title: L10nKey
        let action: MarkdownEditing.Action
        let shortcut: ModeKeyboardShortcut
    }

    static let formatItems: [Item] = [
        Item(title: .formatBold, action: .bold, shortcut: .command("b")),
        Item(title: .formatItalic, action: .italic, shortcut: .command("i")),
        Item(title: .formatLink, action: .link, shortcut: .command("k")),
        Item(title: .formatInlineCode, action: .inlineCode,
             shortcut: ModeKeyboardShortcut(key: "k", modifiers: [.command, .option])),
        Item(title: .formatStrike, action: .strikethrough,
             shortcut: ModeKeyboardShortcut(key: "x", modifiers: [.command, .shift])),
        Item(title: .formatMathBlock, action: .mathBlock,
             shortcut: ModeKeyboardShortcut(key: "b", modifiers: [.command, .option])),
        Item(title: .formatCodeBlock, action: .codeBlock,
             shortcut: ModeKeyboardShortcut(key: "c", modifiers: [.command, .option])),
        Item(title: .formatTable, action: .table,
             shortcut: ModeKeyboardShortcut(key: "t", modifiers: [.command, .option]))
    ]
    static let paragraphItems: [Item] = [
        Item(title: .formatBody, action: .heading(0), shortcut: .command("0")),
        Item(title: .formatHeading1, action: .heading(1), shortcut: headingShortcut(1)),
        Item(title: .formatHeading2, action: .heading(2), shortcut: headingShortcut(2)),
        Item(title: .formatHeading3, action: .heading(3), shortcut: headingShortcut(3)),
        Item(title: .formatHeading4, action: .heading(4), shortcut: headingShortcut(4)),
        Item(title: .formatHeading5, action: .heading(5), shortcut: headingShortcut(5)),
        Item(title: .formatHeading6, action: .heading(6), shortcut: headingShortcut(6)),
        Item(title: .formatQuote, action: .paragraph(.quote),
             shortcut: ModeKeyboardShortcut(key: "r", modifiers: [.command, .option])),
        Item(title: .formatOrderedList, action: .paragraph(.orderedList),
             shortcut: ModeKeyboardShortcut(key: "o", modifiers: [.command, .option])),
        Item(title: .formatUnorderedList, action: .paragraph(.unorderedList),
             shortcut: ModeKeyboardShortcut(key: "u", modifiers: [.command, .option])),
        Item(title: .formatTaskList, action: .paragraph(.taskList),
             shortcut: ModeKeyboardShortcut(key: "x", modifiers: [.command, .option]))
    ]
    static var items: [Item] { formatItems + paragraphItems }

    struct TableItem {
        let title: L10nKey
        let action: MarkdownTableEditing.Action
    }
    static let tableItems: [TableItem] = [
        TableItem(title: .tableInsertRowAbove, action: .insertRowAbove),
        TableItem(title: .tableInsertRowBelow, action: .insertRowBelow),
        TableItem(title: .tableDeleteRow, action: .deleteRow),
        TableItem(title: .tableInsertColumnBefore, action: .insertColumnBefore),
        TableItem(title: .tableInsertColumnAfter, action: .insertColumnAfter),
        TableItem(title: .tableDeleteColumn, action: .deleteColumn)
    ]

    private static func headingShortcut(_ level: Int) -> ModeKeyboardShortcut {
        ModeKeyboardShortcut(key: String(level), modifiers: [.command, .option])
    }
}

extension MarkdownTableEditing.Rejection {
    var localizationKey: L10nKey {
        switch self {
        case .unsupported: .tableUnsupported
        case .selection: .tableSelectCell
        case .header: .tableKeepHeader
        case .lastColumn: .tableKeepColumn
        case .budget: .tableLimitReached
        }
    }
}
