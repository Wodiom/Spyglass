import AppKit
import CoreText

/// One value in a data grid.
enum GridCell: Sendable {
    case text(String)
    /// Display text plus the value used for sorting.
    case number(String, Double)
    case null
    case blob(bytes: Int)
    /// A value that couldn't be read, such as a line that isn't valid JSON.
    case error(String)
    /// Text in a tone that sets it apart, with a tooltip saying why, such as
    /// a translation that needs review. Sorts as text.
    case marked(String, GridTone, note: String)

    /// SQLite's own order across types: NULL, numbers, text, blobs. Errors
    /// go last.
    fileprivate var rank: Int {
        switch self {
        case .null: return 0
        case .number: return 1
        case .text, .marked: return 2
        case .blob: return 3
        case .error: return 4
        }
    }

    fileprivate var displayText: String {
        switch self {
        case .text(let text), .number(let text, _), .error(let text), .marked(let text, _, _): return text
        case .null: return "NULL"
        case .blob(let bytes): return "<\(bytes) bytes>"
        }
    }

    fileprivate static func ordered(_ a: GridCell, _ b: GridCell) -> ComparisonResult {
        switch (a, b) {
        case let (.number(_, x), .number(_, y)):
            return x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
        case let (.text(x), .text(y)), let (.error(x), .error(y)),
             let (.marked(x, _, _), .marked(y, _, _)), let (.text(x), .marked(y, _, _)), let (.marked(x, _, _), .text(y)):
            return x.localizedStandardCompare(y)
        case let (.blob(x), .blob(y)):
            return x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
        default:
            return a.rank < b.rank ? .orderedAscending : (a.rank > b.rank ? .orderedDescending : .orderedSame)
        }
    }
}

enum GridTone: Sendable {
    /// Secondary text: present, but not the point.
    case muted
    /// Orange text: worth a second look.
    case warning
}

struct GridColumn: Sendable {
    var title: String
    var toolTip: String?
}

/// Everything a `DataGridView` shows, prepared off the main thread: cells,
/// how many text lines each row needs, and a starting width per column.
struct GridData: Sendable {
    static let maxLinesPerRow = 4

    let columns: [GridColumn]
    let rows: [[GridCell]]
    let lineCounts: [Int]
    let columnWidths: [CGFloat]

    init(columns: [GridColumn], rows: [[GridCell]]) {
        self.columns = columns
        self.rows = rows
        lineCounts = rows.map { row in
            var lines = 1
            for cell in row {
                let text: String
                switch cell {
                case .text(let value), .marked(let value, _, _): text = value
                default: continue
                }
                let count = text.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
                lines = max(lines, min(count, Self.maxLinesPerRow))
                if lines == Self.maxLinesPerRow { break }
            }
            return lines
        }
        columnWidths = Self.measureWidths(columns: columns, rows: rows)
    }

    /// Widths from the header and the first rows, measured with Core Text
    /// (safe off the main thread). Long values are clipped, not measured.
    private static func measureWidths(columns: [GridColumn], rows: [[GridCell]]) -> [CGFloat] {
        let header = CTFontCreateUIFontForLanguage(.emphasizedSystem, GridStyle.headerFontSize, nil)
        let body = CTFontCreateUIFontForLanguage(.system, GridStyle.fontSize, nil)
        let mono = NSFont.monospacedSystemFont(ofSize: GridStyle.monoFontSize, weight: .regular) as CTFont
        func width(_ text: Substring, _ font: CTFont?) -> CGFloat {
            guard !text.isEmpty, let font else { return 0 }
            let string = NSAttributedString(string: String(text.prefix(80)), attributes: [.font: font])
            return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil))
        }
        let sample = rows.prefix(100)
        return columns.indices.map { column in
            // Header text plus room for the sort indicator.
            var widest = width(Substring(columns[column].title), header) + 22
            for row in sample where column < row.count {
                let cell = row[column]
                let firstLine = cell.displayText.split(separator: "\n", maxSplits: 1,
                                                       omittingEmptySubsequences: false).first ?? ""
                let font: CTFont?
                switch cell {
                case .text, .null, .error, .marked: font = body
                case .number, .blob: font = mono
                }
                var needed = width(firstLine, font) + 2 * GridStyle.cellPadding + 4
                // One bad row shouldn't stretch a column of short values;
                // the full message is in the tooltip.
                if case .error = cell { needed = min(needed, 220) }
                widest = max(widest, needed)
            }
            return min(max(widest.rounded(.up), 48), 360)
        }
    }
}

enum GridStyle {
    static let fontSize: CGFloat = 12
    static let monoFontSize: CGFloat = 11.5
    static let headerFontSize: CGFloat = 11
    static let cellPadding: CGFloat = 5
    static let rowPadding: CGFloat = 5
}

/// A scrollable, sortable NSTableView over a `GridData`. Columns are made
/// at runtime, which SwiftUI's `Table` can't do on macOS 14.0.
@MainActor
final class DataGridView: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {

    private let data: GridData
    /// Display order: row indices into `data.rows`.
    private var order: [Int]
    private var sortTask: Task<Void, Never>?
    private let table = GridTableView()

    private static let bodyFont = NSFont.systemFont(ofSize: GridStyle.fontSize)
    private static let monoFont = NSFont.monospacedSystemFont(ofSize: GridStyle.monoFontSize, weight: .regular)
    private static let nullFont = NSFontManager.shared.convert(bodyFont, toHaveTrait: .italicFontMask)
    private static let lineHeight = ceil(bodyFont.ascender - bodyFont.descender + bodyFont.leading)

