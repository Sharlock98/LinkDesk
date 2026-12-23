<h1 align="center">
  <img src="docs/images/linkdesk.png" width="88" alt=""><br>
  LinkDesk
</h1>

<p align="center">在 Mac 上连接 Windows 远程桌面，用标签页切换电脑，用双栏窗口传输文件。</p>

<p align="center">
  <a href="https://github.com/Sharlock98/LinkDesk/releases/latest/download/LinkDesk.zip"><img src="docs/images/download.svg" width="258" alt="下载最新版 LinkDesk.zip"></a><br>
  <strong>Apple 芯片 Mac · macOS 27.3 或更高版本</strong><br>
  <a href="https://github.com/Sharlock98/LinkDesk/releases/latest">更新说明与 SHA-256 校验值</a> · <a href="https://github.com/Sharlock98/LinkDesk/releases">历史版本</a>
</p>

<p align="center">
  <a href="#安装">安装</a> · <a href="#连接远程桌面">连接远程桌面</a> · <a href="#传输文件">传输文件</a> · <a href="docs/game.md">游戏模式</a> · <a href="#常见问题">常见问题</a> · <a href="docs/guide.md">使用手册</a> · <a href="docs/build.md">源码构建</a>
</p>

## 安装

1. [下载 LinkDesk.zip](https://github.com/Sharlock98/LinkDesk/releases/latest/download/LinkDesk.zip)，解压后把 **LinkDesk.app** 拖到「应用程序」文件夹。运行所需的依赖已打包。
2. 打开 LinkDesk。连接局域网电脑时，如果 macOS 询问是否允许访问本地网络，请允许。

> [!IMPORTANT]
> 当前版本使用临时签名，未经 Apple 公证，macOS 可能拦截首次打开。请先核对下载来源和[发布页](https://github.com/Sharlock98/LinkDesk/releases/latest)上的 SHA-256 校验值。若文件保存在「下载」文件夹，可在终端运行 `shasum -a 256 ~/Downloads/LinkDesk.zip`。

## 连接远程桌面

1. **在 Windows 上**，打开「设置 → 系统 → 远程桌面」，启用远程桌面，确认账户有登录权限，并保持电脑唤醒。
2. **在 Mac 上**，点「新建连接」，填入电脑名或局域网 IP、端口（默认 `3389`）、用户名和 Windows 账户密码。Windows Hello PIN 不能代替密码。
3. **点「连接」**。遇到证书提示时，先在远端核对 SHA-256 指纹。无法确认时请取消。建议仅在可信局域网内使用。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/home-dark.png">
  <img src="docs/images/home-light.png" alt="LinkDesk 连接面板。左侧是已保存的电脑，右侧可调整分辨率、画面模式、音频播放和剪贴板。">
</picture>

上图以「书房电脑」为例。高速局域网下可以先选 **匹配屏幕像素** 和 **清晰**，窗口大小变化时，LinkDesk 会请求远端调整分辨率。

| 想做什么 | 怎么操作 |
| --- | --- |
| 同时连接多台电脑 | 点标签栏的「＋」添加电脑，点标签切换，点「×」断开当前连接。 |
| 复制和粘贴文本 | 点进远程桌面后使用 ⌘C 和 ⌘V，对应 Windows 的 Ctrl+C 和 Ctrl+V。 |
| 发送特殊按键 | 在「会话」菜单中选择 Windows 键、Ctrl + Alt + Delete、Alt + Tab 或 Win + D。 |
| 切换全屏或声音 | 用「窗口 → 切换全屏」。在连接面板选择声音播放位置，更改后重新连接。 |

> [!NOTE]
> 文本剪贴板默认双向同步。若 Mac 剪贴板中有敏感内容，请在连接前关闭「共享文本剪贴板」。登录成功后，密码会加密保存在本机。可在连接面板点「忘记密码」。[了解密码和证书的存储方式](docs/guide.md#密码与证书)

## 传输文件

SFTP 可以独立使用。远端需要启用 SSH 和 SFTP，并允许当前账户访问目标目录。只开启 Windows 远程桌面还不够。

1. 点已保存电脑旁的 **SFTP**，或从首页打开「文件传输」。核对地址、用户名和 SSH 端口（默认 `22`）。
2. 如果 SSH 和远程桌面的密码不同，取消「与远程桌面共用密码」。点「连接」，首次连接或主机密钥变化时核对 SSH 指纹。
3. **左栏默认打开 Mac 的「下载」，右栏默认打开远端的「桌面」**。确认接收目录后，把文件拖到另一栏，或点击「上传 →」「← 下载」。默认目录不可用时，对应栏会显示主目录。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/files-dark.png">
  <img src="docs/images/files-light.png" alt="双栏 SFTP 窗口。左栏打开 Mac 的 Documents，右栏在远端桌面选中了演示文稿.pdf 和界面预览.png。">
</picture>

例如，上图中按住 ⌘ 选中了右栏的两个文件。点右上角的 **「← 下载 2」**，两个文件就会保存到左栏的 `Documents` 文件夹。

同名文件夹会合并，已有文件默认跳过。要改名或确认覆盖，请在右栏单选文件，再点「操作 → 另存为…」。[查看批量传输和自动加速说明](docs/guide.md#文件传输)

## 游戏模式

从 GitHub 下载的 LinkDesk 最新版已包含游戏模式。在 Windows 上运行 [Sunshine](https://github.com/LizardByte/Sunshine/releases)，Mac 上选中电脑后点击「游戏模式」或按 ⌘G，首次配对完成后选择 Desktop。自行构建时请使用 `./build.sh --game`。

游戏模式会共享 Windows 本机屏幕。建议先试 **1440p、60 FPS、35 Mbps**。按住 **⌘** 查看快捷键，拖动提示条调整位置，双击回到底部。按 ⇧⌘B 切换平滑缓冲，按 ⇧⌘I 查看实际显示帧率，⌘W 停止串流并保留主机应用。[配对、操作和性能说明](docs/game.md)

如果接收帧率接近 60 FPS，画面却每隔半秒顿一下，可以参考 [Mac 上的 Wi-Fi 抖动实测](docs/game.md#wi-fi-抖动实测)。

## 常见问题

| 遇到的问题 | 建议先试 |
| --- | --- |
| 刚唤醒电脑，连接一直在等待 | 确认 Windows 已唤醒。端口暂不可用时会在 45 秒内自动重试，无需连续点击。 |
| 滚动卡顿或画面延迟 | 切换到「流畅」，将分辨率降到 1920 × 1080。黑屏或花屏时试试「兼容」。 |
| 远程桌面连得上，SFTP 连不上 | 检查远端 SSH 服务、SFTP 支持、端口和账户权限。两个服务的指纹需要分别核对。 |
| 断开后希望电脑自动睡眠 | 默认保持运行。按[电源操作指南](docs/guide.md#断开后的电源操作)在 Windows 上完成一次配置。 |

## 更多资料

- [使用手册](docs/guide.md)涵盖多台电脑、快捷键、音频、显示、密码与证书、SFTP 和电源操作。
- [构建与测试](docs/build.md)包含依赖安装、本机 RDP 与 SFTP 测试、传输测速和 4K 显示测试。
- LinkDesk 的原创代码采用 [MIT 许可证](LICENSE)。游戏版链接 GPLv3 的 Moonlight 核心。各依赖和组合构建的许可见[构建说明](docs/build.md#游戏版构建与测试)。
