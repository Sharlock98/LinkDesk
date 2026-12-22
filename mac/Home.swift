import SwiftUI

extension DisconnectPower {
    @discardableResult
    static func showSetup(enabling: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = "设置 Windows 断开后的电源操作"
        guard let url = Bundle.main.url(forResource:"LinkDeskPower",withExtension:"ps1"),
              let script = try? String(contentsOf:url,encoding:.utf8) else {
            alert.informativeText = "应用内缺少 LinkDeskPower.ps1，请重新构建或安装完整应用。"
            alert.runModal()
            return false
        }
        alert.informativeText = """
        1. 保持「保持运行」并连接电脑。在「会话 → 配置断开后的电源操作」复制命令，打开远程 Windows PowerShell，检查后粘贴并执行一次。

        2. 命令会在当前用户的开始菜单创建 3 个快捷方式。请确保 Ctrl + Alt + Shift 加 F9、F10、F11 没有被占用。无需管理员权限。

        3. 回到连接设置，选择电源操作并保存。下次连接生效。5 分钟内重新连接会取消延时睡眠。

        只有主动断开才发送快捷键。Windows 必须支持所选电源状态，锁屏或快捷键冲突时可能无效。休眠后不一定能远程唤醒。
        """
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"复制配置命令")
        if enabling { alert.addButton(withTitle:"已配置，启用") }
        let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:390,height:108))
        let text = NSTextView(frame:scroll.bounds)
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize:11,weight:.regular)
        text.string = script
        scroll.hasVerticalScroller = true
        scroll.documentView = text
        alert.accessoryView = scroll
        switch alert.runModal() {
        case .alertThirdButtonReturn: return enabling
        case .alertSecondButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(script,forType:.string)
        default: break
        }
        return false
    }
}

final class Connections: ObservableObject {
    @Published var records: [PC] = []
    @Published var pc = PC() {
        didSet {
            if oldValue.loginIdentity != pc.loginIdentity {
                password = ""
                message = ""
                hasPassword = passwords.contains(pc)
            }
        }
    }
    @Published var password = ""
    @Published var message = ""
    @Published private(set) var pending: Session?
    @Published private(set) var retryDeadline: Date?
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var active: Session?
    var busy: Bool { pending != nil }
    var openTransfers: (@MainActor (PC) -> Void)?
#if LINKDESK_GAME
    var openGame: (@MainActor (PC) -> Void)?
    @Published var streamingHost: String?
#endif
    var transferFocused = false {
        didSet { active?.clipboardPaused = transferFocused }
    }
    var selectionChanged: (() -> Void)?
    var existing: Session? { session(for:pc) }
    @Published private(set) var hasPassword = false
    var canConnect: Bool { pc.valid && (existing != nil || hasPassword || !password.isEmpty) }
    private let store = "savedPCs"
    let defaults: UserDefaults
    private let passwords: LocalPasswords

    init(defaults: UserDefaults = .standard, passwords: LocalPasswords = LocalPasswords()) {
        self.defaults = defaults
        self.passwords = passwords
        if let data = defaults.data(forKey:store),
           let saved = try? JSONDecoder().decode([PC].self, from:data) {
            records = saved.filter { ($0.resolution == PC.matchDisplay || PC.sizes.indices.contains($0.resolution))
                && (0...2).contains($0.quality) }
            if let first = records.first { pc = first }
        }
        hasPassword = passwords.contains(pc)
    }
    func select(_ item: PC) {
        guard !busy else { return }
        pc = item
        password = ""
        hasPassword = passwords.contains(item)
        message = ""
    }
    func save() {
        guard pc.valid else { return }
        if let old = records.first(where: { $0.id == pc.id && $0.loginIdentity != pc.loginIdentity }) {
            do { try passwords.forget(old) }
            catch { message = "旧连接的密码未能移除，请检查应用目录权限。"; return }
        }
        records.removeAll { $0.id == pc.id || $0.loginIdentity == pc.loginIdentity }
        records.insert(pc,at:0)
        persist()
    }
    func savedProfile(_ target: PC) -> Bool {
        records.contains { $0.id == target.id && $0.loginIdentity == target.loginIdentity }
    }

