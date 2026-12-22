// The Phone Copy window.

import SwiftUI
import UniformTypeIdentifiers

@main
struct PhoneCopyApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var model = Model()

    var body: some Scene {
        Window("Phone Copy", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 760, minHeight: 480)
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1000, height: 660)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Refresh") { model.reload() }.keyboardShortcut("r")
                Button("Enclosing Folder") { model.goUp() }.keyboardShortcut(.upArrow).disabled(model.parent == nil)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: Model?

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let model, let job = model.job else { return .terminateNow }
        let ask = NSAlert()
        ask.messageText = "A copy is still running"
        ask.informativeText = "Files that are already copied stay. You can continue later."
        ask.addButton(withTitle: "Stop and Quit")
        ask.addButton(withTitle: "Keep Copying")
        guard ask.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        model.cancel()
        let limit = Date().addingTimeInterval(5)  // lets it remove half-copied files
        while job.progress.isActive && Date() < limit { usleep(20_000) }
        return .terminateNow
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    @State private var isDropTarget = false

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 300)
        } detail: {
            VStack(spacing: 0) {
                if let help = model.help {
                    Text(help).textSelection(.enabled).frame(maxWidth: 520, alignment: .leading).padding(30)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    browser
                }
                Divider()
                BottomBar(model: model)
            }
            .navigationTitle(model.title)
            .navigationSubtitle(model.trail)
            .toolbar { toolbar }
        }
        .alert("Phone Copy", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.alert ?? "")
        }
    }

    private var sidebar: some View {
        List(selection: Binding(get: { model.path }, set: { if let p = $0, p != model.path { model.load(p) } })) {
            Section(model.devices.first { $0.serial == model.serial }?.model ?? "No phone") {
                ForEach(model.places) { Label($0.title, systemImage: $0.icon).tag($0.path) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.devices.count > 1 {
                Picker("Phone", selection: Binding(get: { model.serial ?? "" }, set: { model.choose($0) })) {
                    ForEach(model.devices, id: \.serial) { Text($0.model).tag($0.serial) }
                }
                .labelsHidden().padding(10)
            }
        }
    }

    private var browser: some View {
        Group {
            if model.grid { FileGrid(model: model) } else { FileList(model: model) }
        }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 3)
                    .overlay {
                        Text("Copy to “\(model.title)” on the phone").font(.title3).padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            model.send(files)
            return !files.isEmpty
        } isTargeted: { isDropTarget = $0 }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { model.goUp() } label: { Label("Up", systemImage: "chevron.up") }
                .help("Go to the enclosing folder").disabled(model.parent == nil)
        }
        ToolbarItemGroup {
            Picker("View", selection: $model.grid) {
                Label("List", systemImage: "list.bullet").tag(false)
                Label("Grid", systemImage: "square.grid.2x2").tag(true)
            }
            .pickerStyle(.segmented)
            Menu {
                Picker("Sort by", selection: Binding(get: { model.sortKey }, set: { model.sort(by: $0, ascending: $0 == .name) })) {
                    Text("Name").tag(SortKey.name)
                    Text("Size").tag(SortKey.size)
                    Text("Modified").tag(SortKey.modified)
                }
                .pickerStyle(.inline)
                Toggle("Include Hidden Files", isOn: $model.showHidden)
            } label: { Label("Options", systemImage: "ellipsis.circle") }
            Button { model.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Refresh").disabled(model.path == nil)
            Button { model.chooseFilesToSend() } label: { Label("Send to Phone…", systemImage: "square.and.arrow.up") }
                .labelStyle(.titleAndIcon)
                .help("Copy files from this Mac into the folder shown").disabled(model.path == nil)
        }
    }
}

struct BottomBar: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Save to:").foregroundStyle(.secondary)
                Text((model.dest as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                Text(model.freeSpace).foregroundStyle(.secondary)
                Spacer()
                Button("Change…") { model.chooseDest() }
                Button("Show in Finder") { model.showDest() }
            }
            if model.job != nil { ProgressView(value: model.fraction) }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    if !model.status.isEmpty { Text(model.status) }
                    if model.job == nil && model.path != nil { Text(model.summary).foregroundStyle(.secondary) }
                }
                .monospacedDigit().lineLimit(1)
                Spacer()
                Button("Select All") { model.selection = Set(model.rows) }.disabled(model.rows.isEmpty)
                if model.job != nil { Button("Cancel") { model.cancel() } }
                Button("Copy to Mac") { model.copySelection() }
                    .buttonStyle(.borderedProminent).disabled(model.selection.isEmpty)
            }
        }
        .padding(12)
    }
}
