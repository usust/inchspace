# 机械喵子和狸花的休息动作

原图来自 Nyakku 的 [Nyako Shigure](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/pets/nyako-shigure/spritesheet.webp) 和 [Lihua](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/pets/lihua/spritesheet.webp) 图集，两者均采用 [CC0 1.0](https://github.com/moefyit/codex-pets/blob/4698ca93ff288bbd33507ac7fe08328069c0cb66/LICENSE)。

原图集中部分趴下的画面带有泪水。为表现平静的休息状态，保留原有的屈膝和舔爪动作，使用内置 imagegen 工具参考项目中的待机和招手图集补齐坐姿和趴姿。

应用打包的完整图集为[机械喵子](../../../inchspace/Assets.xcassets/PetNyako.dataset/Nyako.png)和[狸花](../../../inchspace/Assets.xcassets/PetLihua.dataset/Lihua.png)。下图展示每个角色的六帧休息动作，最后一格是[前倾撑地](Lean.md)。

![机械喵子屈膝、坐下、坐着眨眼、趴下和睡觉](NyakoRest.png)

![狸花坐着洗脸、趴下和睡觉](LihuaRest.png)

## 帧来源与制作

两条透明 PNG 的尺寸均为 1152 × 208，每格 192 × 208。从左上角开始计数，下表列出前五帧的来源，行、列和帧序号均从 1 开始。原图帧用 Swift 和 Core Graphics 裁出后整体上移 1 像素，保证与新动作的落地位置一致。

| 角色 | 帧 | 姿势 | 帧来源 |
| --- | --- | --- | --- |
| 机械喵子 | 1 | 屈膝收手 | 原图第 5 行第 1 列 |
| 机械喵子 | 2、3 | 坐下、闭眼 | 生成图第 1 行第 1、2 列 |
| 机械喵子 | 4、5 | 趴下、睡觉 | 生成图第 1 行第 3、4 列 |
| 狸花 | 1、2、3 | 举爪洗脸、闭眼 | 原图第 9 行第 1、6、4 列 |
| 狸花 | 4、5 | 趴下、睡觉 | 生成图第 2 行第 3、4 列 |

生成图为 1774 × 887 的透明 PNG，按 x = 0、443、840、1299、1774 和 y = 0、443、886 切格。机械喵子缩放至原尺寸的 45%，狸花缩放至 47.8%，各边像素取整。按透明度超过 50% 的轮廓居中，统一将下沿对齐到 y = 202。