    func sharedPassword(for target: PC, entered: String) throws -> (secret:String, update:Bool) {
        guard savedProfile(target) else { throw TransferError("电脑记录已移除或更改，请重新选择电脑。") }
        if !entered.isEmpty { return (entered,true) }
        if pc.loginIdentity == target.loginIdentity && !password.isEmpty { return (password,true) }
        do { return (try passwords.read(target),false) }
        catch { throw TransferError("无法读取这台电脑的共享密码，请输入密码后再连接。") }
    }

    func saveSharedPassword(_ secret: String, for target: PC) throws {
        guard savedProfile(target) else { throw TransferError("电脑记录已更改，未保存共享密码。") }
        try passwords.save(secret,for:target)
        if pc.loginIdentity == target.loginIdentity {
            hasPassword = true
            if password == secret { password = "" }
        }
    }

    func forgetPassword() {
        guard !busy else { return }
        do {
            try passwords.forget(pc)
            hasPassword = false
            password = ""
            message = ""
        } catch { message = "无法删除已保存的密码，请检查应用目录权限。" }
    }
    func remove(_ item: PC) {
        guard !busy else { return }
        do { try passwords.forget(item) }
        catch { message = "无法移除密码，已保留此电脑记录。"; return }
        records.removeAll { $0.id == item.id }
        if pc.id == item.id { select(records.first ?? PC()) }
        hasPassword = passwords.contains(pc)
        persist()
    }
    private func persist() {
        defaults.set(try? JSONEncoder().encode(records),forKey:store)
    }
    func session(for item: PC) -> Session? {
        sessions.first { $0.pc.loginIdentity == item.loginIdentity }
    }

    func show(_ session: Session?) {
        if let session, !sessions.contains(session) { return }
        if active !== session {
            active?.deactivate()
            active = session
            session?.clipboardPaused = transferFocused
            session?.activate()
        }
        selectionChanged?()
    }

    func addTab() {
        if !busy, existing != nil {
            select(records.first(where: { session(for:$0) == nil }) ?? PC())
        }
        show(nil)
    }

    func cycle(_ step: Int) {
        guard !sessions.isEmpty else { return }
        let index = active.flatMap { sessions.firstIndex(of:$0) } ?? (step > 0 ? -1 : 0)
        show(sessions[(index + step + sessions.count) % sessions.count])
    }

    func stopAll() {
        pending?.stop()
        for s in sessions { s.stop() }
    }

    private var afterDisconnect: (() -> Void)?
    var disconnectingAll: Bool { afterDisconnect != nil }
    func disconnectAll(then completion: @escaping () -> Void) {
        guard !disconnectingAll else { return }
        guard !sessions.isEmpty else { completion(); return }
        afterDisconnect = completion
        pending?.stop()
        for session in sessions { session.disconnect() }
    }

    private func ended(_ session: Session, error: String) {
        if pending === session {
            retryDeadline = nil
            pending = nil
        }
        if !error.isEmpty {
            message = sessions.isEmpty ? error : "\(session.pc.title) · \(error)"
        }
        guard let index = sessions.firstIndex(of:session) else { return }
        sessions.remove(at:index)
        if sessions.isEmpty, let completion = afterDisconnect {
            afterDisconnect = nil
            active = nil
            completion()
            return
        }
        if active === session {
            show(sessions.isEmpty ? nil : sessions[min(index,sessions.count-1)])
        } else {
            selectionChanged?()
        }
    }

    func connect() {
        if let pending { pending.stop(); return }
        guard canConnect, !disconnectingAll else { return }
        if let existing { show(existing); return }
#if LINKDESK_GAME
        if pc.host.lowercased() == streamingHost {
            message = "这台电脑正在游戏串流，请先结束串流再使用远程桌面。"
            return
        }
#endif
        let target = pc
        let entered = password
        let secret: String
        do { secret = entered.isEmpty ? try passwords.read(target) : entered }
        catch {
            message = "无法读取已保存的密码。请手动输入，登录成功后将重新保存。"
            return
        }
        message = ""
        let s = Session(target)
        pending = s
        s.waiting = { [weak self, weak s] deadline in
            guard let self, let s, self.pending === s else { return }
            self.retryDeadline = deadline
        }
        // The settings form is locked only while authentication is pending.
        s.started = { [weak self, weak s] in
            guard let self, let s, self.pending === s else { return }
            self.save()
            if !entered.isEmpty {
                do { try self.passwords.save(entered, for:target) }
                catch { self.message = "本次已连接，但密码未能保存。请检查 LinkDesk 数据目录权限。" }
            }
            self.hasPassword = self.passwords.contains(target)
            self.retryDeadline = nil
            self.pending = nil
            self.sessions.append(s)
            // A user who returned to another desktop during login keeps keyboard focus there.
            self.show(self.active ?? s)
        }
        s.finished = { [weak self, weak s] error in
            if let s { self?.ended(s,error:error) }
        }
        password = ""
        s.start(secret, shareInitialClipboard:sessions.isEmpty && !transferFocused)
    }
}

