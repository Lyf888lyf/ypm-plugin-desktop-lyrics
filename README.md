# YesPlayMusic Desktop Lyrics (macOS arm64)

面向 [YesPlayMusic v3](https://github.com/qier222/YesPlayMusic)（`>= 3.2.0`）的原生 macOS Apple Silicon (`arm64`) 悬浮桌面歌词插件。

插件通过 YesPlayMusic 官方插件 API（`host.player.current()`、`host.player.lyrics()`、`playback`、`lyricsChanged`、`host.player.play/pause`）将播放状态与歌词通过 stdio 管道同步至内置编译的原生 Swift / AppKit 悬浮窗程序（仅 ~400 KB，零第三方依赖、不占用 Dock 图标、暂停时 0% CPU 占用）。

## 核心功能

- **顶部任务栏嵌入 & 桌面悬浮双模式**：
  - **任务栏左上（刘海左侧）**（默认）：精准嵌入 macOS 顶部菜单栏高度（自动避开左侧应用菜单与中央刘海），支持水平拖动微调位置，超长歌词自动随卡拉OK进度平滑横向滚动。
  - **任务栏中间（顶部居中）**：无刘海屏幕直接嵌入菜单栏正中；刘海屏 MacBook 自动贴合刘海正下方居中显示，不遮挡一个字。
  - **任务栏右侧（刘海右侧）** / **桌面自由悬浮窗**：随时通过菜单栏 `♪` 图标或插件设置一键切换。
- **全曲库逐字符卡拉OK扫光**：优先使用逐字时间戳（YRC / QRC / eLRC / TTML）60 FPS 像素级扫光；普通行级 LRC 歌词（如 QQ 音乐、本地 LRC）也会自动按字符权重合成平滑逐字高亮推进，已唱与未唱双色对比鲜明。
- **多种显示模式与配色**：支持「双语（原文 + 翻译）」「双行（当前句 + 下一句）」「单行（仅原文）」三种模式与 5 套高对比度描边配色主题，在浅色网页和深色终端下均清晰可读。
- **交互控制与鼠标穿透**：
  - 拖动任意位置自动记忆窗口坐标（跨显示器自动防越界）。
  - 鼠标悬停显示轻盈控制条（播放/暂停、缩放字号、切换模式、锁定、隐藏）。
  - 锁定后开启鼠标穿透（`ignoresMouseEvents`），可随时通过 macOS 顶部菜单栏 `♪` 图标解锁、显隐或微调歌词时间偏移（±200ms）。
- **零孤儿进程保护**：使用 `kqueue` 监听 YesPlayMusic 父进程退出及 stdin EOF，主程序关闭或重载插件时自动退出。



## 效果展示

![1](1.png)

![1](2.png)

## 目录结构

```text
ypm-plugin-desktop-lyrics/
├── plugin.json                     # YesPlayMusic 3.2.0 插件清单
├── index.js                        # QuickJS 插件桥接逻辑
├── icon.png                        # 插件图标
├── locales/
│   ├── zh-CN.json                  # 简体中文
│   └── en.json                     # English
├── native/Sources/
│   └── DesktopLyrics.swift         # 原生 macOS arm64 Swift/AppKit 悬浮窗源码
├── bin/
│   └── desktop-lyrics              # 编译好的 arm64 原生可执行文件
└── scripts/
    ├── build.sh                    # 编译 arm64 原生程序
    └── install.sh                  # 一键安装到本机 YesPlayMusic 插件目录
```

## 安装与启用

### 方式一：脚本安装（推荐）

```bash
./scripts/build.sh
./scripts/install.sh
```

### 方式二：在 YesPlayMusic 内手动导入

打开 YesPlayMusic → **设置 → 插件 → 安装插件 → 从本地文件夹安装**，选择本目录即可。

### 首次启用步骤

1. 在 YesPlayMusic 打开 **设置 → 插件**，点击 **重新加载**。
2. 找到 **桌面歌词 (macOS)**，点击插件卡片右上角 **`⋯`**，勾选 **「允许运行本机程序」**（YesPlayMusic 会自动重载并启动桌面歌词）。
3. *(可选)* 点击插件卡片的 **「设置」**，勾选 **「允许播放与暂停」** 并保存，即可使用悬浮工具栏与菜单栏的播放/暂停按钮；也可在设置页面点击 **「测试连接」** 检查运行状态或重新拉起窗口。

## 权限说明

- `permissions.player`: `["state", "lyrics", "control"]` — 读取播放状态与歌词，并在用户单独授权后支持播放/暂停控制。
- `permissions.process`: `["bin/desktop-lyrics"]` — 仅允许运行插件自带的原生 macOS 悬浮窗可执行文件。
- **无网络权限**（完全离线运行）。
