# 杜言她、水蓝法师、Iris 与 Basstt 的休息动作

这四条透明 PNG 各有六格，宽 1152、高 208 像素。每格 192 × 208 像素，左上角为坐标原点。使用内置 imagegen 的透明背景编辑模式，分别以项目内各角色的待机和打招呼图集为参考补绘动作。下表列出各条图带的上游作品和许可。MIT 许可全文、第三方署名与许可链接见[桌面宠物素材说明](../../../inchspace/DesktopPet/DesktopPetLicenses.txt)。

| 动作图带 | 原角色及作者 | 许可 |
| --- | --- | --- |
| [DytRest.png](DytRest.png) | [杜言她 · dyt](https://github.com/ymhlap/codex-pet-dyt)，© 2026 Manhao Yuan | MIT |
| [AquaRest.png](AquaRest.png) | [水蓝法师 · aqua-mage](https://github.com/td2sk/codex-pet-aqua-mage)，td2sk | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) |
| [IrisRest.png](IrisRest.png) | [Iris Codex Pet](https://github.com/Iris-direct/iris-codex-pet)，© 2026 Iris Codex Pet contributors | MIT |
| [BassttRest.png](BassttRest.png) | [Basstt · Codex Pet](https://github.com/BassttElSevic/basstt-codex-pet)，原画与角色设计 © 2026 Basstt ElSevic | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) |

## 格序与动作

| 从左向右的格号 | 1 | 2 | 3 | 4 | 5 | 6 |
| --- | --- | --- | --- | --- | --- | --- |
| 杜言她、水蓝法师、Basstt | 屈膝 | 坐下 | 坐姿眨眼 | 趴下 | 睡觉 | 向前撑地 |
| Iris | 放下手 | 坐直打字 | 坐姿眨眼 | 趴在控制台上 | 睡觉 | 前倾撑住桌面 |

从坐到趴按第 2、6、4 格播放。入睡时接第 5 格，起身时反向播放。每条图带的第 6 格都保留了坐姿和趴姿之间的头部高度。坐姿眨眼和趴姿闭眼只替换对应睁眼帧的眼周区域，避免头发、衣服、尾巴和道具在眨眼时抖动。

![杜言她休息动作](DytRest.png)

![水蓝法师休息动作](AquaRest.png)

![Iris 休息动作](IrisRest.png)

![Basstt 休息动作](BassttRest.png)

## 制作记录

每次生成一张 1536 × 1024、三列两行的透明图，按从左到右、从上到下的顺序切格。以下切线坐标以像素为单位。用 Swift 和 Core Graphics 裁切并调整各角色比例，保留透明边缘。逐格检查透明度超过 127 的最下方像素，统一对齐至 y = 202。

| 参考图集 | 横向分界 x | 纵向分界 y |
| --- | --- | --- |
| [Dyt.png](../../../inchspace/Assets.xcassets/PetDyt.dataset/Dyt.png) | 510、1024 | 532 |
| [Aqua.png](../../../inchspace/Assets.xcassets/PetAqua.dataset/Aqua.png) | 510、1024 | 531 |
| [Iris.png](../../../inchspace/Assets.xcassets/PetIris.dataset/Iris.png) | 530、1007 | 510 |
| [Basstt.png](../../../inchspace/Assets.xcassets/PetBasstt.dataset/Basstt.png) | 510、1024 | 548 |

Iris 六格共用原待机帧的机舱边框、笔记本和杯子。第 1 格人物取自上游 `iris.webp` 的第 4 行第 1 列。其余五格使用补绘人物，第 6 格调整了前倾时的肩部高度，让视线从坐直时的 y = 74 经过 y = 114 再落到 y = 143。