struct Brand: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius:12)
                .fill(LinearGradient(colors:[Color(red:0.31,green:0.58,blue:1),Color(red:0.22,green:0.25,blue:0.83)],startPoint:.topLeading,endPoint:.bottomTrailing))
            Image(systemName:"display").font(.system(size:23,weight:.medium)).foregroundColor(.white)
            Image(systemName:"arrow.up.right").font(.system(size:10,weight:.heavy)).offset(y:-2).foregroundColor(.white)
        }.frame(width:40,height:40)
    }
}

// Text on the window needs a lighter blue than the fill behind white labels.
private struct HomeColors {
    let scheme: ColorScheme
    let contrast: ColorSchemeContrast
    private var dark: Bool { scheme == .dark }
    private var strong: Bool { contrast == .increased }
    let accent = Color(red:0.14,green:0.34,blue:0.86)
    var link: Color { dark ? Color(red:0.56,green:0.78,blue:1) : Color(red:0.04,green:0.28,blue:0.68) }
    var detail: Color { strong ? .primary : (dark ? Color(red:0.78,green:0.81,blue:0.86) : Color(red:0.26,green:0.29,blue:0.35)) }
    var hint: Color { strong ? .primary : (dark ? Color(red:0.71,green:0.75,blue:0.81) : Color(red:0.33,green:0.37,blue:0.43)) }
    var field: Color { dark ? Color(red:0.16,green:0.17,blue:0.20) : .white }
    var outline: Color { strong ? detail : (dark ? Color(red:0.42,green:0.46,blue:0.52) : Color(red:0.51,green:0.55,blue:0.61)) }
    var selection: Color { dark ? Color(red:0.15,green:0.23,blue:0.36) : Color(red:0.86,green:0.91,blue:1) }
    var inactive: Color { dark ? Color(white:0.21) : Color(white:0.90) }
    var error: Color { dark ? Color(red:1,green:0.59,blue:0.56) : Color(red:0.73,green:0.09,blue:0.12) }
}

