// The file list and the thumbnail grid. AppKit views, because they handle thousands of files,
// multiple selection and dragging to Finder well.

import AppKit
import SwiftUI

/// Copies a file when it is dropped in Finder.
final class PromisedFile: NSObject, NSFilePromiseProviderDelegate {
    let entry: Entry, folder: Bytes
    weak var model: Model?
    private static let queue = OperationQueue()

    init(_ entry: Entry, _ folder: Bytes, _ model: Model) {
        self.entry = entry
        self.folder = folder
        self.model = model
    }

    @MainActor static func provider(_ entry: Entry, _ model: Model) -> NSFilePromiseProvider? {
        guard let folder = model.path else { return nil }
        let file = PromisedFile(entry, folder, model)
        let provider = NSFilePromiseProvider(fileType: Icons.type(of: entry).identifier, delegate: file)
        provider.userInfo = file  // the provider's delegate reference is weak
        return provider
    }

    func filePromiseProvider(_: NSFilePromiseProvider, fileNameForType _: String) -> String { entry.name }
    func operationQueue(for _: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(_: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        DispatchQueue.main.async {
            guard let model = self.model else { return completionHandler(CocoaError(.userCancelled)) }
            model.promise(self.entry, in: self.folder, to: url, done: completionHandler)
        }
    }
}

// MARK: - List

struct FileList: NSViewRepresentable {
    @ObservedObject var model: Model

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        for (key, title, width) in [(SortKey.name, "Name", 340.0), (.size, "Size", 90), (.modified, "Modified", 190)] {
            let column = NSTableColumn(identifier: .init(key.rawValue))
            column.title = title
            column.width = width
            column.minWidth = key == .name ? 160 : 70
            column.resizingMask = key == .name ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            column.sortDescriptorPrototype = NSSortDescriptor(key: key.rawValue, ascending: key == .name)
            if key == .size { column.headerCell.alignment = .right }
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.sortDescriptors = [NSSortDescriptor(key: model.sortKey.rawValue, ascending: model.ascending)]
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setAccessibilityLabel("Files")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator, table = scroll.documentView as! NSTableView
        c.updating = true
        defer { c.updating = false }
        if c.rows != model.rows || c.path != model.path {
            let moved = c.path != model.path
            c.rows = model.rows
            c.path = model.path
            table.reloadData()
            if moved { table.scroll(.zero) }
        }
        let wanted = IndexSet(c.rows.indices.filter { model.selection.contains(c.rows[$0]) })
        if table.selectedRowIndexes != wanted { table.selectRowIndexes(wanted, byExtendingSelection: false) }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let model: Model
        var rows: [Entry] = []
        var path: Bytes?
        var updating = false
        private let dates: DateFormatter = {
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = .short
            return f
        }()

        init(_ model: Model) { self.model = model }

        func numberOfRows(in _: NSTableView) -> Int { rows.count }

        func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, let key = SortKey(rawValue: column.identifier.rawValue) else { return nil }
            let cell = table.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView
                ?? Self.makeCell(column.identifier, key)
            let entry = rows[row]
            switch key {
            case .name:
                cell.textField?.stringValue = entry.name
                cell.imageView?.image = Icons.icon(for: entry)
            case .size: cell.textField?.stringValue = entry.isFolder ? "" : human(entry.size)
            case .modified:
                cell.textField?.stringValue = dates.string(from: Date(timeIntervalSince1970: Double(entry.mtime)))
            }
            return cell
        }

        private static func makeCell(_ id: NSUserInterfaceItemIdentifier, _ key: SortKey) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = .byTruncatingMiddle
            text.translatesAutoresizingMaskIntoConstraints = false
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addSubview(text)
            cell.textField = text
            var leading: CGFloat = 2
            if key == .name {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 18),
                    image.heightAnchor.constraint(equalToConstant: 18),
                ])
                leading = 26
            } else {
                text.textColor = .secondaryLabelColor
                text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                if key == .size { text.alignment = .right }
            }
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: leading),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        func tableViewSelectionDidChange(_ note: Notification) {
            guard !updating, let table = note.object as? NSTableView else { return }
            model.selection = Set(table.selectedRowIndexes.map { rows[$0] })
        }

        func tableView(_ table: NSTableView, sortDescriptorsDidChange _: [NSSortDescriptor]) {
            guard let d = table.sortDescriptors.first, let key = d.key.flatMap(SortKey.init) else { return }
            model.sort(by: key, ascending: d.ascending)
        }

        func tableView(_: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            PromisedFile.provider(rows[row], model)
        }

        @objc func doubleClicked(_ table: NSTableView) {
            if rows.indices.contains(table.clickedRow) { model.open(rows[table.clickedRow]) }
        }
    }
}

