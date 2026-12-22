import AppKit
import SwiftUI

final class App: NSObject, NSApplicationDelegate {
    let connections = Connections()
    lazy var workspace = Workspace(connections)
    func applicationDidFinishLaunching(_ note: Notification) {
        menus()
        workspace.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender:NSApplication) -> NSApplication.TerminateReply {
        guard workspace.window.isVisible, workspace.needsPowerChoice else { return .terminateNow }
        guard !connections.disconnectingAll else { return .terminateCancel }
        switch workspace.confirmPower() {
        case .alertSecondButtonReturn:
            connections.disconnectAll { sender.reply(toApplicationShouldTerminate:true) }
            return .terminateLater
        case .alertThirdButtonReturn: return .terminateNow
        default: return .terminateCancel
        }
    }
    func applicationWillTerminate(_ notification:Notification) { connections.stopAll() }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool) -> Bool {
        workspace.window.makeKeyAndOrderFront(nil)
        return true
    }
    private func menus() {
        let bar = NSMenu()
        NSApp.mainMenu = bar
        func section(_ title:String) -> NSMenu {
            let item = NSMenuItem()
            bar.addItem(item)
            let menu = NSMenu(title:title)
            item.submenu = menu
            return menu
        }
        let app = section("LinkDesk")
        app.addItem(withTitle:"关于 LinkDesk",action:#selector(NSApplication.orderFrontStandardAboutPanel(_:)),keyEquivalent:"")
        app.addItem(.separator())
        app.addItem(withTitle:"隐藏 LinkDesk",action:#selector(NSApplication.hide(_:)),keyEquivalent:"h")
        app.addItem(withTitle:"退出 LinkDesk",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let edit = section("编辑")
        for (title, action, shortcut) in [("撤销","undo:","z"),("剪切","cut:","x"),("复制","copy:","c"),
                                          ("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle:title,action:Selector(action),keyEquivalent:shortcut)
        }
        let session = section("会话")
        for (i,title) in ["发送 Windows 键","发送 Ctrl + Alt + Delete","发送 Alt + Tab","发送 Win + D"].enumerated() {
            let item = session.addItem(withTitle:title,action:#selector(sendKeys(_:)),keyEquivalent:"")
            item.target = self
            item.tag = i
        }
        session.addItem(.separator())
        session.addItem(withTitle:"文件传输…",action:#selector(openTransfers),keyEquivalent:"").target = self
        session.addItem(withTitle:"配置断开后的电源操作",action:#selector(powerSetup),keyEquivalent:"").target = self
        let disconnect = session.addItem(withTitle:"断开连接",action:#selector(disconnect(_:)),keyEquivalent:"")
        disconnect.target = self
        let window = section("窗口")
        window.addItem(withTitle:"连接另一台电脑",action:#selector(newTab),keyEquivalent:"t").target = self
        window.addItem(withTitle:"关闭当前标签页",action:#selector(closeTab),keyEquivalent:"w").target = self
        window.addItem(.separator())
        for (name,key,step) in [("上一个标签页","[",-1),("下一个标签页","]",1)] {
            let item = window.addItem(withTitle:name,action:#selector(cycle(_:)),keyEquivalent:key)
            item.keyEquivalentModifierMask = [.command,.shift]
            item.target = self
            item.tag = step
        }
        for i in 1...9 {
            let item = window.addItem(withTitle:"切换到第 \(i) 台电脑",action:#selector(choose(_:)),keyEquivalent:String(i))
            item.target = self
            item.tag = i-1
        }
        window.addItem(.separator())
        window.addItem(withTitle:"最小化",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        window.addItem(withTitle:"切换全屏",action:#selector(NSWindow.toggleFullScreen(_:)),keyEquivalent:"f").keyEquivalentModifierMask = [.command,.control]
    }
    @objc func newTab() { connections.addTab() }
    @objc func closeTab() { workspace.closeCurrent() }
    @objc func cycle(_ sender:NSMenuItem) { connections.cycle(sender.tag) }
    @objc func choose(_ sender:NSMenuItem) {
        if connections.sessions.indices.contains(sender.tag) { connections.show(connections.sessions[sender.tag]) }
    }
    @objc func sendKeys(_ sender:NSMenuItem) {
        let shortcuts: [[Int32]] = [[0x15b],[0x1d,0x38,0x153],[0x38,0xf],[0x15b,0x20]]
        connections.active?.desktop?.chord(shortcuts[sender.tag])
    }
    @MainActor @objc func openTransfers() { workspace.openTransfers(connections.active?.pc ?? connections.pc) }
    @objc func powerSetup() { DisconnectPower.showSetup() }
    @objc func disconnect(_ sender:NSMenuItem) { connections.active?.disconnect() }
}

let app = NSApplication.shared
let delegate = App()
app.setActivationPolicy(.regular)
app.delegate = delegate
app.run()
