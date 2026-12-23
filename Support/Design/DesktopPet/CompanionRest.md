# 小鲁、小黄、小瑞、白狐和小花粉的休息动作

五张透明 PNG 各含六格，每格 192 × 208 像素。按存储顺序依次为屈膝、坐下、坐着眨眼、趴下、趴睡和前倾。播放坐下再趴睡的动作时，前倾放在坐下与趴下之间。起身时反向播放。

| 角色 | 六帧动作条 | 形象与原始图集 | 许可 | 用于屈膝的帧 |
| --- | --- | --- | --- | --- |
| 小鲁 | [RupetRest.png](RupetRest.png) | ruvnet 的 [ruPet](https://github.com/ruvnet/ruPet/blob/ec2737995cdf74ef28a59ddd6d38e1c721fe0636/spritesheet.webp) | [MIT](https://github.com/ruvnet/ruPet/blob/ec2737995cdf74ef28a59ddd6d38e1c721fe0636/LICENSE) | 原图第 5 行第 1 列 |
| 小黄 | [RobotRest.png](RobotRest.png) | KanadeK 的 [RobotExpressive](https://github.com/KanadeK/robot-expressive-codex-pet/blob/3e8c5cf7a1988e304e04b00da8dbdc4024059177/pet/spritesheet.webp)，Tomás Laulhé 制作模型，Don McCurdy 修改 | [CC0 1.0](https://github.com/KanadeK/robot-expressive-codex-pet/blob/3e8c5cf7a1988e304e04b00da8dbdc4024059177/ASSET_LICENSE.md) | 原图第 5 行第 1 列 |
| 小瑞 | [ReachyRest.png](ReachyRest.png) | mattt 的 [Reachy Mini](https://github.com/mattt/pollen-codex-pets/blob/229c21872fe90ca87fe4949b244341c3cd54fdeb/Pets/reachy-mini/spritesheet.webp)，Clément Plays 为 Pollen Robotics 制作模型与骨骼 | [Apache 2.0](https://github.com/mattt/pollen-codex-pets/blob/229c21872fe90ca87fe4949b244341c3cd54fdeb/ThirdParty/reachy-mini-LICENSE.txt) | 原图第 6 行第 3 列 |
| 白狐 | [WoogiRest.png](WoogiRest.png) | Kwangnam Yu (phykn) 的 [Woogi](https://github.com/phykn/woogi/blob/02c45e8df785c7a349633d7f408bb8758392e667/pets/woogi/spritesheet.png) | [MIT](https://github.com/phykn/woogi/blob/02c45e8df785c7a349633d7f408bb8758392e667/LICENSE) | 原图第 5 行第 5 列 |
| 小花粉 | [PolinRest.png](PolinRest.png) | Jose Oteros 的 [Polín](https://github.com/Oteros/polin-codex-pet/blob/21793d87b80cad94bece37bbab56f1c8a0a95187/dist/polin/spritesheet.webp) | [CC0 1.0](https://github.com/Oteros/polin-codex-pet/blob/21793d87b80cad94bece37bbab56f1c8a0a95187/LICENSE) | 补绘第 1 行第 1 列 |

Reachy Mini © 2025 Pollen Robotics. Modified by InchSpace. 小瑞的首帧从原图裁出并重新对齐，其余五帧依照原形象补绘，用机身收起、天线放平和镜头闭合表现休息。完整许可和署名见[桌面宠物许可](../../../inchspace/DesktopPet/DesktopPetLicenses.txt)。

## 制作与校验

每只角色均以项目原有的 960 × 416 待机和招手图集为参考，用内置 imagegen 分别补绘，得到五张 1536 × 1024 透明 PNG。每张按两行三列切成 512 × 512 的方格，按从左至右、从上到下的顺序取图。除表中注明的原帧，动作条的帧序号与补绘方格一一对应。小黄原图倒地时面部被遮住，新画面改为正面伏在双臂上。小花粉原图的屈膝动作低头幅度较大，接坐姿时视线会短暂回升，因此六格均使用同组补绘。

用 Swift 和 Core Graphics 清理补绘透明区内的微弱底色，按待机时的头宽和落地位置排版。每对眨眼帧共用睁眼时的身体，闭眼帧只取同姿势补绘中的眼部区域，保持眼睛以外的轮廓不动。下表给出每张源格放入目标格时的像素尺寸与左上角偏移，坐姿和趴姿各自的睁闭眼共用同一组参数。行列序号从 1 开始，像素坐标从 0 开始。

| 角色 | 屈膝 | 坐下与眨眼 | 趴下与睡觉 | 前倾 |
| --- | --- | --- | --- | --- |
| 小鲁 | 172 × 187 (11, 21) | 197 × 192 (−2, 22) | 197 × 197 (−7, 44) | 197 × 188 (18, 44) |
| 小黄 | 192 × 208 (0, 1) | 123 × 115 (34, 88) | 121 × 121 (33, 99) | 121 × 113 (41, 105) |
| 小瑞 | 192 × 208 (1, 1) | 220 × 220 (−11, −6) | 214 × 224 (−20, 13) | 214 × 222 (2, 16) |
| 白狐 | 192 × 223 (−3, −14) | 195 × 176 (0, 34) | 195 × 195 (−2, 45) | 195 × 207 (12, 35) |
| 小花粉 | 245 × 230 (−29, −8) | 225 × 208 (−16, 13) | 224 × 215 (−18, 23) | 231 × 202 (−15, 27) |

每条成品为 1152 × 208 像素。按 alpha 大于 127 的轮廓测量，30 帧的下沿均落在目标基线上，小黄为 y = 193，其余为 y = 202。十对睁闭眼帧的 alpha 通道逐像素一致。耳机与墨镜使用项目的 SwiftUI 组件在原显示比例下检查，小黄按 1.85 倍显示，白狐按 1.11 倍显示。
