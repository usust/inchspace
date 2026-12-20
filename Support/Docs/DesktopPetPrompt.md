# 寸空间桌面宠物开发提示词

在寸空间现有的 macOS 应用中新增「桌面宠物」工具，放入「全部工具 → 效率」，接入全局搜索和收藏。交互参考 Codex 宠物。选用 GitHub 或其他公开渠道中明确允许修改和分发的原创动画素材，记录作者、来源和许可证，随应用打包，离线可用。

宠物默认关闭。用户可在工具页预览、开启或收起宠物，调整大小、重置位置。开启后以透明、无边框、不抢焦点的悬浮窗显示，支持拖动、轻量待机动画和点击回应。记住开关、大小和位置，适配多显示器和系统「减少动态效果」设置。

通过 Core Audio 读取并监听 Mac 当前默认媒体输出。使用耳机时，让宠物戴上贴合头部的耳机。使用扬声器时，在它身旁放一只小音箱。切换输出或插拔设备后自动更新。工具页和悬停提示展示真实设备名。设备类型无法确认时采用中性外观，允许用户为该设备指定正确的装饰。预览两种造型时保持真实输出不变。

只读取输出设备信息，不录音、不修改音量或切换设备。即使暂停播放，也显示当前声音会从哪里输出。关闭宠物并离开工具页后停止监听和动画。补充设备判断、状态切换、偏好恢复和导航测试，构建项目并检查两种造型的实际渲染效果。

识别以系统默认媒体输出为准。单独指定了输出的播放器可能使用其他设备。

## 提醒与互动

下载完成、截图处理、剪贴板识别及其他独立开关见[桌面宠物提醒与互动](DesktopPetAlerts.md)。

## 新邮件提醒

在「桌面宠物」中选择「放到桌面」，打开「新邮件提醒」。首次使用时，允许寸空间控制 Mac 自带的「邮件」App。若曾拒绝授权，可前往「系统设置 → 隐私与安全性 → 自动化」重新允许。提醒默认关闭，收起宠物时暂停，重新放到桌面时沿用开关设置。

保持「邮件」在后台运行即可。宠物会检查所有账户的收件箱，包括已添加到「邮件」的 iCloud 和 Outlook 账户。只提醒本次启用后收到的未读邮件，时间取决于「邮件」的同步进度。通常每 8 秒查看一次未读数量，即使数量没变，也会约每分钟核对一次近期邮件。

![模拟邮件的桌宠气泡](../Design/DesktopPet/Mail.png)

- 点「知道了」或等待设定的停留时间（默认 8 秒），气泡消失，邮件保持未读。
- 点「阅读」，「邮件」会打开对应的单封邮件。
- 点「删除」，将这封邮件移到所属账户的废纸篓。无法确认目标时会保留邮件并提示。

气泡使用账户名称、发件人和主题，不读取正文或附件。寸空间仅保存提醒开关，邮件标识和显示文字仅在内存中使用。同一账户的多封邮件默认合并。可在「通用」关闭按账户合并。超过 16 封待处理邮件时始终汇总为一条，摘要只能关闭或打开「邮件」。鼠标悬停时暂停计时，使用寸空间截图翻译时暂停展示。开启「隐私模式」后只显示图标和关闭按钮。

## 扩充角色库的补充提示词

扩充寸空间的桌面宠物库，优先收录不同画风的原创二次元美少女，再加入机器人和动物。只使用公开授权允许修改、分发的动画，记录作者、原图和许可。选择页按类型筛选，点击角色即可预览动作和声音装饰。为每个角色校准耳机与音箱位置，保留原有宠物、默认选择和设备偏好。素材离线可用，验证小尺寸、浅色和深色显示，并提供动画预览。

## 收录的角色与原图

