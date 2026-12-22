import AppKit
import SwiftUI

private struct DesktopTab: View {
    @ObservedObject var model: Connections
    let session: Session

    var body: some View {
        let selected = model.active === session
        let pc = session.pc
        HStack(spacing:0) {
            Button { model.show(session) } label: {
                HStack(spacing:8) {
                    Image(systemName:"desktopcomputer")
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                    Text(pc.title).fontWeight(selected ? .semibold : .regular)
                        .lineLimit(1).truncationMode(.middle)
                }.padding(.leading,12).padding(.trailing,8)
                    .frame(minWidth:100,maxWidth:200,minHeight:30,alignment:.leading)
                    .contentShape(Rectangle())
            }.help("\(pc.user) · \(pc.host):\(pc.port)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            Button { session.disconnect() } label: {
                Image(systemName:"xmark").font(.system(size:10,weight:.semibold))
                    .frame(width:24,height:30).contentShape(Rectangle())
            }.foregroundStyle(selected ? .primary : .secondary)
                .help("断开 \(pc.title) · \(pc.disconnectPower.title)").accessibilityLabel("断开 \(pc.title)")
        }.padding(.trailing,3)
            .background(selected ? Color.accentColor.opacity(0.15) :
                            Color.primary.opacity(0.055),in:RoundedRectangle(cornerRadius:8))
    }
}

private struct TabStrip: View {
    @ObservedObject var model: Connections
    var body: some View {
        HStack(spacing:10) {
            Button { model.show(nil) } label: {
                HStack(spacing:6) {
                    Image(systemName:"square.grid.2x2")
                    Text("我的电脑")
                    if model.busy {
                        ProgressView().controlSize(.mini)
                    } else if !model.message.isEmpty {
                        Image(systemName:"exclamationmark.circle.fill").foregroundStyle(.orange)
                    }
                }.padding(.horizontal,10).frame(height:30).contentShape(Rectangle())
                    .background(Color.accentColor.opacity(model.active == nil ? 0.15 : 0),
                                in:RoundedRectangle(cornerRadius:8))
            }.fixedSize()
            Divider().frame(height:20)
            ScrollViewReader { proxy in
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:6) {
                        ForEach(model.sessions) { s in
                            DesktopTab(model:model,session:s).id(s.id)
                        }
                    }
                }.onChange(of:model.active?.id) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            if let active = model.active {
                Button { model.openTransfers?(active.pc) } label: {
                    Label("文件传输",systemImage:"arrow.up.arrow.down")
                        .padding(.horizontal,10).frame(height:30)
                        .background(Color.primary.opacity(0.06),in:RoundedRectangle(cornerRadius:8))
                }.fixedSize().help("通过 SFTP 上传和下载文件")
            }
            Button { model.addTab() } label: {
                Image(systemName:"plus").font(.system(size:14,weight:.medium))
                    .frame(width:30,height:30)
                    .background(Color.primary.opacity(0.06),in:RoundedRectangle(cornerRadius:8))
                    .contentShape(Rectangle())
            }.help("连接另一台电脑").accessibilityLabel("连接另一台电脑")
        }.buttonStyle(.plain).font(.system(size:13))
            .padding(.horizontal,12).frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(.bar).overlay(alignment:.bottom) { Divider() }
    }
}

// One window owns the tab strip. Only the selected Metal view is attached to it.
final class Workspace: NSObject, NSWindowDelegate {
    let model: Connections
    let window: NSWindow
#if LINKDESK_GAME
    @MainActor lazy var game = GameMode(model)
#endif
    private var transfers: [NSWindow:Transfers] = [:]
    private let root = NSView()
    private let home: NSView
    private let tabs: NSView
    private var content: NSView?
    private var originalFrame: NSRect?
    private var switchingFullscreen = false
    private var autoFullscreen = false
    private let tabHeight = DisplayRequest.tabHeight

