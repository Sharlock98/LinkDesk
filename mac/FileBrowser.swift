import SwiftUI
import UniformTypeIdentifiers

// The command line SDK ships the State property wrapper without the State macro plugin.
private typealias ViewState<Value> = SwiftUI.State<Value>

enum FileSide { case local, remote }
enum Navigation { case open, back, forward, refresh }
enum FileColumn: String, CaseIterable {
    case name = "名称", modified = "修改时间", size = "大小", kind = "类型"
}

struct BrowserState {
    private(set) var directory: FileListing?
    private(set) var back = [String]()
    private(set) var forward = [String]()
    private(set) var selection = Set<Data>()
    private var anchor: Data?
    var filter = "" { didSet { clearSelection(); applyFilter() } }
    var showHidden = true { didSet { clearSelection(); applyFilter() } }
    private(set) var sort = FileColumn.name
    private(set) var ascending = true
    private var sorted = [FileEntry]()
    private(set) var visible = [FileEntry]()
    var path: String { directory?.path ?? "" }
    var selected: FileEntry? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return directory?.items.first { $0.id == id }
    }
    var selectedItems: [FileEntry] { visible.filter { selection.contains($0.id) } }

    mutating func clearSelection() { selection.removeAll(); anchor = nil }
    mutating func selectAll() {
        selection = Set(visible.map(\.id))
        anchor = visible.first?.id
    }

    mutating func select(_ id: Data, modifiers: NSEvent.ModifierFlags = []) {
        if modifiers.contains(.shift), let anchor,
           let start = visible.firstIndex(where:{ $0.id == anchor }),
           let end = visible.firstIndex(where:{ $0.id == id }) {
            if !modifiers.contains(.command) { selection.removeAll() }
            selection.formUnion(visible[min(start,end)...max(start,end)].map(\.id))
            return
        }
        anchor = id
        if modifiers.contains(.command) {
            if !selection.insert(id).inserted { selection.remove(id) }
        } else { selection = [id] }
    }

    func group(containing item: FileEntry) -> [FileEntry] {
        selection.contains(item.id) ? selectedItems : [item]
    }

    mutating func show(_ next: FileListing, via action: Navigation = .open) {
        if let previous = directory?.path, !previous.utf8.elementsEqual(next.path.utf8) {
            switch action {
            case .back: _ = back.popLast(); forward.append(previous)
            case .forward: _ = forward.popLast(); back.append(previous)
            case .open: back.append(previous); forward.removeAll()
            case .refresh: break
            }
            filter = ""
        }
        clearSelection()
        directory = next
        sortItems()
    }

    mutating func selectReceived(_ names: [String]) {
        guard !names.isEmpty else { return }
        filter = ""
        if names.contains(where:{ $0.hasPrefix(".") }) { showHidden = true }
        let ids = Set(names.map { Data($0.utf8) })
        selection = Set(visible.lazy.map(\.id).filter(ids.contains))
        if selection.isEmpty && names.count == 1, let match = visible.first(where:{ $0.name == names[0] }) {
            selection.insert(match.id)
        }
        anchor = selection.first
    }

    mutating func order(by column: FileColumn) {
        ascending = sort == column ? !ascending : true
        sort = column
        sortItems()
    }

    // Progress and selection updates should not sort a large directory again.
    private mutating func applyFilter() {
        if showHidden && filter.isEmpty { visible = sorted; return }
        visible = sorted.filter {
            (showHidden || !$0.name.hasPrefix(".")) && (filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter))
        }
    }

    private mutating func sortItems() {
        guard let directory else { return }
        sorted = directory.items.sorted { a,b in
            if a.folder != b.folder { return a.folder }
            let (x,y) = ascending ? (a,b) : (b,a)
            switch sort {
            case .modified where x.modified != y.modified: return (x.modified ?? .distantPast) < (y.modified ?? .distantPast)
            case .size where x.size != y.size: return (x.size ?? 0) < (y.size ?? 0)
            case .kind where x.kind != y.kind: return x.kind.localizedStandardCompare(y.kind) == .orderedAscending
            default: return x.name.localizedStandardCompare(y.name) == .orderedAscending
            }
        }
        applyFilter()
    }
}

struct FileDrag: Codable, Transferable {
    let window: UUID
    let local: Bool
    let path: Data
    let ids: Set<Data>

    func sourceEntries(in source: BrowserState, windowID: UUID, destination: FileSide) -> [FileEntry]? {
        guard window == windowID, local != (destination == .local), !ids.isEmpty,
              path == Data(source.path.utf8) else { return nil }
        let entries = source.visible.filter { ids.contains($0.id) }
        return entries.count == ids.count ? entries : nil
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType:UTType(exportedAs:"local.linkdesk.entry"))
            .visibility(.ownProcess)
    }
}

