# LinkDesk 游戏模式

[返回首页](../README.md) · [源码构建](build.md#游戏版构建与测试) · [远程桌面手册](guide.md)

游戏版 LinkDesk 内置 [Moonlight 串流核心](https://github.com/moonlight-stream/moonlight-common-c)。Windows 运行 [Sunshine](https://github.com/SunshineStream/Sunshine/releases)，Mac 直接在 LinkDesk 内接收画面、声音和输入。游戏仍在自己的电脑上运行。建议两端位于同一可信局域网。

## 第一次使用

1. 在 Windows 按 [Sunshine 安装说明](https://docs.lizardbyte.dev/projects/sunshine/latest/md_docs_2getting__started.html)完成设置。登录本机桌面，确认有可用显示器。打开主机上的 [Sunshine 管理页](https://localhost:47990)，设置独立的管理员账户，保留 Desktop 应用。
2. 建议在 [Sunshine 配置](https://docs.lizardbyte.dev/projects/sunshine/latest/md_docs_2configuration.html)中将局域网加密设为强制，管理页访问范围设为本机，关闭 UPnP，把防火墙放行范围限制在可信网络。此版 LinkDesk 要求 Sunshine 支持加密的 RTSP 会话。管理页的端口和串流服务端口不同。
3. 在 Mac 上选中已保存的电脑，点左侧「游戏模式」，或按 **⌘G**。也可以右键点一台电脑，选「游戏模式…」。可直接填主机名或 IPv4，Sunshine 默认 HTTP 端口为 `47989`。游戏模式不使用 RDP 密码。
4. 点「开始配对」，在 Windows 的 Sunshine 管理页进入 PIN 页面，确认本次请求并输入 Mac 上显示的四位数。配对完成后，LinkDesk 会读取应用列表。以后打开已配对的设备会自动检查连接。
5. 若正在用 RDP，请先保存工作，再断开同一台主机的 RDP，确认 Windows 本机桌面已解锁。按地址匹配时 LinkDesk 会提示冲突。使用不同 IP 或主机别名时请自行核对同一台机器。[了解 RDP 与串流的兼容性](https://github.com/moonlight-stream/moonlight-docs/wiki/Troubleshooting#known-compatibility-issues)
6. 选择 **Desktop**，点「开始串流」或「继续串流」。可在 Windows 桌面中切到已运行的游戏。若 Sunshine 已有正在运行的应用，将继续该应用。更换应用前请在主机上自行结束原应用。

**隐私提示**　串流共享 Windows 本机画面，主机旁的人也能看到并操作。结束串流后 Windows 可能继续保持解锁。离开前请根据需要主动锁屏。LinkDesk 不自动切换 Windows 登录会话，不替你解锁屏幕。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/game-dark.png">
  <img src="images/game-light.png" alt="游戏模式设置面板，可选择主机、应用、画质、编码、声音、相对鼠标、平滑缓冲和性能统计。">
</picture>

## 先选哪一档

| 预设 | 请求分辨率 | 目标帧率 | 目标码率 | 适合 |
| --- | --- | --- | --- | --- |
| 流畅 | 1920 × 1080 | 60 FPS | 20 Mbps | 无线信号弱或带宽有限 |
| 清晰 | 2560 × 1440 | 60 FPS | 35 Mbps | 画面细节丰富的游戏，默认起点 |
| 高帧率 | 1920 × 1080 | 120 FPS | 45 Mbps | 游戏、显示器和网络均支持高帧率时 |

支持手动选择 720p 至 2160p、30 / 60 / 90 / 120 FPS 和 5–150 Mbps。自动编码优先使用双方支持的 HEVC，否则选择 H.264。视频为 SDR 8 位 4:2:0，Mac 通过 VideoToolbox 硬件解码、Metal 显示。音频采用 48 kHz 双声道 Opus。每台主机的设置分别保存。

分辨率与帧率是串流请求值，游戏本身、显示器和主机采集都可能限制实际细节和帧数。目标码率包含传输冗余，静止或变化很小的画面通常只占部分带宽。

## 游戏中的操作

| 快捷键 | 操作 |
| --- | --- |
| ⇧⌘M | 锁定或释放鼠标。在相对鼠标模式下，首次点按只锁定指针，适合转动视角。释放后可用桌面指针。 |
| ⇧⌘I | 显示或隐藏性能统计。 |
| ⇧⌘B | 在平滑缓冲与低延迟之间切换，立即生效。 |
| ⇧⌘L | 将目标码率降低约四分之一，最低 5 Mbps，并短暂断开后续连。 |
| ⌃⌘F | 在窗口和全屏之间切换。 |
| ⌘W | 断开串流，返回设置面板。不会请求结束主机游戏，也不会执行 RDP 的睡眠或关机动作。 |

手柄可以直连 Windows。也可将受 macOS GameController 支持的手柄接到 Mac，LinkDesk 在游戏窗口有焦点时转发一只扩展手柄。Windows 端需要 Sunshine 支持的虚拟手柄驱动。LinkDesk 不代装驱动。建议只使用一种连接方式，避免游戏识别出两个手柄。游戏窗口失去焦点时释放按键与鼠标，手柄输入归零。

## 如何判断卡在哪里

- **接收、解码、提交、显示** 分别记录视频帧到达、硬解输出、交给 Metal，以及系统[确认实际显示](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime)的次数。统计窗口约一秒，跨窗口到达的回调会让短时数据略有差异。这些值无法测出游戏引擎内部 FPS。
- **解码** 为 VideoToolbox 的平均处理时间。**到屏** 从解码完成算到系统确认显示，包含平滑缓冲和显示等待。**RTT** 是网络往返估计，旁边的 ± 值反映波动。上述数据均不能直接代表手柄到画面的总延迟。
- **缺帧** 按接收的视频帧序号间隙计算。网络纠错可能已恢复部分包，因此缺帧率和原始网络丢包率不同。**最长收帧间隔** 可以揭示零缺帧时的周期性停顿。长时间静止的画面也可能有较大的间隔。
- **平滑缓冲** 根据连续帧的主机时间戳估计到达波动。抖动反复出现时，按需增加最多 80 毫秒的等待，网络恢复后逐渐缩小。低延迟模式只保留最新待显示的帧。声音有单独的短缓冲。极端抖动仍会造成停顿。
- **Wi-Fi 音频**　通过同一无线子网的 IPv4 地址连接时，LinkDesk 请求主机对音视频使用相同的默认网络优先级，减少部分路由器单独延迟声音的情况。使用主机名或其他网络路径时沿用串流核心的自动策略。客户端直接解码 Opus，在音频成批到达时只播放近期的声音。这些策略仅在本次串流生效，不更改路由器或系统设置。
- **断开后的均值** 跳过最初两次采样和窗口被遮挡的时段。累计有效时间达到三秒后在面板底部显示。统计只保留在本次窗口内，不保存游戏画面。

若接收接近 60 FPS 但反复出现约 100 毫秒的收帧间隔，先试平滑缓冲。若对按键响应更敏感，按 ⇧⌘B 关闭它。若缺帧持续增加，按 ⇧⌘L 降码率，必要时换成 1080p。若只有开启屏幕录制、共享或检查窗口时显示帧率明显降低，停止这些操作后再比较。[Moonlight 的无线卡顿与指标说明](https://github.com/moonlight-stream/moonlight-docs/wiki/Frequently-Asked-Questions)

### Wi-Fi 抖动实测

一次局域网测试中，Mac 连接 5 GHz Wi-Fi，Windows 主机接网线，约每 524 毫秒出现一次延迟尖峰。保持设备和路由器不变，在三个阶段各向主机发送 1,000 次 ping。P95 表示 95% 的回包往返时间不超过该值。

| Mac 上的苹果无线直连（AWDL）状态 | 往返延迟 P95 | 超过 25 毫秒的回包 |
| --- | ---: | ---: |
| 暂停前 | 69.5 毫秒 | 137 |
| 暂停期间 | 3.9 毫秒 | 0 |
| 恢复并稳定后 | 66.7 毫秒 | 132 |

这次抖动与 AWDL 活动高度相关，可能与 [Mac 在不同无线信道间切换](https://support.apple.com/zh-cn/guide/deployment/dep9151c4ace/web)有关。仅凭这种卡顿还不能判断路由器或网卡有故障。LinkDesk 不会关闭 AWDL。按 ⇧⌘B 开启平滑缓冲，可让成批到达的帧按节奏显示，代价是增加少量操作延迟。

## 配对和故障处理

- **黑屏或无法开始**　确认 Windows 已唤醒，显示器工作，游戏在本机桌面上，Sunshine 能初始化硬件编码器。检查防火墙是否允许局域网串流。若无法硬解 HEVC，试试 H.264。
- **手柄掉线**　先确认手柄与所选设备的连接。切换桌面后部分游戏可能要求重新连接原手柄，按游戏内提示处理。
- **证书变化**　请先核实主机身份。确认重装或更换后，通过「… → 移除本机配对」重新配对。要撤销访问权，还需在 Sunshine 管理页移除授权设备。
- **本机数据**　独立配对凭据保存在 `~/Library/Application Support/LinkDesk/GameMode/Passwords/`。加密记录和本机密钥同存于当前用户的私有目录。能同时读取二者的人仍可恢复凭据，请勿上传该目录。游戏模式不共享剪贴板。
- **睡眠**　串流期间 LinkDesk 请求 Mac 避免空闲睡眠。主机保活由 Sunshine 和 Windows 管理。明确的睡眠命令或系统策略仍可能中断串流。
