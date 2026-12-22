<p align="center">
  <img src="Support/Docs/Screenshots/app-icon.png" width="88" height="88" alt="寸空间应用图标">
</p>

<h1 align="center">寸空间 · inchspace</h1>

<p align="center">macOS 原生开发工作台，在同一个窗口里启动项目、运行命令、连接服务器和同步文件。</p>

<p align="center">
  <a href="https://github.com/usust/inchspace/releases/latest"><strong>下载最新版</strong></a> ·
  <a href="#安装与使用">安装与使用</a> ·
  <a href="#功能截图">功能截图</a> ·
  <a href="#从源码运行">从源码运行</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Support/Docs/Screenshots/overview-dark.webp">
  <img src="Support/Docs/Screenshots/overview.webp" alt="寸空间总览，顶部是固定项目和最近使用的工具，下方可连接服务器、查看同步任务和启动命令">
</picture>

## 安装与使用

支持 **macOS 26.5 及以上版本**，Apple 芯片和 Intel Mac 使用同一个安装包。

1. 从 [GitHub Releases](https://github.com/usust/inchspace/releases/latest) 下载 `.dmg`，打开后将 `inchspace.app` 拖入「应用程序」。
2. 打开寸空间。发行包采用临时签名，未经 Apple 公证。如果 macOS 阻止首次打开，请先确认下载来源，再到「系统设置 → 隐私与安全性」选择「仍要打开」。
3. 进入「全部工具」，点图钉把常用工具固定到侧栏。按 <kbd>⇧⌘P</kbd> 搜索工具，按 <kbd>Return</kbd> 打开首项。

## 功能截图

下面以一个文档站为例，演示从本地预览到发布文件的过程。点击截图可查看大图。

> 截图中的项目、服务器、终端输出和对话均为示例数据。有关项目工作区、跨资源搜索、运行历史、开发工具箱和文件管理的更新，请查看 [v0.0.24 发布说明](Support/Docs/ReleaseNotes/0.0.24.md)。

### 找到常用应用和项目资源

按 <kbd>⇧⌘L</kbd> 打开「启动台」，分组收藏应用、目录和网站。记得项目名却忘了入口时，按 <kbd>⇧⌘P</kbd> 搜索「文档」，就能从结果里直接打开项目、找到源码目录或查看相关任务。

| 启动台 | 搜索工具和资源 |
| :---: | :---: |
| [![启动台中的应用收藏、目录和网站分类][launchpad]][launchpad] | [![搜索文档，找到构建节点、同步任务、源码目录和项目][search]][search] |

### 一起打开源码目录和预览服务

先在「启动台」收藏源码目录，再到「运行中心」把项目的预览命令保存为任务。在「项目工作区」新建「文档站」，关联这两项资源并勾选「一起启动」。

打开项目时只会显示状态。点击 **「启动 2 项…」** 并核对清单后，寸空间才会依次打开目录、运行命令。服务器、同步任务、Python 环境和 AI 对话也能关联到项目，方便随时查看。

[![文档站项目关联了八项资源，源码目录和预览任务带有启动标记][projects]][projects]

### 分屏预览与构建

在「终端」按 <kbd>⌘D</kbd> 左右分屏，或按 <kbd>⇧⌘D</kbd> 上下分屏。图中左侧保留预览服务的实时日志，右侧用 `git status` 查看改动，再运行 `npm run build` 构建站点。

[![深色终端分屏，左侧是 VitePress 预览日志，右侧显示 Git 改动和构建结果][terminal]][terminal]

<details>
<summary><strong>运行中心</strong> · 对比两次构建的耗时与退出码</summary>

把构建命令保存为任务后，打开「运行历史」，选中两次记录即可并排查看。示例中构建耗时从 3.47 秒降至 2.61 秒。默认只记录运行结果，按任务开启「保留输出」后，还能对照后续运行的部分日志。

[![运行历史并排展示两次构建，退出码均为 0，最近一次耗时减少 0.86 秒][history]][history]

</details>

### 在 AI 对话中查询状态、修改配置

如果预览服务从 `5173` 换到了 `5174`，可以直接问「帮我查一下本机的 5173 端口是否被占用」。也可以说「把启动台改成 4 行 6 列，终端字号调到 15」。助手会保存并核实修改，在原对话里提供「撤销」。

在「设置 → AI」接入支持工具调用的模型服务，保持输入框里的「智能助手」开启。首次需要授权时，可在同一张卡片上允许自动查询和修改常规配置，并允许向当前服务发送必要的脱敏结果。点击 **「开启自动管理」** 即可继续。之后再问、新建对话或重启应用都能沿用选择。运行命令、恢复同步、切换 AI 服务等操作仍需确认。

在「设置 → AI → 智能助手权限」可随时调整授权。关闭结果分享后，工具结果仅在本机显示，不会进入后续模型上下文。提问和相关对话历史仍会发给所选模型，请勿粘贴密码或密钥。选择「每次询问」后，可像下图一样逐项核对，再决定是否发送摘要。

[![「每次询问」模式下的端口检查确认卡，显示查询范围、接收模型和本次读取按钮][chat]][chat]

可以接入本机 Ollama、OpenAI、DeepSeek 或其他兼容服务。详见[模型配置与故障排查](Support/Docs/AIModelConfiguration.md)和 [52 项工具目录](Support/Docs/AIChatToolCatalog.md)。助手可管理的配置见[应用偏好](Support/Docs/AIChatPreferenceFields.md)、[任务与资源](Support/Docs/AIChatResourceFields.md)和 [AI 服务](Support/Docs/AIChatModelFields.md)。

### 通过 SSH 和 SFTP 管理站点文件

在已保存服务器的 SSH 会话中，点文件夹图标切换到「远程文件」。在本机和服务器两栏之间拖放文件即可上传或下载，底部队列显示传输进度。切回终端后，传输仍会继续。

[![SFTP 左栏为 Mac 上的文档目录，右栏为服务器目录，下方显示文档包下载和 PDF 上传进度][sftp]][sftp]

| 编辑远程文件 | 定时同步到 Mac |
| :---: | :---: |
| [![回传配置文件前，逐行比较服务器当前版本和本地副本][diff]][diff] | [![文件同步列表展示来源目录、本地目标、最近一次同步结果和变更数][sync]][sync] |

- **远程编辑**　用本机编辑器修改不超过 4 MiB 的 UTF-8 纯文本文件，保存后再确认回传。如果服务器上的文件也有变动，可逐行核对差异，或选择「保留两份」。[查看传输与编辑说明](Support/Docs/TerminalSFTP.md)
- **文件同步**　适合定时拉取构建产物和日志，方向固定为 **直连服务器 → Mac**。先用「预览变更」核对覆盖和删除项。需要保留旧文件时，为对应任务开启「本地历史版本」。[实时同步需另配监听程序](Support/Tools/SyncWatcher/README.md)

### 更多工具

| 开发工具箱 | 进制计算器 |
| :---: | :---: |
| [![把单行 JSON 格式化为便于阅读的多行结果][toolbox]][toolbox] | [![同一组 32 位数据的整数值、Float32 值及浮点数位分解][radix]][radix] |
| 在本机校验、压缩或格式化 JSON，也能转换时间戳和 URL 编码。 | 切换字节序和数据类型，查看 `0x3F800000` 为什么能表示浮点数 `1.0`。 |

| 桌面宠物 | 全部工具 |
| :---: | :---: |
| [![桌面宠物外观设置中选中狸花，可预览姿势并调整大小][pet]][pet] | [![按开发与运行、文件与归档、连接与设备、系统维护和效率浏览工具][tools]][tools] |
| 选择角色，按需开启下载完成、日程和任务提醒，或设置专注计时。[提醒设置](Support/Docs/DesktopPetAlerts.md) | 管理 Python 环境、PATH 和 Hosts，清理 ZIP 里的 macOS 元数据，或将英文截图翻译为简体中文。 |

还可以[备份和迁移配置](Support/Docs/ConfigurationBackup.md)，或安装 [Bitwarden 官方 CLI](Support/Docs/Bitwarden.md) 后在本机查询登录项。使用[自动归档](Support/Docs/AutoArchiveWorkbench.md)整理文件时，应用可能移动或重命名文件，启用前请核对发给模型的文件名、路径、元数据和内容关键词等信息。

## 从源码运行

在安装了 Xcode 的 Mac 上克隆仓库并打开工程。

```sh
git clone https://github.com/usust/inchspace.git
cd inchspace
open inchspace.xcodeproj
```

等待 Swift Package Manager 解析 SwiftTerm 和 Sparkle，选择 `inchspace` 方案和 `My Mac`，按 <kbd>⌘R</kbd> 运行。如果 Xcode 提示签名团队不可用，在应用目标的「Signing & Capabilities」中选择本地签名 `Sign to Run Locally`。

[构建与测试](Support/Docs/Distribution.md) · [Sparkle 更新](Support/Docs/SparkleUpdate.md) · [版本记录](Support/Docs/ReleaseNotes)

[launchpad]: Support/Docs/Screenshots/launchpad.webp
[search]: Support/Docs/Screenshots/search.webp
[projects]: Support/Docs/Screenshots/projects.webp
[terminal]: Support/Docs/Screenshots/terminal.webp
[history]: Support/Docs/Screenshots/run-history.webp
[chat]: Support/Docs/Screenshots/ai-chat.webp
[sftp]: Support/Docs/Screenshots/sftp.webp
[diff]: Support/Docs/Screenshots/remote-diff.webp
[sync]: Support/Docs/Screenshots/file-sync.webp
[toolbox]: Support/Docs/Screenshots/toolbox.webp
[radix]: Support/Docs/Screenshots/radix.webp
[pet]: Support/Docs/Screenshots/pet.webp
[tools]: Support/Docs/Screenshots/tools.webp