    init(data: GridData) {
        self.data = data
        order = Array(data.rows.indices)
        super.init(frame: .zero)

        for (index, column) in data.columns.enumerated() {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
            tableColumn.title = column.title
            tableColumn.headerToolTip = column.toolTip
            tableColumn.width = data.columnWidths[index]
            tableColumn.minWidth = 32
            tableColumn.maxWidth = 4_000
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: String(index), ascending: true)
            table.addTableColumn(tableColumn)
        }
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.intercellSpacing = NSSize(width: 1, height: 0)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsColumnReordering = true
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self
        table.copyRows = { [weak self] in self?.copySelectedRows() ?? false }

        documentView = table
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        borderType = .noBorder
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func numberOfRows(in tableView: NSTableView) -> Int {
        order.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let lines = data.lineCounts[order[row]]
        return Self.lineHeight * CGFloat(lines) + GridStyle.rowPadding
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Int(tableColumn.identifier.rawValue) else { return nil }
        let view = tableView.makeView(withIdentifier: GridCellView.identifier, owner: self) as? GridCellView
            ?? GridCellView()
        let cells = data.rows[order[row]]
        view.show(column < cells.count ? cells[column] : .text(""))
        return view
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first,
              let key = descriptor.key, let column = Int(key) else { return }
        let ascending = descriptor.ascending
        let rows = data.rows
        let current = order
        sortTask?.cancel()
        // 10,000 localized string comparisons are worth keeping off the
        // main thread.
        sortTask = Task { [weak self] in
            let sorted = await Task.detached(priority: .userInitiated) {
                current.sorted { a, b in
                    let x = column < rows[a].count ? rows[a][column] : .null
                    let y = column < rows[b].count ? rows[b][column] : .null
                    switch GridCell.ordered(x, y) {
                    case .orderedAscending: return ascending
                    case .orderedDescending: return !ascending
                    case .orderedSame: return a < b
                    }
                }
            }.value
            guard let self, !Task.isCancelled else { return }
            self.order = sorted
            self.table.reloadData()
        }
    }

    /// Puts the selected rows on the clipboard as tab-separated text, in the
    /// row order and column arrangement on screen. Tabs and line breaks
    /// inside a value become spaces so each row stays one line. False when
    /// nothing is selected.
    private func copySelectedRows() -> Bool {
        let selected = table.selectedRowIndexes
        guard !selected.isEmpty else { return false }
        let columns = table.tableColumns.compactMap { Int($0.identifier.rawValue) }
        let text = selected.map { row in
            let cells = data.rows[order[row]]
            return columns.map { column in
                guard column < cells.count else { return "" }
                return String(cells[column].displayText.map { $0 == "\t" || $0.isNewline ? " " : $0 })
            }.joined(separator: "\t")
        }.joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setString(text, forType: .tabularText)
        return true
    }

    /// Single-cell configuration, shared by every column.
    fileprivate static func style(_ field: NSTextField, for cell: GridCell) {
        field.stringValue = cell.displayText
        switch cell {
        case .text:
            field.font = bodyFont
            field.textColor = .labelColor
            field.alignment = .natural
        case .number:
            field.font = monoFont
            field.textColor = .labelColor
            field.alignment = .right
        case .null:
            field.font = nullFont
            field.textColor = .tertiaryLabelColor
            field.alignment = .natural
        case .blob:
            field.font = monoFont
            field.textColor = .secondaryLabelColor
            field.alignment = .natural
        case .error:
            field.font = bodyFont
            field.textColor = .systemRed
            field.alignment = .natural
        case .marked(_, let tone, _):
            field.font = bodyFont
            field.textColor = tone == .warning ? .systemOrange : .secondaryLabelColor
            field.alignment = .natural
        }
        // Error text is often wider than its column; a marked cell's
        // tooltip says why it stands out.
        switch cell {
        case .error(let text): field.toolTip = text
        case .marked(let text, _, let note): field.toolTip = text.isEmpty ? note : "\(note): \(text)"
        default: field.toolTip = nil
        }
    }
}

extension DataGridView {
    /// A grid under a one-line summary in small secondary text, like the
    /// archive view's. The full summary is in the tooltip when it's cut.
    static func withSummary(_ summary: String, data: GridData) -> NSView {
        let container = NSView()
        let label = NSTextField(labelWithString: summary)
        label.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.isSelectable = true
        label.toolTip = summary
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let grid = DataGridView(data: data)
        for view in [label, grid] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
            grid.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }
}

/// The grid's table, with Copy for the selected rows.
private final class GridTableView: NSTableView {
    var copyRows: (() -> Bool)?

    @objc func copy(_ sender: Any?) {
        if copyRows?() != true { NSSound.beep() }
    }

    // ⌘C is handled here as well, in case no Edit menu turns it into copy:
    // for the preview.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "c" {
            return copyRows?() == true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectedRowIndexes.isEmpty }
        return super.validateUserInterfaceItem(item)
    }
}

private final class GridCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("GridCell")

    private let field = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        field.translatesAutoresizingMaskIntoConstraints = false
        field.maximumNumberOfLines = GridData.maxLinesPerRow
        field.lineBreakMode = .byTruncatingTail
        field.cell?.wraps = false
        field.cell?.truncatesLastVisibleLine = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(field)
        textField = field
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: GridStyle.cellPadding),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -GridStyle.cellPadding),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ cell: GridCell) {
        DataGridView.style(field, for: cell)
    }
}
