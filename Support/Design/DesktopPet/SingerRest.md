# 时雨咲夜、小澄、露娜、佳佳和梅小水的休息动作

## 素材与署名

以下扩展动作依据项目中保留的各角色待机、招手原画补绘。应用随附[作者署名和许可证](../../../inchspace/DesktopPet/DesktopPetLicenses.txt)。

| 原作者与原始图集 | 原素材授权 | 休息动作图集 |
| --- | --- | --- |
| Nyakku 的 [Sakuya Shigure](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/pets/sakuya-shigure/spritesheet.webp) | [CC0 1.0](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/LICENSE) | [时雨咲夜](SakuyaRest.png) |
| fichil 的[小澄·薄荷助手](https://github.com/fichil/codex-pets/blob/2b49761180b73ffb6727596ba0395a69382ce2b9/pets/xiaocheng/pet/spritesheet.webp) | [CC BY 4.0](https://github.com/fichil/codex-pets/blob/2b49761180b73ffb6727596ba0395a69382ce2b9/NOTICE.md) | [小澄](XiaochengRest.png) |
| mengfusheng4 的 [Luna](https://github.com/mengfusheng4/luna-codex-pet/blob/fa80229ee77d7ef198433003432e5c08a3b43977/spritesheet.webp) | [MIT](https://github.com/mengfusheng4/luna-codex-pet/blob/fa80229ee77d7ef198433003432e5c08a3b43977/LICENSE) | [露娜](LunaRest.png) |
| HexJuly 的 [Jiajia Codex Pet](https://github.com/HexJuly/jiajia-codex-pet/blob/2ffd483e084ffc218fbf18107f2e7de3696ae302/pet/spritesheet.webp) | [CC BY 4.0](https://github.com/HexJuly/jiajia-codex-pet/blob/2ffd483e084ffc218fbf18107f2e7de3696ae302/LICENSE-ASSETS.md) | [佳佳](JiajiaRest.png) |
| wzf-cn 的[梅小水 / Codex Opera Cartoon Figures](https://github.com/wzf-cn/codex-opera-pets/blob/c1ca00c9179dbd771e06374542ad98c93a7e3681/pets/original/mei-xiao-shui/spritesheet.webp) | [CC BY 4.0](https://github.com/wzf-cn/codex-opera-pets/blob/c1ca00c9179dbd771e06374542ad98c93a7e3681/pets/original/mei-xiao-shui/LICENSE) | [梅小水](MeiRest.png) |

## 画面和排列

每张透明 PNG 为 1152 × 208，按 192 × 208 切出六格。从左到右依次为屈膝、坐下、坐姿眨眼、趴下、趴睡、前倾撑地。坐下后趴下的播放顺序为第 2、6、4 格，起身时倒放。睁眼和闭眼的配饰共用锚点。

原始跳跃预备动作中的蹲姿较低，直接衔接坐姿会出现向上回弹。为让身体逐步降低，用内置 imagegen 工具参考各自的 960 × 416 原画补绘了六格姿势。时雨咲夜和小澄的前倾撑地帧采用第二次补绘，让双臂自然弯曲，腿向侧后方伸展。露娜屈膝后，尾巴从脚下移到身侧。佳佳在手撑地前将橙汁放在身边。梅小水坐下时衣摆展开，趴下后将水袖垫在下巴下面。

使用 Swift 和 Core Graphics 切格并等比缩放，每格按透明度大于 127 的轮廓下沿对齐到 y = 202。浅色和深色背景分别检查轮廓，再用应用的耳机和太阳镜组件校准装饰。
