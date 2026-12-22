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
