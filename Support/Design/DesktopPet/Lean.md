# 坐下与趴下之间的前倾动作

使用内置 imagegen 工具，以项目里已有的五张角色图集为参考，每只宠物补绘一张撑地姿势。人物用双手撑地，小狗和狸花先放下前爪。原有五帧保持顺序，前倾放在动作条第六格。应用的 4 × 4 图集从零计数，前倾是第 15 帧。实际从坐下到趴下按 11 → 15 → 13 播放，起身时反向播放。

![全部内置宠物的休息和起身动作](AllResting.gif)

## 图集与落点

原图为 2172 × 724 的透明 PNG。用 Swift 和 Core Graphics 从左至右沿 x = 0、450、860、1260、1700、2172 切格，分别等比缩放，再依照透明度超过 50% 的轮廓对齐。表中偏移从 192 × 208 目标格的左上角开始计算，单位为像素。动作条均为 1152 × 208。

| 角色与最终动作条 | 缩放后尺寸 | 左上角偏移 (x, y) | 下沿 y | 原画与前五帧 |
| --- | --- | --- | --- | --- |
| [铃音](LingyinRest.png) | 164 × 265 | 11, −8 | 202 | [原创音乐少女](Lingyin.md) |
| [机械喵子](NyakoRest.png) | 167 × 294 | 16, −32 | 202 | [Nyakku，CC0](CatRest.md) |
| [小白](MalteseRest.png) | 160 × 289 | 20, −40 | 190 | [dogovo，CC0](DogRest.md) |
| [金毛](GoldenRest.png) | 178 × 293 | 4, −43 | 190 | [dogovo，CC0](DogRest.md) |
| [狸花](LihuaRest.png) | 213 × 327 | −6, −58 | 202 | [Nyakku，CC0](CatRest.md) |

其余 14 个角色的六帧动作条、原画来源、许可和提示词分组记录在[时雨咲夜等五个角色](SingerRest.md)、[杜言她等四个角色](StageRest.md)、[机器人、白狐与小花粉](CompanionRest.md)。完整图集可用[打包脚本](../../Scripts/pack-pet.swift)从原图和动作条重新生成。

## 生成提示词

```text
Use case: identity-preserve. A transparent sprite strip for the five supplied original desktop pet designs. Wide landscape 4:1 composition. Exactly FIVE isolated sprites in a SINGLE horizontal row on transparent alpha. Each reference shows a sequence from sitting to lying. Draw just ONE NEW IN-BETWEEN POSE for EACH mascot, in reference order. ALL FIVE are in the same pose halfway between sitting and lying down, facing viewer. Both hands or front paws planted on floor in front of the character, arms still straight, shoulders ABOVE hands, tummy still ABOVE floor, head is held up, knees under body extending slightly to viewer's right, rear legs tucked behind. Like starting to crawl on hands and knees. They are leaning forward and smiling, eyes open straight at viewer. Never upright, never lying flat. This is their intermediate action frame. Match each supplied character's exact face, costume, silhouette, color and individual art style. From left to right: (1) same anime chibi navy bob musician with light blue tips, yellow star clip, amber eyes and white and orange jacket and navy pants from first sheet, high-quality clean ink and cel shading exactly as in reference. (2) same pixel-art silver-haired robot cat girl with blue eyes, black hood with cyan piping, ears and two small antennae, low pigtails and gloves from second image, crisp 16 bit pixel art. (3) same simple rounded white little puppy with small ear tufts, black dot eyes, thick black outline, two paws on ground like third reference. (4) same pale peach golden retriever puppy with floppy ears, thin red collar, black dots and thick outlines of reference #4. (5) same golden brown tabby cat with curled striped tail, white paws, large eyes, cream chin, three forehead stripes and dark pixel art outlines from reference #5. Keep white dog white and opaque. All five drawn at the same scale, centered each in their own invisible grid box. Include entire body, generous transparent margins between all sprites, no shadows, no floor, no effects, no text or labels, no extra images or borders. This is a single row with five characters total, each unique, all on all fours with heads held up, both palms/paws on the ground.
```