private struct ConnectionButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    let colors: HomeColors
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        let fill = prominent ? colors.accent : colors.selection
        let text = prominent ? Color.white : colors.link
        configuration.label
            .font(.system(size:13,weight:.medium))
            .foregroundStyle(enabled ? text : colors.hint)
            .padding(.horizontal,14).frame(height:30)
            .background(enabled ? fill : colors.inactive,in:Capsule())
            .overlay(Capsule().strokeBorder(enabled && !prominent ? colors.link.opacity(0.6) : .clear))
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct Home: View {
    @ObservedObject var model: Connections
    @FocusState private var focus: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var colors: HomeColors { HomeColors(scheme:scheme,contrast:contrast) }
    private var saved: Bool { model.records.contains { $0.id == model.pc.id } }
    private func computerRow(_ item: PC) -> some View {
        let selected = model.pc.id == item.id
        return HStack(spacing:5) {
            Button {
                if let session = model.session(for:item) { model.show(session); return }
                model.select(item)
                focus = "password"
            } label: {
                HStack(spacing:7) {
                    Image(systemName:"desktopcomputer").font(.system(size:16))
                        .foregroundStyle(selected ? colors.link : colors.detail)
                        .overlay(alignment:.bottomTrailing) {
                            if model.session(for:item) != nil {
                                Circle().fill(.green).frame(width:8,height:8).offset(x:2,y:1)
                                    .accessibilityLabel("已连接")
                            }
                        }
                    VStack(alignment:.leading,spacing:3) {
                        Text(item.title).fontWeight(.medium).minimumScaleFactor(0.85)
                        Text(item.user).font(.system(size:11)).foregroundStyle(colors.detail)
                    }.lineLimit(1)
                    Spacer(minLength:0)
                }.padding(.vertical,10).contentShape(Rectangle())
            }.help("\(item.user) · \(item.host):\(item.port)")
            Button { model.openTransfers?(item) } label: {
                Text("SFTP").font(.system(size:11,weight:.semibold)).foregroundStyle(colors.link)
                    .frame(width:43,height:24)
                    .background(colors.field,in:RoundedRectangle(cornerRadius:6))
                    .overlay(RoundedRectangle(cornerRadius:6).strokeBorder(colors.link.opacity(0.4)))
                    .contentShape(Rectangle())
            }.fixedSize().help("通过 SFTP 连接 \(item.title)").accessibilityLabel("\(item.title) 文件传输")
        }.buttonStyle(.plain).padding(.horizontal,8)
            .background(selected ? colors.selection : .clear,in:RoundedRectangle(cornerRadius:9))
    }

    private var sidebar: some View {
        VStack(alignment:.leading,spacing:22) {
            HStack(spacing:11) {
                Brand()
                Text("LinkDesk").font(.system(size:20,weight:.bold,design:.rounded))
            }.padding(.leading,5)
            Button {
                model.select(PC())
                focus = "host"
            } label: {
                Label("新建连接",systemImage:"plus").font(.system(size:13,weight:.medium))
                    .frame(maxWidth:.infinity).frame(height:34)
                    .background(colors.field,in:RoundedRectangle(cornerRadius:9))
                    .overlay(RoundedRectangle(cornerRadius:9).strokeBorder(colors.outline.opacity(0.8)))
            }.buttonStyle(.plain).keyboardShortcut("n")
            Button { model.openTransfers?(model.pc) } label: {
                HStack {
                    Label("文件传输",systemImage:"arrow.up.arrow.down")
                    Spacer()
                    Text("SFTP").font(.caption.weight(.medium)).foregroundStyle(colors.detail)
                }.font(.system(size:13,weight:.medium)).padding(.horizontal,10).frame(height:34)
                    .background(colors.selection,in:RoundedRectangle(cornerRadius:9))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(colors.link).help("通过 SFTP 上传和下载文件")
#if LINKDESK_GAME
            Button { model.openGame?(model.pc) } label: {
                HStack {
                    Label("游戏模式",systemImage:"gamecontroller.fill")
                    Spacer()
                    Image(systemName:model.streamingHost == nil ? "arrow.up.right" : "dot.radiowaves.left.and.right")
                        .font(.caption)
                }.font(.system(size:13,weight:.medium)).padding(.horizontal,10).frame(height:34)
                    .background(colors.selection,in:RoundedRectangle(cornerRadius:9))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(colors.link).help("通过 Sunshine 串流桌面或游戏")
#endif
            VStack(alignment:.leading,spacing:12) {
                Text("我的电脑").font(.system(size:12,weight:.medium)).foregroundStyle(colors.detail).padding(.leading,6)
                if model.records.isEmpty {
                    Text("首次连接成功后，电脑会出现在这里。").font(.system(size:12)).foregroundStyle(colors.detail)
                        .lineSpacing(4).fixedSize(horizontal:false,vertical:true).padding(.horizontal,6)
                }
                ScrollView {
                    ForEach(model.records) { item in
                        computerRow(item).contextMenu {
#if LINKDESK_GAME
                            Button("游戏模式…") { model.openGame?(item) }
#endif
                            if let session = model.session(for:item) {
                                Button("断开连接") { session.disconnect() }
                            } else {
                                Button("移除电脑",role:.destructive) { model.remove(item) }
                            }
                        }
                    }
                }
            }
            Spacer(minLength:0)
            Button { help() } label: {
                Label("连接帮助",systemImage:"questionmark.circle").font(.system(size:13))
            }.buttonStyle(.plain).foregroundStyle(colors.link)
        }.padding(.horizontal,18).padding(.vertical,26).frame(width:216)
        .background(Color(nsColor:.controlBackgroundColor).opacity(0.36))
    }
    private func help() {
        let alert = NSAlert()
        alert.messageText = "连接 Windows 电脑"
        alert.informativeText = """
        1. 在 Windows 的“设置 → 系统 → 远程桌面”中开启远程桌面，保持电脑唤醒，并允许当前账户连接。

        2. 在 Mac 输入 Windows 的局域网 IP 或电脑名。默认使用 3389 端口。输入账户名和密码，不能使用 Windows Hello PIN。登录成功后密码会加密保存在 LinkDesk 的本机目录。下次可直接连接，输入新密码并成功登录即可更新。

        3. 点击远程桌面后，⌘ 快捷键会发送为 Windows 的 Ctrl 组合键，包括 ⌘C、⌘V、⌘W 和 ⌘T。可从“窗口”菜单切换全屏，从“会话”菜单发送 Windows 键或 Ctrl + Alt + Delete。

        4. “音频播放”可选择这台 Mac、远程 Windows 电脑或关闭。更改后重新连接生效。

        5. 点击标签栏的“＋”连接另一台电脑，点击标签切换桌面，点击标签上的“×”断开。只有当前桌面同步剪贴板，后台音频按各自设置继续播放。

        电脑刚唤醒时，若端口暂时无法连接，LinkDesk 会在 45 秒内自动重试。可随时取消。

        高速局域网建议选「清晰」和「匹配屏幕像素」。调整窗口后会请求匹配新尺寸。
        标题栏显示最近检测到的图像编码、每秒画面更新次数和实际显示帧率。
        如果画面延迟，先降低分辨率。黑屏时可尝试兼容模式。
        """
        alert.runModal()
    }

    private func field<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment:.leading,spacing:7) {
            Text(title).font(.system(size:12,weight:.medium)).foregroundStyle(colors.detail)
            content().textFieldStyle(.plain).font(.system(size:14))
                .padding(.horizontal,11).frame(maxWidth:.infinity,minHeight:35)
                .background(colors.field,in:RoundedRectangle(cornerRadius:8))
                .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(colors.outline))
        }
    }
    private func prompt(_ value: String) -> Text {
        Text(value).foregroundColor(colors.hint)
    }
    private func input(_ hint: String, text: Binding<String>) -> some View {
        TextField(hint,text:text,prompt:prompt(hint))
    }
    private var credentials: some View {
        VStack(spacing:16) {
            HStack(spacing:14) {
                field("电脑地址") {
                    input("IP 地址或电脑名称",text:$model.pc.host).focused($focus,equals:"host")
                }
                field("端口") { input("3389",text:$model.pc.port) }.frame(width:92)
            }
            HStack(spacing:14) {
                field("用户名") { input("用户名或 域名\\用户名",text:$model.pc.user) }
                field("密码") {
                    let hint = model.hasPassword ? "已保存，留空直接连接" : "Windows 账户密码"
                    SecureField(hint,text:$model.password,prompt:prompt(hint)).focused($focus,equals:"password")
                }
            }
            field("显示名称（可选）") { input("例如，书房电脑",text:$model.pc.alias) }
        }
    }
    private var display: some View {
        VStack(spacing:11) {
            HStack {
                Label("桌面分辨率",systemImage:"rectangle.on.rectangle")
                Spacer()
                Picker("桌面分辨率",selection:$model.pc.resolution) {
                    Text("匹配屏幕像素").tag(PC.matchDisplay)
                    Divider()
                    ForEach(PC.sizes.indices,id:\.self) { i in
                        Text(verbatim: "\(PC.sizes[i].0) × \(PC.sizes[i].1)").tag(i)
                    }
                }.labelsHidden().frame(width:178).tint(colors.link)
                    .help("根据窗口大小和屏幕像素请求分辨率及 Windows 缩放。远端不支持动态调整时等比缩放。")
            }
            HStack {
                Label("画面模式",systemImage:"speedometer")
                Spacer()
                Picker("画面模式",selection:$model.pc.quality) {
                    Text("流畅").tag(0)
                    Text("清晰").tag(1)
                    Text("兼容").tag(2)
                }.pickerStyle(.segmented).labelsHidden().frame(width:220)
            }
            HStack {
                Label("音频播放",systemImage:"speaker.wave.2")
                Spacer()
                Picker("音频播放",selection:$model.pc.audioOutput) {
                    Text("这台 Mac").tag(AudioOutput.mac)
                    Text("远程 Windows").tag(AudioOutput.windows)
                    Text("关闭").tag(AudioOutput.off)
                }.pickerStyle(.segmented).labelsHidden().frame(width:266)
                    .help("选择远程桌面声音的播放位置，重新连接后生效。")
            }
            HStack {
                Label("断开后",systemImage:"moon")
                Button("配置说明") { DisconnectPower.showSetup() }
                    .buttonStyle(.plain).foregroundStyle(colors.link).font(.system(size:12,weight:.medium))
                Spacer()
                Picker("断开后",selection:Binding(get:{ model.pc.disconnectPower },set:{ value in
                    if value == .keep || model.pc.disconnectPower != .keep || DisconnectPower.showSetup(enabling:true) {
                        model.pc.disconnectPower = value
                    }
                })) {
                    ForEach(DisconnectPower.allCases,id:\.self) { Text($0.title).tag($0) }
                }.labelsHidden().frame(width:178).tint(colors.link)
                    .help("按电脑保存。主动断开时请求 Windows 执行，意外掉线不会触发。")
            }
            HStack {
                Toggle("共享文本剪贴板",isOn:$model.pc.clipboard)
                    .help("双向同步纯文本，包括连接时 Mac 剪贴板中的文本。")
                Spacer()
                Toggle("显示桌面壁纸",isOn:$model.pc.showWallpaper)
                    .help("重新连接后生效。Windows 组策略也可能限制壁纸显示。")
                Spacer()
                Toggle("连接后全屏",isOn:$model.pc.fullscreen)
            }.toggleStyle(.switch).controlSize(.small)
        }
    }
    var body: some View {
        HStack(spacing:0) {
            sidebar.disabled(model.busy)
            Divider()
            VStack(alignment:.leading,spacing:13) {
                HStack {
                    Text(saved ? model.pc.title : "连接远程桌面").lineLimit(1).font(.system(size:23,weight:.semibold))
                    Spacer()
                    if model.savedProfile(model.pc) {
                        Button { model.openTransfers?(model.pc) } label: {
                            Label("SFTP",systemImage:"arrow.up.arrow.down")
                        }.disabled(model.busy).help("使用这台电脑的账户和密码传输文件")
                    }
                    Label("RDP",systemImage:"lock.shield").foregroundStyle(colors.detail).font(.system(size:12,weight:.medium))
                }
                credentials.disabled(model.busy)
                Divider()
                display.disabled(model.busy)
                Label(["流畅模式优先降低延迟，连接后可在窗口标题栏查看帧率。",
                       "清晰模式请求 AVC444，优先保留文字和色彩。建议搭配「匹配屏幕像素」。",
                       "兼容模式关闭 H.264 图形管线，适用于黑屏或花屏时排查。"][model.pc.quality],
                      systemImage:"info.circle")
                    .font(.system(size:12)).foregroundStyle(colors.detail).lineLimit(2)
                Spacer(minLength:0)
                if !model.message.isEmpty {
                    Text(model.message).font(.system(size:12)).foregroundStyle(colors.error).lineLimit(2).textSelection(.enabled)
                }
                HStack(spacing:12) {
                    if model.busy {
                        ProgressView().controlSize(.small)
                        if let deadline = model.retryDeadline {
                            TimelineView(.periodic(from:.now,by:1)) { tick in
                                let seconds = max(0,Int(ceil(deadline.timeIntervalSince(tick.date))))
                                Text("等待远程桌面就绪，自动重试中（剩余 \(seconds) 秒）")
                                    .monospacedDigit().foregroundStyle(colors.detail)
                            }
                        } else {
                            Text("正在连接…").foregroundStyle(colors.detail)
                        }
                    } else {
                        if model.hasPassword {
                            Label(model.password.isEmpty ? "密码已保存" : "登录成功后更新密码",systemImage:"lock.fill")
                                .font(.system(size:12)).foregroundStyle(colors.detail)
                            Button("忘记密码") { model.forgetPassword() }.buttonStyle(.plain).foregroundStyle(colors.link).font(.system(size:12,weight:.medium))
                        } else {
                            Label("登录成功后自动保存密码",systemImage:"lock").font(.system(size:12)).foregroundStyle(colors.detail)
                        }
                    }
                    Spacer()
                    if !model.busy {
                        Button("保存设置") { model.save() }.disabled(!model.pc.valid || model.records.contains(model.pc))
                            .buttonStyle(ConnectionButtonStyle(colors:colors))
                    }
                    Button { model.connect() } label:{
                        Text(model.busy ? "取消连接" : (model.existing == nil ? "连接" : "返回桌面")).frame(minWidth:76)
                    }.keyboardShortcut(.defaultAction).buttonStyle(ConnectionButtonStyle(colors:colors,prominent:true))
                        .disabled(!model.busy && !model.canConnect)
                }
            }.padding(.horizontal,34).padding(.vertical,28).frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(Color(nsColor:.controlBackgroundColor))
        }.frame(minWidth:758,minHeight:608).tint(colors.accent)
        .onAppear { focus = saved ? "password" : "host" }
    }
}