    init(_ model: Connections) {
        self.model = model
        let form = NSHostingView(rootView:Home(model:model).frame(maxWidth:940,maxHeight:720)
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(Color(nsColor:.windowBackgroundColor)))
        form.sizingOptions = []
        home = form
        let strip = NSHostingView(rootView:TabStrip(model:model))
        strip.sizingOptions = []
        tabs = strip
        window = NSWindow(contentRect:NSRect(x:0,y:0,width:778,height:622),
                          styleMask:[.titled,.closable,.miniaturizable,.resizable],
                          backing:.buffered,defer:false)
        super.init()
        window.title = "LinkDesk"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenPrimary]
        window.acceptsMouseMovedEvents = true
        window.contentView = root
        window.delegate = self
        window.titlebarAppearsTransparent = true
        tabs.autoresizingMask = [.width,.minYMargin]
        root.addSubview(tabs)
        model.openTransfers = { [weak self] pc in self?.openTransfers(pc) }
#if LINKDESK_GAME
        model.openGame = { [weak self] pc in self?.game.open(pc) }
#endif
        model.selectionChanged = { [weak self] in self?.refresh() }
        refresh()
        window.center()
    }

    private func refresh() {
        let hasTabs = !model.sessions.isEmpty
        let barHeight = hasTabs ? tabHeight : 0
        let full = window.styleMask.contains(.fullScreen)
        let next: NSView = model.active?.desktop ?? home
        if next !== content {
            window.makeFirstResponder(nil)
            content?.removeFromSuperview()
            content = next
        }
        window.titleVisibility = hasTabs ? .visible : .hidden
        window.contentMinSize = NSSize(width:758,height:608 + barHeight)
        if hasTabs, originalFrame == nil, let s = model.active {
            originalFrame = window.frame
            if !full && !switchingFullscreen {
                let (w,h) = (s.display.width,s.display.height)
                let area = window.screen?.visibleFrame.size ?? CGSize(width:1360,height:850)
                let scale = s.pc.resolution == PC.matchDisplay && !s.pc.fullscreen
                    ? 1/(window.screen?.backingScaleFactor ?? 1)
                    : min(1,area.width*0.92/CGFloat(w),(area.height-72-barHeight)/CGFloat(h))
                window.setContentSize(NSSize(width:max(758,CGFloat(w)*scale),
                                             height:max(608,CGFloat(h)*scale)+barHeight))
                window.center()
            }
        }
        tabs.isHidden = !hasTabs
        tabs.frame = NSRect(x:0,y:root.bounds.height-barHeight,width:root.bounds.width,height:barHeight)
        next.autoresizingMask = [.width,.height]
        next.frame = NSRect(x:0,y:0,width:root.bounds.width,height:root.bounds.height-barHeight)
        if next.superview == nil { root.addSubview(next) }
        if let session = model.active, let desktop = session.desktop {
            window.title = session.pc.title
            window.makeFirstResponder(desktop)
            desktop.redisplay()
            if session.pc.fullscreen && !full && !switchingFullscreen && !session.didShow {
                autoFullscreen = true
                window.toggleFullScreen(nil)
            }
            session.didShow = true
        } else {
            window.title = "LinkDesk"
        }
        restoreHomeFrame()
    }

    private func restoreHomeFrame() {
        guard model.sessions.isEmpty, !switchingFullscreen, let frame = originalFrame else { return }
        if window.styleMask.contains(.fullScreen) {
            if autoFullscreen { window.toggleFullScreen(nil) }
            return
        }
        originalFrame = nil
        window.setFrame(frame,display:true)
    }

    @MainActor func openTransfers(_ target: PC) {
        let files = Transfers(target,connections:model)
        let panel = NSWindow(contentRect:NSRect(x:0,y:0,width:1160,height:720),
                             styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],
                             backing:.buffered,defer:false)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.title = "文件传输 · SFTP"
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.tabbingMode = .disallowed
        panel.collectionBehavior = [.fullScreenAuxiliary]
        let content = NSHostingView(rootView:TransferView(model:files))
        content.sizingOptions = []
        panel.contentView = content
        panel.contentMinSize = NSSize(width:880,height:500)
        transfers[panel] = files
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    func closeCurrent() {
        if let key = NSApp.keyWindow, key !== window { key.performClose(nil); return }
        if let active = model.active { active.disconnect() }
        else if let pending = model.pending { pending.stop() }
        else if let last = model.sessions.last { model.show(last) }
        else { window.performClose(nil) }
    }

    var needsPowerChoice: Bool { model.sessions.contains { $0.pc.disconnectPower != .keep } }

    func confirmPower() -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = "按各台电脑的电源设置断开？"
        alert.informativeText = model.sessions.map { "\($0.pc.title) · \($0.pc.disconnectPower.title)" }
            .joined(separator:"\n")
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"按设置断开")
        alert.addButton(withTitle:"仅断开连接")
        return alert.runModal()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender !== window { return true }
        guard !model.disconnectingAll else { return false }
        if needsPowerChoice {
            switch confirmPower() {
            case .alertSecondButtonReturn:
                model.disconnectAll { [weak sender] in sender?.close() }
                return false
            case .alertThirdButtonReturn: return true
            default: return false
            }
        }
        guard model.sessions.count > 1 else { return true }
        let alert = NSAlert()
        alert.messageText = "断开全部 \(model.sessions.count) 台电脑？"
        alert.informativeText = "关闭窗口会断开所有会话。要单独断开一台电脑，请点击标签上的 ×。"
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"全部断开")
        return alert.runModal() == .alertSecondButtonReturn
    }
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === window { model.stopAll() }
        else {
            transfers.removeValue(forKey:closing)?.disconnect()
            if transfers.isEmpty { model.transferFocused = false }
        }
    }
    func windowDidBecomeKey(_ notification: Notification) {
        guard let key = notification.object as? NSWindow else { return }
        model.transferFocused = transfers[key] != nil
    }
    func windowDidResignKey(_ notification: Notification) { model.active?.desktop?.releaseAll() }
    func windowDidDeminiaturize(_ notification: Notification) { model.active?.desktop?.redisplay() }
    func windowWillEnterFullScreen(_ notification: Notification) {
        if notification.object as? NSWindow === window { switchingFullscreen = true }
    }
    func windowWillExitFullScreen(_ notification: Notification) {
        if notification.object as? NSWindow === window { switchingFullscreen = true }
    }
    func windowDidEnterFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        switchingFullscreen = false
        model.active?.desktop?.redisplay()
        restoreHomeFrame()
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        switchingFullscreen = false
        autoFullscreen = false
        model.active?.desktop?.redisplay()
        restoreHomeFrame()
    }
}
