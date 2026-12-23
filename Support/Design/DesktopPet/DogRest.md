# 小白和金毛的休息动作

两只狗的原始角色与站姿来自 dogovo 的 [Maltese](https://github.com/dogovo/Codex-pets/blob/c534cfdba21d88c013d7e7b9661ca2307806398c/Maltese/spritesheet.png) 和 [Golden Retriever](https://github.com/dogovo/Codex-pets/blob/c534cfdba21d88c013d7e7b9661ca2307806398c/GoldenRetriever/spritesheet.png) 图集，按 [CC0 1.0](https://github.com/dogovo/Codex-pets/blob/c534cfdba21d88c013d7e7b9661ca2307806398c/LICENSE) 提供。

以项目中两只狗的待机和招手图集为参考，使用内置 imagegen 工具一次生成下列十帧。原图集里没有同一坐姿睁闭眼的成对画面。为保持眨眼时四肢和轮廓稳定，坐姿和趴姿各用同一次生成的两帧。

应用打包的完整图集为[小白](../../../inchspace/Assets.xcassets/PetMaltese.dataset/Maltese.png)和[金毛](../../../inchspace/Assets.xcassets/PetGolden.dataset/Golden.png)。下图展示每只狗的六帧休息动作，最后一格是后来补绘的[前倾撑地](Lean.md)。

![小白屈膝、坐下、坐着眨眼、趴下和睡觉](MalteseRest.png)

![金毛屈膝、坐下、坐着眨眼、趴下和睡觉](GoldenRest.png)

## 图集规格

生成的透明 PNG 大小为 1983 × 793。使用 Swift 和 Core Graphics 从左上角起切成两行五列，每格 396 × 396。第一行为小白，第二行为金毛。每格等比缩放并放入 192 × 208 的目标格，加入第六帧后合成两条 1152 × 208 的透明图。每帧透明度超过 50% 的轮廓下沿都位于 y = 190。下表记录前五帧缩放后的边长和左上角相对目标格的像素偏移。

| 姿势 | 小白边长 | 小白偏移 (x, y) | 金毛边长 | 金毛偏移 (x, y) |
| --- | --- | --- | --- | --- |
| 屈膝 | 207 | −17, −2 | 203 | −15, 8 |
| 坐下 | 203 | −15, 1 | 202 | −12, 9 |
| 坐着眨眼 | 203 | −9, 1 | 202 | −6, 9 |
| 趴下 | 208 | −4, −3 | 205 | −2, 8 |
| 趴着睡觉 | 208 | 4, −3 | 205 | 3, 8 |
