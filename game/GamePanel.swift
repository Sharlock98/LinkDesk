import SwiftUI

struct GamePanel: View {
    @ObservedObject var game: GameMode
    @ObservedObject var connections: Connections
    @Environment(\.colorScheme) private var scheme
    private var tint: Color { scheme == .dark ? Color(red:0.52,green:0.75,blue:1) : Color(red:0.10,green:0.31,blue:0.79) }

    private var heading: some View {
        HStack(spacing:13) {
            Image(systemName:"gamecontroller.fill").font(.system(size:23))
                .foregroundStyle(.white).frame(width:47,height:47)
                .background(LinearGradient(colors:[Color(red:0.25,green:0.53,blue:1),Color(red:0.24,green:0.21,blue:0.75)],
                                           startPoint:.topLeading,endPoint:.bottomTrailing),
                            in:RoundedRectangle(cornerRadius:14))
            VStack(alignment:.leading,spacing:3) {
                Text("游戏模式").font(.system(size:22,weight:.semibold))
                Text("Sunshine 串流  ·  使用独立配对，不共享 Windows 密码").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button { game.showingHelp.toggle() } label: { Label("主机设置",systemImage:"questionmark.circle") }
                .buttonStyle(.plain).foregroundStyle(tint)
                .popover(isPresented:$game.showingHelp,arrowEdge:.bottom) {
                    VStack(alignment:.leading,spacing:12) {
                        Text("准备 Windows 游戏主机").font(.headline)
                        Text("1. 在可信局域网内安装 Sunshine，确认本机显示器可用。")
                        Text("2. 在 Windows 上打开 https://localhost:47990，完成管理员设置。")
                        Text("3. 在 LinkDesk 选择主机并配对。在 Sunshine 的 PIN 页面输入此处显示的配对码。")
                        Text("4. 断开同一主机的 RDP，确认 Windows 本机桌面已解锁。选择 Desktop 继续游戏。本机屏幕也会显示游戏画面。")
                        Link("Sunshine 官方安装指南",destination:URL(string:"https://docs.lizardbyte.dev/projects/sunshine/latest/md_docs_2getting__started.html")!)
                        Divider()
                        Text("游戏中的快捷键").font(.headline)
                        Text("按住 ⌘ 显示快捷键，松开收起。拖动提示条可调整位置，双击回到底部。")
                        Grid(alignment:.leading,horizontalSpacing:22,verticalSpacing:6) {
                            GridRow { Text("⇧⌘M"); Text("锁定鼠标或切回桌面指针") }
                            GridRow { Text("⇧⌘I"); Text("显示或隐藏性能统计") }
                            GridRow { Text("⇧⌘B"); Text("切换平滑缓冲和低延迟") }
                            GridRow { Text("⇧⌘L"); Text("降低码率并重新连接") }
                            GridRow { Text("⌘W"); Text("断开串流，保留主机应用") }
                        }.font(.callout)
                    }.frame(width:320,alignment:.leading).padding(19).textSelection(.enabled)
                }
        }
    }

    private var target: some View {
        VStack(spacing:12) {
            HStack(alignment:.bottom,spacing:12) {
                VStack(alignment:.leading,spacing:6) {
                    HStack {
                        Text("游戏主机")
                        Spacer()
                        if !connections.records.isEmpty {
                            Menu("已存电脑") {
                                ForEach(connections.records) { pc in
                                    Button(pc.title) { game.select(pc.host) }
                                }
                            }.menuStyle(.borderlessButton).fixedSize().foregroundStyle(tint)
                        }
                    }.font(.callout)
                    TextField("IP 地址或主机名",text:$game.address).accessibilityLabel("游戏主机地址")
                }
                VStack(alignment:.leading,spacing:6) {
                    Text("HTTP 端口").font(.callout)
                    TextField("47989",text:$game.port).accessibilityLabel("Sunshine HTTP 端口")
                }.frame(width:100).help("Sunshine 的默认端口为 47989，与管理页和 RDP 端口不同。")
                if game.paired {
                    Button { game.check() } label: { Label("刷新",systemImage:"arrow.clockwise") }
                    .disabled(game.host == nil).help("重新读取 Sunshine 应用列表")
                    Menu {
                        Button("移除本机配对…",role:.destructive) { game.forget() }
                    } label: { Image(systemName:"ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("管理配对")
                }
            }.controlSize(.large)
            HStack {
                Label("启动应用",systemImage:"rectangle.on.rectangle")
                Spacer()
                if game.apps.isEmpty {
                    Text(game.paired ? "连接后读取应用列表" : "配对后可选择桌面或游戏").foregroundStyle(.secondary)
                } else {
                    if game.hostInfo?.current != nil { Text("正在运行").font(.callout).foregroundStyle(.secondary) }
                    Picker("启动应用",selection:$game.profile.appID) {
                        ForEach(game.apps) { app in Text(app.name).tag(Optional(app.id)) }
                    }.labelsHidden().frame(width:218).disabled(game.hostInfo?.current != nil)
                }
            }.frame(height:26)
        }.disabled(game.busy)
    }

    private var quality: some View {
        VStack(spacing:16) {
            HStack(spacing:10) {
                ForEach(GameProfile.presets.indices,id:\.self) { index in
                    let option = GameProfile.presets[index]
                    let selected = game.profile.preset == index
                    Button { game.profile.usePreset(index) } label: {
                        VStack(alignment:.leading,spacing:7) {
                            HStack {
                                Text(option.0).font(.system(size:14,weight:.semibold))
                                Spacer()
                                Image(systemName:selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? tint : .secondary)
                            }
                            Text(verbatim:"\(option.1.rawValue)p · \(option.2) FPS · \(option.3) Mbps")
                                .font(.system(size:12)).foregroundStyle(selected ? tint : .secondary)
                                .lineLimit(1).minimumScaleFactor(0.88)
                        }.padding(.horizontal,13).frame(maxWidth:.infinity,minHeight:66)
                            .background(selected ? tint.opacity(0.10) : Color.primary.opacity(0.035),
                                        in:RoundedRectangle(cornerRadius:11))
                            .overlay(RoundedRectangle(cornerRadius:11)
                                .strokeBorder(selected ? tint : Color.secondary.opacity(0.25),lineWidth:selected ? 1.5 : 1))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            HStack(spacing:20) {
                Picker("分辨率",selection:$game.profile.size) {
                    ForEach(GameProfile.Size.allCases,id:\.self) { Text($0.title).tag($0) }
                }
                Picker("帧率",selection:$game.profile.fps) {
                    ForEach(GameProfile.rates,id:\.self) { rate in Text("\(rate) FPS").tag(rate) }
                }
                Picker("编码",selection:$game.profile.codec) {
                    ForEach(GameProfile.Codec.allCases,id:\.self) { Text($0.rawValue).tag($0) }
                }.help("自动优先使用双方支持的 HEVC，否则使用 H.264。")
            }
            HStack(spacing:14) {
                Text("目标码率")
                Slider(value:Binding(get:{ Double(game.profile.mbps) },set:{ game.profile.mbps = Int($0.rounded()) }),
                       in:5...150).accessibilityLabel("串流码率，兆比特每秒")
                Stepper(value:$game.profile.mbps,in:5...150) {
                    Text("\(game.profile.mbps) Mbps").monospacedDigit().frame(width:76,alignment:.trailing)
                }.fixedSize()
            }
            HStack {
                Toggle("全屏",isOn:$game.profile.fullscreen)
                Spacer()
                Toggle("Mac 播放声音",isOn:$game.profile.sound)
                Spacer()
                Toggle("相对鼠标",isOn:$game.profile.relativeMouse).help("点按游戏画面锁定指针，按 ⇧⌘M 释放。")
                Spacer()
                Toggle("平滑缓冲",isOn:$game.profile.smoothing).help("抖动反复出现时按需缓冲，最多增加 80 毫秒等待。⇧⌘B 切换。")
                Spacer()
                Toggle("性能统计",isOn:$game.profile.stats).help("串流时按 ⇧⌘I 切换。")
            }.toggleStyle(.switch).controlSize(.small)
            HStack(spacing:8) {
                Image(systemName:"info.circle")
                Text(game.profile.fps > 60 ? "高帧率需要游戏和两端显示器支持。帧率不稳时建议先试 60 FPS。" :
                    (game.profile.smoothing ? "按网络抖动增加 0–80 ms 缓冲。⇧⌘B 切回低延迟，⇧⌘L 降码率重连。" :
                    "优先响应操作。⇧⌘B 开启平滑缓冲，⇧⌘L 降码率重连。"))
                    .fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:0)
            }.font(.callout).foregroundStyle(.secondary)
        }.disabled(game.busy)
    }

    private var pairing: some View {
        VStack(spacing:14) {
            Text("在 Windows 上确认本次配对").font(.headline)
            Text(game.pin).font(.system(size:46,weight:.semibold,design:.rounded)).monospacedDigit()
                .tracking(10).padding(.leading,10).foregroundStyle(tint)
            Text("请在主机打开 https://localhost:47990，进入「PIN」页面，\n选择 LinkDesk 并输入上面的四位数。")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).lineSpacing(3)
        }.frame(maxWidth:.infinity,minHeight:185)
            .background(tint.opacity(0.06),in:RoundedRectangle(cornerRadius:14))
    }

    @ViewBuilder private var status: some View {
        if !game.error.isEmpty {
            Label(game.error,systemImage:"exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
        } else if game.busy {
            HStack(spacing:8) { ProgressView().controlSize(.small); Text(game.status) }
        } else if game.rdp != nil {
            VStack(alignment:.leading,spacing:3) {
                Text("这台主机的远程桌面仍在使用，串流前请切回本机桌面。")
                Button("仅断开远程桌面…") { game.endRDP() }.buttonStyle(.link)
            }
        } else if !game.status.isEmpty {
            Label(game.status,systemImage:"checkmark.circle.fill").foregroundStyle(tint)
        } else {
            Label("先在 Windows 上启动 Sunshine，保持本机桌面已解锁。",systemImage:"info.circle")
                .foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:17) {
            heading
            target
            Divider()
            if game.pin.isEmpty { quality } else { pairing }
            Spacer(minLength:0)
            Divider()
            HStack(spacing:12) {
                status.font(.callout).lineLimit(3)
                Spacer(minLength:4)
                if game.busy {
                    Button("取消") { game.stop() }.disabled(game.phase == .stopping)
                } else if game.apps.isEmpty {
                    Button(game.paired ? "连接主机" : "开始配对") { game.check() }
                        .keyboardShortcut(.defaultAction).disabled(game.host == nil)
                } else {
                    Button(game.hostInfo?.current == nil ? "开始串流" : "继续串流") { game.start() }
                        .keyboardShortcut(.defaultAction).disabled(!game.canStart)
                }
            }.controlSize(.large).frame(minHeight:42)
        }.padding(.horizontal,28).padding(.vertical,22)
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(Color(nsColor:.windowBackgroundColor))
    }
}