enum BrowserDrop: Transferable {
    case internalDrag(FileDrag)
    case finder(URL)

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing:{ (value: FileDrag) in BrowserDrop.internalDrag(value) })
        DataRepresentation(importedContentType:.fileURL) { data in
            guard let url = URL(dataRepresentation:data,relativeTo:nil), url.isFileURL else {
                throw TransferError("无法读取访达文件路径。")
            }
            return BrowserDrop.finder(url)
        }
    }
}

struct FileBrowser: View {
    @ObservedObject var model: Transfers
    @Binding var state: BrowserState
    let side: FileSide
    @Environment(\.colorScheme) private var scheme
    @ViewState private var filtering = false
    @ViewState private var editing = false
    @ViewState private var draft = ""
    @ViewState private var dropping = false
    @FocusState private var focus: String?
    private var local: Bool { side == .local }
    private var background: Color {
        scheme == .dark ? Color(nsColor:.textBackgroundColor) : Color(red:0.93,green:0.947,blue:0.952)
    }
    private var tools: Color {
        scheme == .dark ? Color(nsColor:.windowBackgroundColor) : Color(red:0.969,green:0.974,blue:0.98)
    }
    private var ink: Color {
        scheme == .dark ? .primary : Color(red:0.15,green:0.18,blue:0.26)
    }
    private var canSend: Bool {
        model.directory != nil && model.local.directory != nil && !state.selection.isEmpty
    }

    private func editPath() {
        draft = state.path
        editing = true
        focus = "path"
    }

    private func send() {
        model.transfer(state.selectedItems,from:side)
    }

    private var actions: some View {
        Menu {
            Button("全选") { state.selectAll() }.disabled(state.visible.isEmpty)
            Button("取消选择") { state.clearSelection() }.disabled(state.selection.isEmpty)
            Divider()
            Button("刷新") { model.browse(side,state.path,via:.refresh) }
            Button("主目录") { model.browse(side,local ? NSHomeDirectory() : ".") }
            Button("前往目录…") { editPath() }
            Toggle("显示隐藏文件",isOn:$state.showHidden)
            Divider()
            if local {
                Button("选择本机目录…") { model.chooseFolder() }
                Button("从访达选择文件或文件夹…") { model.chooseUpload() }.disabled(model.directory == nil)
            } else {
                Button("另存为…") {
                    if let file = state.selected { model.transfer(file,from:side,saveAs:true) }
                }.disabled(state.selected?.folder != false)
            }
        } label: { Text("操作") }
            .menuStyle(.borderlessButton).fixedSize()
    }

