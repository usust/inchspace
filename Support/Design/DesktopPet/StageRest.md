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

## 生成提示词

### 杜言她

```text
Use case: identity-preserve. Create ONE 1536×1024 transparent PNG sprite sheet, exactly 3 columns, 2 rows, 6 isolated full-body poses of the SAME brunette character in the provided image. The input is the identity and drawing reference. Copy her exact face, slender proportions (a head is a little over one third of her standing height), warm brown irises, small smile, light blue open knit cardigan, white top, long flowing chestnut brown hair, small white bow behind her right ear at picture left, drop pearl earrings, modest cream pleated skirt, white ankle socks, cream Mary Janes. Retain her clean delicate thin dark outlines, subtle warm cel shading, same refined anime style. No redesign. All poses front view smiling gently, head level. Top row left to right: 1) Half squatting part way down from standing with both knees flexed, feet planted, hands by knees. 2) Seated upright on the floor, feet tucked together slightly to right side of picture, skirt neatly covering knees, hands in lap, eyes OPEN. 3) Exact duplicate of pose 2 including the folds and hair, except both eyes gently shut as a blink. Bottom row left to right: 4) Resting fully prone on her stomach, chin resting on folded forearms at floor level, eyes open facing viewer, feet stretched behind her toward picture right. 5) EXACT same low prone pose as 4, hair on floor, but both eyes gently closed asleep. 6) In-between key pose, from seated to prone, propped halfway up on extended arms with both palms flat on floor, knees tucked behind to picture right, her head halfway from seated to prone height, eyes open. In every frame the head must stay the same size, around 174 pixels wide in each 512 square. Whole body and all hair, shoes visible, never cropped. Each pose centered in a separate evenly spaced invisible square, aligned at bottom of cell with clear margin on all sides and wide transparent gutters. No words, no letters, no lines, no grid, no props, no shadows, no ground plane, no white outline, no hearts, no sleep symbols. Genuine transparent background.
```

### 水蓝法师

```text
Use case: identity-preserve. ONE 1536×1024 true transparent PNG sprite sheet of the exact tiny pixel mage from this reference. EXACTLY 3 columns by 2 rows, 6 individual full-body pixel sprites. Preserve reference's native low-res retro pixel art, strong stepped pixels and thin black pixel outline, simple two-tone shadows, flat navy blue, white, gold and light blue. Same blue eyes, tiny face, sky-blue hair and side ponytail to picture left, oversized pointed navy witch hat drooping to picture left with small single blue gem on gold band, navy blue gold-trim cape, white chest bow, navy boots. Keep her matching thin gold staff and its small blue jewel, set along the right side of each pose. Matched sizes, head and hat same scale in every cell, hat brim spans 70% of each invisible 512 square. Top row left to right: 1. Crouching part way from standing to sitting, knees bent, eyes open, bracing with staff. 2. Seated upright on floor, both tiny boots sticking out in front, looking forward with eyes OPEN, staff leaning slightly at right. 3. Exact copy of seated pose 2, but both eyes fully closed in a blink. Bottom row left to right: 4. Lying flat on belly with chin resting on folded hands on the ground, eyes OPEN, facing viewer with body extending behind toward picture right, staff laid flat beside her. Both eyes visible under the hat. 5. Exactly the same low prone pose but BOTH EYES CLOSED, asleep. 6. Halfway from sitting to lying down with palms planted on floor, leaning on her outstretched arms while still holding her head up halfway, eyes open, knees bent behind toward the right, staff beside her. Strict 3×2 evenly spaced layout. Each sprite stands on bottom of its own square, with clear transparent padding. Every hat tip, hand, foot and staff entirely inside cell, well separated, NO OVERLAP. No regular illustration or 3D, pure pixel art. No background, no panels, no grid lines, no text, no shadows, no ground, no glow, no motion marks or effects, no sleep symbols, no duplicate character per cell.
```

### Iris

```text
Use case: identity-preserve. Make ONE transparent PNG sprite sheet, 1536×1024 exactly 3 columns × 2 rows. This supplied image is a collection of front views showing a woman in a black framed computer interface. Draw SIX new images of this EXACT cyberpunk woman at her laptop, each inside the SAME tall black beveled frame with its three tiny colored dots at top-left, cyan inlay on left edge, purple inlay on right, nearly black interior, identical position of black laptop at bottom-left and small black coffee mug bottom-right. All SIX frames absolutely identical sizes, width ≈78 percent of the frame's height, fixed, straight, same perspective, fully visible and separated by clear transparent gaps. Only her pose inside each panel changes. Match exactly original fine dark outlines with vivid purple, cyan, magenta on black anime cel-shading, short black hair with blue and magenta streaks, purple X hairpins on viewer right, blue eyes, choker and oversized purple jacket over black shirt. Keep the same small head size and proportions as the source image. Character faces viewer. Top row left: 1) lowering her raised hand to the desk, looking forward. Top middle 2) sitting upright comfortably with hands on keyboard, blue eyes open. Top right 3) IDENTICAL to 2, but with both eyes closed in a smiling blink. Bottom left 4) resting on the desk, both forearms folded across the bottom console, head laid LOW down on her folded sleeves near the bottom of the window between laptop and mug, eyes OPEN, looking at us. Leave dark space above her head. Bottom middle 5) exactly same pose as 4 on folded arms but both eyes closed, asleep with chin resting on her arms. Bottom right 6) halfway between 2 and 4, leaning forward halfway toward the desk with elbows down, forearms crossed, face above her forearms, eyes open, preparing to lay her chin on sleeves. Faces readable in all cells. 6 ISOLATED COMPLETE PORTRAIT WINDOWS, uniform 3×2 contact sheet. No new props, no words or letters, no floating symbols, no hearts, no stars, no extra border, no drop shadows, genuine transparent background outside the 6 windows. Never crop the frames.
```

### Basstt

```text
Use case: identity-preserve. Create ONE 1536×1024 transparent sprite atlas, EXACTLY 3 columns by 2 rows. Six drawings of the SAME fluffy anthropomorphic gray feline from this reference. Match the reference character precisely, especially the small round pale wire glasses, viewer-left red eye, viewer-right purple eye, pleased little cat smile, tall fluffy silver cat ears, silver-gray layered mane, tiny cream blouse and pendant, black shorts trimmed in white fluff, gray paws with charcoal tips and long thick cream-tipped fluffy tail curling to picture right. Same proportions as source, same hand-inked fine dark outlines and subtle pastel gray watercolor, no redesign. Front view, looking at viewer. Top row from left: 1) Half squatting down from standing with bent knees, paws lightly resting by knees, toes on ground, eyes open. 2) Sitting upright comfortably on ground with front paws on lap and two hind paws stretched out toward viewer, eyes OPEN. 3) Exact duplicate of frame 2, only eyes change to closed relaxed blink. Bottom row from left: 4) Lying fully prone belly-down, chin low on folded front paws on ground, body, tail and hind paws trailing behind toward picture right, eyes OPEN. 5) EXACTLY the same prone silhouette but both eyes closed sleeping. 6) The transitional pose of leaning halfway down from sitting to prone: both forepaws on ground at end of straight forelegs holding head and chest halfway up, feet tucked behind toward picture right, eyes OPEN. Keep glasses on for all poses. Maintain same head scale and appearance throughout, head about 225 pixels wide in each 512 square. All 6 full sprites completely visible, with complete tail, feet and ears and clear transparent margins from all other sprites, bottom aligned in even square cells. True transparent background, absolutely no text, no hearts, no floating symbols, no grid, no labels, no floor, no shadows, no props or motion lines.
```