铃音是寸空间的原创音乐系角色，使用内置 imagegen 工具绘制。参见[铃音的图集、制作参数与提示词](../Design/DesktopPet/Lingyin.md)。下表链接到第三方图集和许可。应用随附[作者署名、修改说明和许可全文](../../inchspace/DesktopPet/DesktopPetLicenses.txt)。

### 二次元

| 角色 | 原作者与图集 | 授权 | 随应用打包的资源 |
| --- | --- | --- | --- |
| 机械喵子 | Nyakku [Nyako Shigure](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/pets/nyako-shigure/spritesheet.webp) | [CC0 1.0](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/LICENSE) | `PetNyako.dataset` |
| 时雨咲夜 | Nyakku [Sakuya Shigure](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/pets/sakuya-shigure/spritesheet.webp) | [CC0 1.0](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/LICENSE) | `PetSakuya.dataset` |
| 小澄 | [小澄·薄荷助手](https://github.com/fichil/codex-pets/blob/2b49761180b73ffb6727596ba0395a69382ce2b9/pets/xiaocheng/pet/spritesheet.webp) by fichil | [CC BY 4.0](https://github.com/fichil/codex-pets/blob/2b49761180b73ffb6727596ba0395a69382ce2b9/NOTICE.md) | `PetXiaocheng.dataset` |
| 杜言她 | Manhao Yuan [dyt](https://github.com/ymhlap/codex-pet-dyt/blob/689d8923c806f464cc58d32b403cd097839cb38e/pets/dyt/spritesheet.webp) | [MIT](https://github.com/ymhlap/codex-pet-dyt/blob/689d8923c806f464cc58d32b403cd097839cb38e/LICENSE) | `PetDyt.dataset` |
| 水蓝法师 | td2sk [aqua-mage](https://github.com/td2sk/codex-pet-aqua-mage/blob/b4cc8c4ffaf2c84bd00c8566d4c7552661002420/.codex/pets/aqua-mage/spritesheet.webp) | [CC0 1.0](https://github.com/td2sk/codex-pet-aqua-mage/blob/b4cc8c4ffaf2c84bd00c8566d4c7552661002420/README.md#license) | `PetAqua.dataset` |
| Iris | [Iris Codex Pet](https://github.com/Iris-direct/iris-codex-pet/blob/aed30f21c936c4821ecde98baeee1d774ffbf3c7/spritesheet.webp) contributors | [MIT](https://github.com/Iris-direct/iris-codex-pet/blob/aed30f21c936c4821ecde98baeee1d774ffbf3c7/LICENSE) | `PetIris.dataset` |
| 露娜 | mengfusheng4 [Luna](https://github.com/mengfusheng4/luna-codex-pet/blob/fa80229ee77d7ef198433003432e5c08a3b43977/spritesheet.webp) | [MIT](https://github.com/mengfusheng4/luna-codex-pet/blob/fa80229ee77d7ef198433003432e5c08a3b43977/LICENSE) | `PetLuna.dataset` |
| 佳佳 | [Jiajia Codex Pet](https://github.com/HexJuly/jiajia-codex-pet/blob/2ffd483e084ffc218fbf18107f2e7de3696ae302/pet/spritesheet.webp) by HexJuly | [CC BY 4.0](https://github.com/HexJuly/jiajia-codex-pet/blob/2ffd483e084ffc218fbf18107f2e7de3696ae302/LICENSE-ASSETS.md) | `PetJiajia.dataset` |
| 梅小水 | wzf-cn [梅小水 / Codex Opera Cartoon Figures](https://github.com/wzf-cn/codex-opera-pets/blob/c1ca00c9179dbd771e06374542ad98c93a7e3681/pets/original/mei-xiao-shui/spritesheet.webp) | [CC BY 4.0](https://github.com/wzf-cn/codex-opera-pets/blob/c1ca00c9179dbd771e06374542ad98c93a7e3681/pets/original/mei-xiao-shui/LICENSE) | `PetMei.dataset` |
| Basstt | [Basstt · Codex Pet](https://github.com/BassttElSevic/basstt-codex-pet/blob/1f0b1f3e3910ff0a2974758334f40f107df2d936/pet/spritesheet.png) by Basstt ElSevic (@BassttElSevic) | [CC BY 4.0](https://github.com/BassttElSevic/basstt-codex-pet/blob/1f0b1f3e3910ff0a2974758334f40f107df2d936/LICENSE) | `PetBasstt.dataset` |

### 机器人

| 角色 | 原作者与图集 | 授权 | 随应用打包的资源 |
| --- | --- | --- | --- |
| 小鲁 | ruvnet [ruPet](https://github.com/ruvnet/ruPet/blob/ec2737995cdf74ef28a59ddd6d38e1c721fe0636/spritesheet.webp) | [MIT](https://github.com/ruvnet/ruPet/blob/ec2737995cdf74ef28a59ddd6d38e1c721fe0636/LICENSE) | `PetRupet.dataset` |
| 小黄 | KanadeK [RobotExpressive](https://github.com/KanadeK/robot-expressive-codex-pet/blob/3e8c5cf7a1988e304e04b00da8dbdc4024059177/pet/spritesheet.webp)，模型由 Tomás Laulhé 制作、Don McCurdy 修改 | [CC0 1.0](https://github.com/KanadeK/robot-expressive-codex-pet/blob/3e8c5cf7a1988e304e04b00da8dbdc4024059177/ASSET_LICENSE.md) | `PetRobot.dataset` |
| 小瑞 | mattt [Reachy Mini](https://github.com/mattt/pollen-codex-pets/blob/229c21872fe90ca87fe4949b244341c3cd54fdeb/Pets/reachy-mini/spritesheet.webp)，Clément Plays 为 Pollen Robotics 制作模型 | [Apache 2.0](https://github.com/mattt/pollen-codex-pets/blob/229c21872fe90ca87fe4949b244341c3cd54fdeb/ThirdParty/reachy-mini-LICENSE.txt) | `PetReachy.dataset` |

### 动物与精灵

| 角色 | 原作者与图集 | 授权 | 随应用打包的资源 |
| --- | --- | --- | --- |
| 小白 | dogovo [Maltese](https://github.com/dogovo/Codex-pets/blob/c534cfdba21d88c013d7e7b9661ca2307806398c/Maltese/spritesheet.png) | [CC0 1.0](https://github.com/dogovo/Codex-pets/blob/c534cfdba21d88c013d7e7b9661ca2307806398c/LICENSE) | `PetMaltese.dataset` |
| 金毛 | dogovo [Golden Retriever](https://github.com/dogovo/Codex-pets/blob/c534cfdba21d88c013d7e7b9661ca2307806398c/GoldenRetriever/spritesheet.png) | [CC0 1.0](https://github.com/dogovo/Codex-pets/blob/c534cfdba21d88c013d7e7b9661ca2307806398c/LICENSE) | `PetGolden.dataset` |
| 狸花 | Nyakku [Lihua](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/pets/lihua/spritesheet.webp) | [CC0 1.0](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/LICENSE) | `PetLihua.dataset` |
| 白狐 | Kwangnam Yu (phykn) [Woogi](https://github.com/phykn/woogi/blob/02c45e8df785c7a349633d7f408bb8758392e667/pets/woogi/spritesheet.png) | [MIT](https://github.com/phykn/woogi/blob/02c45e8df785c7a349633d7f408bb8758392e667/LICENSE) | `PetWoogi.dataset` |
| 小花粉 | Jose Oteros [Polín](https://github.com/Oteros/polin-codex-pet/blob/21793d87b80cad94bece37bbab56f1c8a0a95187/dist/polin/spritesheet.webp) | [CC0 1.0](https://github.com/Oteros/polin-codex-pet/blob/21793d87b80cad94bece37bbab56f1c8a0a95187/LICENSE) | `PetPolin.dataset` |

### 图集处理

第三方角色从原图第一行取前 6 帧待机、第四行取前 4 帧打招呼，小瑞会挥动天线。佳佳改用第五行的比心动作。应用按角色调整缩放比例和播放节奏，用 SwiftUI 叠加耳机或音箱。设备偏好保存在本机，按输出设备和端口区分。

19 份内置图集均为 768 × 832 的透明 PNG，每格 192 × 208，按四列四行排列。按行从 0 编号，0 到 9 为待机和打招呼，10 到 15 依次为屈膝、坐下、坐着眨眼、趴下、睡觉、前倾撑地。自定义图集仍支持旧版 5 × 2 和 5 × 3 排列。详细规格见[动作预览与自定义导入说明](PetStyleFeatures.md)。

动作条和内置 imagegen 补绘记录按角色分组保留在[铃音、机械喵子、小白、金毛、狸花](../Design/DesktopPet/Lean.md)、[时雨咲夜、小澄、露娜、佳佳、梅小水](../Design/DesktopPet/SingerRest.md)、[杜言她、水蓝法师、Iris、Basstt](../Design/DesktopPet/StageRest.md)和[小鲁、小黄、小瑞、白狐、小花粉](../Design/DesktopPet/CompanionRest.md)。

在 macOS 上用[打包脚本](../Scripts/pack-pet.swift)离线重建对应的 PNG。首个参数使用资源包名中 `Pet` 后面的英文名。输入可以是表格中的原始图集，也可以是已有的应用图集。脚本保留前十个动作格，再从最后一个参数指定的 1152 × 208 透明 PNG 中读取六格休息动作。传入五格的 960 × 208 动作条会生成旧版 5 × 3 图集，省略动作条则生成 5 × 2 图集。

```sh
swift Support/Scripts/pack-pet.swift Reachy reachy.webp Reachy.png Support/Design/DesktopPet/ReachyRest.png
swift Support/Scripts/pack-pet.swift Nyako nyako-shigure.webp Nyako.png Support/Design/DesktopPet/NyakoRest.png
```

### 摇摆与换帧

每个角色复用裁好的 `CGImage`。换帧时同时替换角色、配饰和前景手部蒙版，在图片外层对旋转、升降与投影做缓动。动作按站立 → 屈膝 → 坐下 → 前倾 → 趴下 → 睡觉衔接。中途改选姿势时，从当前帧沿同一路径前进或返回。入睡前停顿约 320 毫秒，醒来时先睁眼约 180 毫秒，实际时长受性格影响。桌面散步根据显示刷新时间计算位置，拖动、隐藏或休息时立即停下。

![机械喵子摇摆和伸懒腰的图层与透明度对照](../Design/DesktopPet/MotionComparison.png)

对照图取自本机透明窗口内的 SwiftUI 呈现层。每个动作持续 2.4 秒，按每秒 60 次采样。测试时关闭装饰，并在固定时间触发伸懒腰。两个角色图层的不透明度同时超过 1% 就计为一次重叠。这个办法能检查应用内部的混帧，无法测量显示器自身的拖影。

### OpenGameArt 备选素材

SouLike 的[橙发兔耳少女](https://opengameart.org/content/chibi-usagi-girl)和 pzUH 的[红发青裙女孩](https://opengameart.org/content/cute-girl-free-sprites)提供待机、跳跃等动作，缺少独立挥手动画。kotnaszynce 的[粉发棒球帽女孩](https://opengameart.org/content/animated-cute-thank-u-sign)是半身举牌动画。这三套需要另行适配点击回应，本次未打包。

## 装饰预览

桌面上一次只显示用户选择的一只宠物。早期示例展示了小白和小花粉的两种声音装饰。

![早期示例中的小白和小花粉](../Design/DesktopPet/AudioOutput.gif)

![扩充后的桌面宠物库与声音装饰](../Design/DesktopPet/Gallery.gif)