    private var heading: some View {
        HStack(spacing:12) {
            Image(systemName:local ? "laptopcomputer" : "server.rack")
                .font(.system(size:14,weight:.semibold)).foregroundStyle(.white)
                .frame(width:25,height:25)
                .background(local ? Color(red:0.00,green:0.30,blue:0.48) : Color(red:0.91,green:0.32,blue:0.10),
                            in:RoundedRectangle(cornerRadius:8))
            Text(local ? "本机" : model.device).font(.system(size:15,weight:.medium))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength:0)
            if filtering {
                TextField("筛选文件",text:$state.filter).textFieldStyle(.roundedBorder)
                    .frame(maxWidth:145).focused($focus,equals:"filter")
                    .onExitCommand { state.filter = ""; filtering = false }
                Button { state.filter = ""; filtering = false } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)
                }.help("清除筛选")
            } else {
                Button { filtering = true; focus = "filter" } label: {
                    Label("筛选",systemImage:"magnifyingglass")
                }.fixedSize()
            }
            actions
            Button(action:send) {
                HStack(spacing:5) {
                    if !local { Image(systemName:"arrow.left") }
                    Text(local ? "上传" : "下载")
                    if state.selection.count > 1 { Text(String(state.selection.count)).monospacedDigit() }
                    if local { Image(systemName:"arrow.right") }
                }.font(.system(size:13,weight:.semibold)).padding(.horizontal,10).frame(height:27)
                    .foregroundStyle(canSend ? Color.white : .primary)
                    .background(canSend ? Color.accentColor : Color.secondary.opacity(0.13),
                                in:RoundedRectangle(cornerRadius:7))
            }.fixedSize().disabled(!canSend)
                .help(local ? "上传到右侧当前目录" : "下载到左侧当前目录")
        }.buttonStyle(.plain).padding(.horizontal,16).frame(height:54)
            .onChange(of:state.path) { _,_ in filtering = false }
    }

    private var breadcrumbs: some View {
        let parts = state.path.split(separator:"/")
        return ScrollViewReader { proxy in
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:8) {
                    Button { model.browse(side,"/") } label: {
                        Image(systemName:local ? "internaldrive" : "externaldrive")
                    }.help("根目录")
                    ForEach(parts.indices,id:\.self) { i in
                        Image(systemName:"chevron.right").font(.system(size:11,weight:.semibold))
                        Button {
                            let prefix = state.path.hasPrefix("/") ? "/" : ""
                            model.browse(side,prefix + parts[...i].joined(separator:"/"))
                        } label: {
                            HStack(spacing:5) {
                                Image(systemName:"folder.fill").foregroundStyle(Color(red:0.26,green:0.74,blue:0.94))
                                Text(String(parts[i])).lineLimit(1)
                            }
                        }.id(i)
                    }
                }.padding(.vertical,5)
            }.onChange(of:state.path,initial:true) { _,_ in
                if let last = parts.indices.last { proxy.scrollTo(last,anchor:.trailing) }
            }
        }
    }

    private var navigation: some View {
        HStack(spacing:12) {
            Button { if let path = state.back.last { model.browse(side,path,via:.back) } } label: {
                Image(systemName:"chevron.left").frame(width:18,height:26)
            }.disabled(state.back.isEmpty).help("后退")
            Button { if let path = state.forward.last { model.browse(side,path,via:.forward) } } label: {
                Image(systemName:"chevron.right").frame(width:18,height:26)
            }.disabled(state.forward.isEmpty).help("前进")
            if editing {
                TextField("输入目录路径",text:$draft).focused($focus,equals:"path")
                    .onSubmit { editing = false; model.browse(side,draft) }
                    .onExitCommand { editing = false }
            } else { breadcrumbs }
            Button { if editing { editing = false } else { editPath() } } label: {
                Image(systemName:editing ? "xmark" : "pencil").frame(width:18,height:24)
            }.help(editing ? "取消" : "输入目录路径")
            Button { model.browse(side,state.path,via:.refresh) } label: {
                Image(systemName:"arrow.clockwise").frame(width:18,height:24)
            }.help("刷新")
        }.font(.system(size:13,weight:.medium)).buttonStyle(.plain)
            .padding(.horizontal,16).frame(height:46)
            .onChange(of:focus) { _,value in if value != "path" { editing = false } }
            .onChange(of:state.path) { _,_ in editing = false }
    }

    private func width(_ column: FileColumn, _ total: CGFloat) -> CGFloat {
        let date = min(164,max(123,total*0.24)), size = min(114,max(76,total*0.16))
        let kind = min(99,max(62,total*0.14))
        switch column {
        case .name: return total-date-size-kind
        case .modified: return date
        case .size: return size
        case .kind: return kind
        }
    }

    private func header(_ total: CGFloat) -> some View {
        HStack(spacing:0) {
            ForEach(FileColumn.allCases,id:\.self) { column in
                Button { state.order(by:column) } label: {
                    HStack(spacing:2) {
                        Text(column.rawValue)
                        Spacer(minLength:0)
                        if state.sort == column {
                            Image(systemName:state.ascending ? "chevron.up" : "chevron.down").font(.system(size:10))
                        }
                    }.padding(.leading,column == .name ? 18 : 10).padding(.trailing,8)
                        .frame(width:width(column,total),height:44)
                        .overlay(alignment:.trailing) { if column != .kind { Color(nsColor:.separatorColor).frame(width:1) } }
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.font(.system(size:12,weight:.semibold))
    }

    private func open(_ item: FileEntry) {
        if item.folder, let directory = state.directory { model.browse(side,directory.child(item.name)) }
    }

    @ViewBuilder private func row(_ item: FileEntry, total: CGFloat) -> some View {
        BrowserRow(item:item,total:total,selected:state.selection.contains(item.id),
                   widths:FileColumn.allCases.map { width($0,total) })
            .onTapGesture {
                focus = "list"
                state.select(item.id,modifiers:NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags)
            }
            .simultaneousGesture(TapGesture(count:2).onEnded { open(item) })
            .contextMenu {
                if item.folder { Button("打开目录") { open(item) } }
                Button(local ? "上传到远端" : "下载到本机") {
                    model.transfer(state.group(containing:item),from:side)
                }.disabled(model.directory == nil || model.local.directory == nil)
                if !local && !item.folder {
                    Button("另存为…") { model.transfer(item,from:side,saveAs:true) }
                }
            }
            .draggable(FileDrag(window:model.dragID,local:local,path:Data(state.path.utf8),
                                ids:state.selection.contains(item.id) ? state.selection : [item.id])) {
                Label(state.selection.contains(item.id) && state.selection.count > 1 ?
                      "\(state.selection.count) 个项目" : item.name,systemImage:item.folder ? "folder.fill" : "doc")
                    .lineLimit(1).padding(8).background(.regularMaterial,in:RoundedRectangle(cornerRadius:7))
            }
    }

    private func accept(_ drags: [BrowserDrop]) -> Bool {
        guard !model.busy, model.directory != nil, !drags.isEmpty else { return false }
        let source = local ? model.remote : model.local
        if drags.count == 1, case .internalDrag(let drag) = drags[0],
           let entries = drag.sourceEntries(in:source,windowID:model.dragID,destination:side) {
            model.transfer(entries,from:local ? .remote : .local)
            return true
        }
        let urls = drags.compactMap { drop -> URL? in
            if case .finder(let url) = drop { return url }
            return nil
        }
        guard !local, urls.count == drags.count else { return false }
        model.upload(urls)
        return true
    }

    private func listing(_ total: CGFloat) -> some View {
        let items = state.visible
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing:0) {
                    if state.path != "/" && !state.path.isEmpty && state.filter.isEmpty {
                        Button { if let dir = state.directory { model.browse(side,dir.child("..")) } } label: {
                            HStack(spacing:8) {
                                Image(systemName:"folder.fill").font(.system(size:19)).foregroundStyle(Color(red:0.26,green:0.74,blue:0.94))
                                Text("..")
                                Spacer()
                            }.padding(.horizontal,18).frame(height:40).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("上级目录")
                    }
                    ForEach(items) { item in row(item,total:total) }
                    if items.isEmpty {
                        Text(state.filter.isEmpty ? "此目录没有可显示的文件" : "没有匹配的文件")
                            .foregroundStyle(.secondary).padding(.top,54)
                    }
                }
            }.id(Data(state.path.utf8))
                .onChange(of:state.selection) { _,ids in
                    if ids.count == 1, let id = ids.first { proxy.scrollTo(id) }
                }
        }.frame(maxWidth:.infinity,maxHeight:.infinity).contentShape(Rectangle())
            .overlay { if dropping { Rectangle().strokeBorder(Color.accentColor,lineWidth:2) } }
            .focusable().focusEffectDisabled().focused($focus,equals:"list")
            .onCommand(#selector(NSResponder.selectAll(_:))) { state.selectAll() }
            .onExitCommand { state.clearSelection() }
            .dropDestination(for:BrowserDrop.self) { drags,_ in accept(drags) }
                isTargeted: { dropping = $0 }
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing:0) {
                VStack(spacing:0) { heading; navigation }.background(tools)
                header(geo.size.width)
                Divider()
                listing(geo.size.width)
            }.frame(width:geo.size.width,height:geo.size.height)
                .foregroundStyle(ink).background(background)
        }
    }
}

