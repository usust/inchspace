# 铃音 · 桌面宠物图集

铃音是寸空间的原创音乐系桌面宠物。使用内置 imagegen 工具生成一张 1254 × 1254 的透明 PNG，九个姿势按三行三列排列。使用 Swift 和 Core Graphics 切格、等比缩放、对齐后，打包为[应用使用的透明图集](../../../inchspace/Assets.xcassets/PetLingyin.dataset/Lingyin.png)。耳机、眼镜、帽子和投影由应用绘制。

![铃音的待机、招手、坐下与趴下动作](../../../inchspace/Assets.xcassets/PetLingyin.dataset/Lingyin.png)

## 帧与锚点

原图每格 418 × 418。成品为 768 × 832，每格 192 × 208。两张图集均从左上角开始，按行从 0 编号。下表的偏移量为缩放后原图格左上角相对成品格左上角的像素位置。各帧以透明度超过 50% 的轮廓下沿为基准，对齐到 y = 202。第 15 帧另行[补绘前倾撑地动作](Lean.md)，在坐下和趴下之间播放。

| 成品帧 | 原图格 | 动作 | 等比缩放后边长 | 偏移量 (x, y) |
| --- | --- | --- | --- | --- |
| 0、1、4、5、6 | 0 | 站立，睁眼 | 205 | −7, 2 |
| 2、3 | 1 | 站立，眨眼 | 205 | −7, 2 |
| 7、9 | 2 | 抬手 | 205 | −7, 2 |
| 8 | 3 | 挥手 | 205 | −7, 2 |
| 10 | 4 | 屈膝 | 204 | −7, 6 |
| 11 | 5 | 坐着，睁眼 | 198 | −4, 9 |
| 12 | 6 | 坐着，闭眼 | 198 | −4, 9 |
| 13 | 7 | 趴着，睁眼 | 201 | −5, 36 |
| 14 | 8 | 趴着，闭眼 | 201 | −5, 37 |
| 15 | [休息条](LingyinRest.png)第 6 格 | 前倾撑地 | 见补绘记录 | 见补绘记录 |

## 生成提示词

```text
Use case: illustration-story. Asset type: production 2D desktop mascot sprite sheet, square, transparent PNG. Draw exactly NINE isolated full-body sprites, neatly arranged as a regular 3-column by 3-row grid. Every sprite depicts the SAME original chibi music performer, Lingyin. She has a rounded short midnight navy bob haircut with sky blue tips, one large sunny yellow five-point star barrette on the viewer's right, warm amber eyes with sparkling highlights and peach cheeks. White oversized bomber jacket with bright tangerine lining and cuffs, navy shirt bearing one golden musical note, loose dark navy pants and cute orange and white sneakers. Sweet, expressive, super-deformed two-head-tall proportions, rounded silhouette, clean dark bold outer ink contours, premium Japanese anime cel shading, high legibility as a tiny icon. Keep this design and head size perfectly consistent across all nine images. Straight-on orthographic camera. All faces forward, centered and level, same hair and costume colors throughout. Keep each sprite completely isolated with clear generous transparent gaps around it on all sides. Top row from left to right: 1. Stand upright, eyes open, smile, hands by sides. 2. Same standing pose blinking, both eyes shut, small smile. 3. Standing, eyes open, one hand on viewer's left raised to shoulder height in preparation to wave. Middle row: 4. Still standing waving a high open palm on viewer's left just beside the cheek, delighted smile. 5. Lowering into a squat, feet planted, knees bent, hands on knees. 6. Sitting on the floor looking up cheerfully, knees bent, hands resting in lap, soles of shoes visible. Bottom row: 7. Same seated pose with eyes closed in a peaceful smile, head slightly lowered. 8. Lying flat on tummy, chin resting on folded forearms on floor facing viewer with eyes open, both feet kicked up behind. 9. Same lying flat on tummy with eyes closed sleeping on arms, legs relaxed behind. All characters fully clothed. True transparent alpha including the floor, no background, no shadows, no grid lines or frames, absolutely no labels, text, letters, motion marks, props, floating symbols or decorations. No headphones, no long hair, no pigtails, no tie, no skirt. Match facial features, body scale, pose alignment and details rigidly across the grid. Keep each sprite entirely within its cell and do not crop anything.
```