// MARK: - Grid

struct FileGrid: NSViewRepresentable {
    @ObservedObject var model: Model

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 132, height: 146)
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        layout.sectionInset = NSEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)
        let grid = NSCollectionView()
        grid.collectionViewLayout = layout
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.register(GridItem.self, forItemWithIdentifier: GridItem.id)
        grid.dataSource = context.coordinator
        grid.delegate = context.coordinator
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        grid.setAccessibilityLabel("Files")
        let scroll = NSScrollView()
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator, grid = scroll.documentView as! NSCollectionView
        c.updating = true
        defer { c.updating = false }
        if c.rows != model.rows || c.path != model.path {
            let moved = c.path != model.path
            c.rows = model.rows
            c.path = model.path
            grid.reloadData()
            if moved { grid.scroll(.zero) }
        }
        let wanted = Set(c.rows.indices.filter { model.selection.contains(c.rows[$0]) }.map { IndexPath(item: $0, section: 0) })
        if grid.selectionIndexPaths != wanted { grid.selectionIndexPaths = wanted }
    }

    @MainActor final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        let model: Model
        var rows: [Entry] = []
        var path: Bytes?
        var updating = false

        init(_ model: Model) { self.model = model }

        func collectionView(_: NSCollectionView, numberOfItemsInSection _: Int) -> Int { rows.count }

        func collectionView(_ grid: NSCollectionView, itemForRepresentedObjectAt i: IndexPath) -> NSCollectionViewItem {
            let item = grid.makeItem(withIdentifier: GridItem.id, for: i) as! GridItem
            item.show(rows[i.item], model)
            return item
        }

        private func selectionChanged(_ grid: NSCollectionView) {
            if !updating { model.selection = Set(grid.selectionIndexPaths.map { rows[$0.item] }) }
        }

        func collectionView(_ grid: NSCollectionView, didSelectItemsAt _: Set<IndexPath>) { selectionChanged(grid) }
        func collectionView(_ grid: NSCollectionView, didDeselectItemsAt _: Set<IndexPath>) { selectionChanged(grid) }

        func collectionView(_: NSCollectionView, pasteboardWriterForItemAt i: IndexPath) -> NSPasteboardWriting? {
            PromisedFile.provider(rows[i.item], model)
        }
    }
}

final class GridItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("file")

    private final class Cell: NSView {
        var opened: () -> Void = {}
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { opened() } else { super.mouseDown(with: event) }
        }
    }

    private let picture = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var request: Int?
    private var shown: Entry?

    override func loadView() {
        let cell = Cell()
        cell.wantsLayer = true
        cell.layer?.cornerRadius = 8
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.unregisterDraggedTypes()
        label.alignment = .center
        label.font = .systemFont(ofSize: 11)
        label.lineBreakMode = .byTruncatingMiddle
        for view in [picture, label] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            cell.addSubview(view)
        }
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),
            picture.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            picture.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            picture.heightAnchor.constraint(equalToConstant: 112),
            label.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 4),
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
        ])
        view = cell
    }

    func show(_ entry: Entry, _ model: Model) {
        shown = entry
        label.stringValue = entry.name
        view.toolTip = entry.isFile ? "\(entry.name)\n\(human(entry.size))" : entry.name
        picture.image = Icons.icon(for: entry)
        (view as? Cell)?.opened = { [weak model] in model?.open(entry) }
        if Thumbnails.canPreview(entry), let serial = model.serial, let path = model.path {
            request = Thumbnails.shared.load(serial, path, entry) { [weak self] image in
                if self?.shown == entry { self?.picture.image = image }
            }
        }
        highlight()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        request.map(Thumbnails.shared.cancel)
        request = nil
        shown = nil
    }

    override var isSelected: Bool { didSet { highlight() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { highlight() } }

    private func highlight() {
        guard isViewLoaded else { return }
        let on = highlightState == .forSelection || (isSelected && highlightState != .forDeselection)
        view.layer?.backgroundColor = on ? NSColor.controlAccentColor.withAlphaComponent(0.35).cgColor : nil
    }
}