private struct BrowserRow: View {
    let item: FileEntry
    let total: CGFloat
    let selected: Bool
    let widths: [CGFloat]
    @ViewState private var hovered = false
    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd HH:mm"
        return formatter
    }()

    private var icon: String {
        if item.folder { return "folder.fill" }
        switch item.kind {
        case "zip","gz","rar","7z","tar": return "doc.zipper"
        case "png","jpeg","jpg","svg","heic","gif": return "photo"
        case "mp4","mov","mkv": return "film"
        case "mp3","wav","m4a": return "music.note"
        case "pdf","txt","doc","docx","md": return "doc.text"
        default: return "doc"
        }
    }

    var body: some View {
        HStack(spacing:0) {
            HStack(spacing:8) {
                Image(systemName:icon).font(.system(size:item.folder ? 19 : 17))
                    .foregroundStyle(item.folder ? Color(red:0.26,green:0.74,blue:0.94) : (icon == "doc.zipper" ? .orange : .secondary))
                    .frame(width:22)
                VStack(alignment:.leading,spacing:1) {
                    Text(item.name).font(.system(size:12.5,weight:.medium)).truncationMode(.middle)
                    if item.permissions != nil {
                        Text(item.mode).font(.system(size:10,design:.monospaced)).foregroundStyle(.primary.opacity(0.75))
                    }
                }
            }.padding(.leading,18).padding(.trailing,6).frame(width:widths[0],alignment:.leading)
            Group {
                Text(item.modified.map(Self.timestamp.string(from:)) ?? "—")
                    .padding(.leading,10).frame(width:widths[1],alignment:.leading)
                Text(item.size.map(byteCount) ?? "—")
                    .padding(.leading,10).frame(width:widths[2],alignment:.leading)
                Text(item.kind).padding(.leading,10).padding(.trailing,7).frame(width:widths[3],alignment:.leading)
            }.font(.system(size:11.5)).foregroundStyle(.primary.opacity(0.76))
        }.lineLimit(1).frame(width:total,height:40)
            .opacity(item.name.hasPrefix(".") && !selected ? 0.8 : 1)
            .background(selected ? Color.accentColor.opacity(0.17) : Color.primary.opacity(hovered ? 0.055 : 0))
            .frame(minWidth:0,maxWidth:.infinity,alignment:.leading)
            .contentShape(Rectangle()).onHover { hovered = $0 }.help(item.name)
    }
}
