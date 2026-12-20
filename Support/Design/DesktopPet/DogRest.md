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

## 生成提示词

```text
Use case: identity-preserve. Create a transparent PNG continuation sprite sheet for these two simple desktop puppy mascots. The first supplied image is the exact design and standing posture of the white Maltese, the second is the exact design and standing posture of the honey-peach golden retriever. Draw their new resting poses ONLY. Very wide horizontal 5:2 composition, TWO horizontal rows of FIVE separate sprites per row, exactly TEN dogs on one transparent sheet. All five sprites across the TOP ROW are the identical white puppy from the first reference, and all five across the BOTTOM ROW are the identical pale peach puppy with red collar from the second reference. Keep exactly the reference style: clean bold slightly hand-drawn black outline around a simple soft-colored shape, very small black dot eyes, small black nose joining a small W-shaped soft smile exactly as shown. White dog has fluffy rounded little ears, golden dog has long floppy ears. Keep their original proportions, no new details, no blush, no paw pads, no whiskers, no tongue. Both rows use the SAME order of five poses from left to right, always centered and looking STRAIGHT FORWARD. Column 1: transitioning from standing to sitting, feet firmly planted, knees start to bend, short arms move forward. Column 2: calmly seated on rear with little back legs stretched forward and front paws in lap, dot eyes open. Column 3: exact repeat of the seated sprite next to it with only the eyes now closed as two short curved lines. Column 4: lying flat on tummy with chin on two outstretched front paws on the floor, dot eyes open, looking relaxed, body behind the head. Column 5: exact repeat of the prone sprite next to it, sleeping with closed eyes as two short curved lines. The point of columns 2 and 3 and again 4 and 5 is a blink: each pair of adjacent sprites must be identical in size and silhouette. Maintain the same head width throughout the sequence and keep toes aligned on the same horizontal baseline within each row. Make the height decrease progressively as the puppy lowers its body. Position the individual full-body dogs on a precise invisible five by two grid with large even transparent gutters, plenty of clearance on all sides so none of the dogs touch. True transparent alpha background, no shadows, no divider lines, no labels, no drawings of floor, no text, no extras, no motion marks, no floating symbols and no scenery. Tight visual match to the supplied dog designs is essential.
```
