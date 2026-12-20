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

## 生成提示词

```text
Use case: identity-preserve. Create a new transparent PNG pixel-art desktop pet sprite sheet based exactly on the two supplied pixel-art characters. Draw ONLY the resting poses. Wide landscape format 2:1, exactly EIGHT full sprites, TWO rows, FOUR columns. All four at the TOP are the same silver-haired chibi robot-cat mascot from the first reference. All four at the BOTTOM are the same little golden brown tabby cat from the second reference. Use precise 16-bit Japanese RPG pixel art matching these reference designs at a native resolution of about 80 pixels per sprite. Crisp visible square pixel steps on the contours and all internal details, black one-pixel ink borders, clusters of flat color, dark-to-light pixel shading, no gradients. Keep identical heads and design features as the reference sprites. Preserve the first character's black round mechanical cat hood with two little cyan antennae, two triangular cat ears, pointy silver side fins, blue eyes, silver hair, black dress with blue trim, gloves and dark boots. Preserve the tabby's golden beige fur, three forehead stripes, cheek stripes, honey eyes, dark curled striped tail, cream chin, bib and paws. Straight-on frontal camera, both characters looking straight at the viewer with happy gentle smiles, no tears and no sadness. Same four poses in BOTH rows: column 1, resting seated on the floor in a comfy front-facing sitting pose, eyes open. Column 2, repeat that EXACT SITTING POSE except blinking with both eyes closed in a peaceful smile. Column 3, lying flat on tummy with chin on folded hands or front paws on floor facing viewer with eyes open and a cute smile, body visible behind the head and slightly to the right. Column 4, repeat that EXACT LYING POSE curling up to nap with both eyes closed. Each pair is a blink animation, perfectly matching silhouette and scale, only the eyes change. Each sprite has a fully visible body and all hair or tail contained inside its separate invisible square grid cell. Leave even transparent margins between sprites. Keep the same head width across each row. True transparent alpha, no ground, no text, no borders, no shadows, no props, no decorations, no floating symbols. Do not draw a standing pose. Both seated and lying characters stay fully clothed throughout. The most important thing is the exact same pixelated 16-bit aesthetic and character identities as shown in the references.
```
