# 构建与测试

[返回首页](../README.md) · [使用手册](guide.md) · [下载编译好的应用](https://github.com/Sharlock98/LinkDesk/releases/latest)

## 从源码构建

LinkDesk 用 SwiftUI 管理连接，AppKit 处理输入，Metal 显示桌面。FreeRDP 3.35.0 负责 RDP、NLA 身份验证、图形和剪贴板通道，libssh 负责 SFTP。

开发环境为 Apple 芯片 Mac、macOS 27.3 和 Command Line Tools。应用采用本机临时签名，未做 Apple 公证。未验证其他机器或更低系统版本。

安装好 Command Line Tools 和 Homebrew 后，在终端执行以下命令。已有源码时可直接进入项目根目录，从安装依赖开始。

```sh
git clone https://github.com/Sharlock98/LinkDesk.git
cd LinkDesk
brew install libssh openssl@3 cmake ninja
./build.sh
```

首次构建会下载并校验指定版本的 FreeRDP 源码。生成的应用、压缩包位于 `dist/`，临时构建目录为 `.build/`。修改引擎选项后先运行 `./engine.sh` 再重新构建。应用内含 FreeRDP、OpenSSL 和 libssh 的许可证。

如果需要沿用旧版的应用偏好设置，可在项目根目录的 `.local-bundle-id` 中写入旧版的 Bundle ID（单行）。该文件仅供本地构建使用，Git 会忽略它。

> [!NOTE]
> 本地构建可能在动态库中写入编译目录路径。公开分发前，请在不含个人信息的目录中重新构建依赖和应用，确认未带入 `.local-bundle-id`，并检查压缩包及签名。

## 游戏版构建与测试

普通构建保持原有的 RDP 和 SFTP 功能。带游戏模式的构建另存于 `dist/game/`，通过 `LINKDESK_GAME` 编译开关接入同一个 LinkDesk 应用。原生菜单、窗口、输入、VideoToolbox 解码、Metal 显示和双声道音频都在同一进程中运行。无需安装独立的 Mac 串流客户端。

```sh
brew install opus
./build.sh --game
./tests/game/check.sh --preview
# 媒体夹具需要带 VideoToolbox 编码器的 FFmpeg
brew install ffmpeg
./tests/game/media.sh
```

- [游戏引擎构建脚本](../game/engine.sh)固定 [Moonlight Common C](https://github.com/moonlight-stream/moonlight-common-c)、匹配的 ENet 和 nanoRS 源码版本，使用 SHA-256 验证下载。Opus、OpenSSL 和 libssh 从 Apple 芯片 Homebrew 目录打包。变更依赖后请重新构建。各测试与构建共用 `.build/`，请顺序运行。
- `check.sh` 验证主机及响应格式、加密串流地址、证书与存储隔离、预设、按键释放、时间戳、抖动模拟、帧统计、Metal 管线和同主机 RDP 保护。`--preview` 只用虚构电脑生成界面预览。媒体测试使用本机合成的 1440p 白帧，检查 H.264 和 HEVC 硬解输出、像素值、错误长度和分片的起始码。另用合成 Opus 音频检查 240 毫秒突发、缓冲区回绕、丢包补偿和缺音恢复，该测试不会打开扬声器。
- 旧版测试可运行 `OUTPUT_DIR=dist/game ./tests/check.sh` 和 `OUTPUT_DIR=dist/game PATH="$PWD/.build/sftp-env/bin:$PATH" ./tests/sftp.sh`，使用游戏版的依赖。SFTP 测试环境见下节。

### 可选的真机测试

先在 LinkDesk 中完成配对，并确认 Windows 已进入可共享的本机桌面。以下测试主动开始或继续 Desktop 串流，使用默认 Sunshine 端口，显示主机的真实内容。不要与其他串流同时运行。测试窗口关闭后游戏仍然运行。请用已配对的主机名替换示例中的 `pc.local`。

```sh
# 简化窗口，依次传入主机、目标 Mbps、编码和采样秒数
./tests/game/live.sh pc.local 35 hevc 20
# 完整窗口生命周期，先测默认平滑，再测低延迟
LINKDESK_TEST_SOUND=1 ./tests/game/window.sh pc.local 60
LINKDESK_TEST_SOUND=1 LINKDESK_TEST_SMOOTH=0 ./tests/game/window.sh pc.local 60
```

完整测试使用独立的临时偏好设置，只有配对凭据来自本机。测试不转发用户的键鼠和手柄，默认不在 Mac 播放声音。分别设置 `LINKDESK_TEST_HEIGHT=1080`、`LINKDESK_TEST_RATE=20`、`LINKDESK_TEST_H264=1` 可变更完整测试请求。需要窗口模式时设置 `LINKDESK_TEST_FULLSCREEN=0`。

每次采样输出接收、解码、Metal 提交和有效呈现的帧数，另有耗时、帧序号间隙、最长帧间隔、超过 50 毫秒的间隔次数及音频计数。比较各轮时保持同一显示器和相近场景，跳过开头两次采样。采样期间请避免额外的窗口捕获。指标定义见[使用指南](game.md#如何判断卡在哪里)。

### 组件许可

LinkDesk 原创源码保留 [MIT 许可](../LICENSE)。游戏版链接 [GPLv3 的 Moonlight 核心](https://github.com/moonlight-stream/moonlight-common-c/blob/ab8181cabaea5deb69d4c7d3911a04ecdfa4e114/LICENSE.txt)，组合构建按 GPLv3 处理。应用内的 `Contents/Resources/` 包含 [GameMode-NOTICE](../game/NOTICE.txt) 与各组件许可。对外发布游戏版前，请准备与该版本对应的完整源码、依赖和构建说明。Sunshine 由 Windows 主机单独安装。

## 本机 RDP 测试

```sh
./tests/check.sh
```

`tests/check.sh` 仅在本机 127.0.0.1 启动两个临时 RDP 样例服务，使用测试账户和测试证书。覆盖左右 ⌘ 转发、菜单快捷键冲突、失去焦点时松键、屏幕匹配、sRGB、局部更新逐像素对比、图层位置、NLA、图像接收、键鼠事件、剪贴板通道、窗口呈现、分辨率切换和断开。

第二个服务延迟到客户端报告连接失败后启动，验证等待可取消、端口就绪后能自动连接且只有一次登录连接。同时连接两个端口测试标签切换、输入隔离、重复连接复用和单独断开。还会在独立测试目录验证密码保存、重连、失败保护、删除与壁纸开关。

音频测试检查三种播放模式的协议标志，并默认向 Mac 发送静音立体声 PCM 数据，检查客户端回执。使用 `LINKDESK_TEST_TONE=1 ./tests/check.sh` 可改发 0.2 秒的低音量测试音（左声道 440 Hz，右声道 660 Hz）。回执只能确认数据传输，判断实际播放还需要听音或测量系统输出。剪贴板测试使用独立粘贴板和固定的中文、换行和表情符号，不操作用户的系统剪贴板。服务端使用 RemoteFX 生成测试图像。

仍需真实 Windows 主机验证两端实际出声、H.264 协商、实际帧率、输入延迟与系统剪贴板互通。

## SFTP 测试与测速

构建后运行独立 SFTP 测试。仅测试需要 Python 的 AsyncSSH，应用使用包内的 libssh。

```sh
python3 -m venv .build/sftp-env
.build/sftp-env/bin/python -m pip install asyncssh
PATH="$PWD/.build/sftp-env/bin:$PATH" ./tests/sftp.sh
# 可选测速，先测试本机回环，再通过代理额外模拟 4 毫秒往返延迟
PATH="$PWD/.build/sftp-env/bin:$PATH" ./tests/sftp.sh --benchmark 4
```

`tests/sftp.sh` 使用临时 SSH 代理和仅监听 127.0.0.1 的 SFTP 服务，测试实时速度计算、短读恢复、共享密码登录、失败保护、不同电脑的密码隔离、主机指纹、密码和密钥登录、双栏目录导航、筛选排序、多选与访达拖放数据、来源验证、目录往返、空目录、隐藏文件、同名合并、符号链接跳过、整批进度、取消后重试、目标目录刷新、中文文件名、二进制文件、空文件、重名保护、不完整下载和取消。

还会模拟并行取消、跨批次冲突、服务器拒绝新连接、分段读取中断及源文件变化。

每组测速使用 128 MiB 加 137 字节的临时文件上传、下载三轮，再批量传输 128 个 32 KiB 文件。计时包含额外连接的建立和关闭，下载完成后逐字节比对。模拟延迟只作用于测试连接，不修改系统网络设置。

## 4K 显示测试

- 运行 `./tests/render.sh`，在前台窗口以每秒 60 张的节奏输入 240 张 3840 × 2160 的 BGRA 画面。每帧移动一条色带，按整屏变化复制。加上 `--burst` 可测试两张画面同时到达的情形。测试结束后留 0.3 秒收集回调，统计显示帧数与源片段时长之比。该测试只覆盖 Mac 复制、排队和 Metal 显示，不能代替真实 RDP 测量。
- 远端实测请选“3840 × 2160”和“清晰”，在前台观察窗口标题。显示区域不足 3840 × 2160 时，Mac 会缩放显示。日常读小字可选“匹配屏幕像素”。
- 在 Windows 的 RemoteDesktopServices-RdpCoreTS 操作日志中查看事件 170，确认是否启用硬件编码。在性能监视器的 RemoteFX Graphics 中对照输入、输出、编码耗时和因客户端、服务端或网络资源不足跳过的帧数。远程显示刷新率、RDP 每秒输出帧数和 Mac 实际呈现帧数是不同指标。
- “清晰”允许协商 AVC444 v2。即使协商成功，压缩、缩放和显示器色彩配置仍会影响观感。客户端不修改远端的编码或帧率策略。
