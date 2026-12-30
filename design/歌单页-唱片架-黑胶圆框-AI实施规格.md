# 取碟态「黑胶圆环」AI 修改方案（ArkTS 实施规格）

> 输入：`design/歌单页-唱片架-原型.html` 已完成并评审通过的取碟态样式（封面背后垫圆形黑胶唱片）。
> 目标：只改 `entry/src/main/ets/components/PlaylistShelf.ets`，把该视觉落到真机 ArkTS。
> 不改 `PlaylistsPage.ets` / `Index.ets` / 状态链 / 手势阈值；不新增图片资源、不加定时器。

---

## 1. 效果定义（对照 HTML）

取碟大图（`FlyCard`）期间，**方形封面背后对齐圆心垫一张圆形黑胶唱片**：

| 项 | 规格（vp，随大图边长 `s` 等比） | 原型对应 |
|---|---|---|
| 圆盘直径 | `1.28 × s`（即 `VINYL_RATIO`） | `.feature-vinyl{width:128%}` |
| 四周露出圆环 | 每边 `0.14 × s`（`s=236` 时约 33vp） | 同上 |
| 底色 | 径向渐变：中心偏上 `#3a3542` → 36% `#1d1a22` → 100% `#0b0a0e` | `radial-gradient(circle at 50% 36%, …)` |
| 反光 | 角度渐变（sweep）两道斜向高光：0°/190° 附近亮、其余透明，整体旋转 18° | `conic-gradient(from 18deg, …)` |
| 纹路 | 13 圈一明一暗同心圆（直径 80% → 98.8%，步进 1.6%），亮线 `rgba(255,255,255,.105)` / 暗线 `rgba(0,0,0,.62)`，线宽 1vp | `repeating-radial-gradient`（4vp 周期） |
| 倒角 / 边 | 外沿 1.5vp 亮描边 `rgba(255,255,255,.18)`；圆盘深色投影 `radius 24 / offsetY 14 / rgba(0,0,0,.9)` | `box-shadow: inset … + 0 22px 38px …` |
| 封面压胶投影 | 封面自身投影 `radius 14 / offsetX 2 / offsetY 6 / rgba(0,0,0,.62)`，落在黑胶上 | `.feature.is-open .feature-art{box-shadow:…}` |
| 层级 | 黑胶在封面**之下**（先绘制），封面在上；黑胶不接收点击/手势 | `z-index:-1` + 圆盘 `pointer-events:none` |

**与原型的有意差异（不需要补）**：
- 原型圆盘有 `opacity 0→1 / scale .86→1` 入场与 `vinylSpin 26s` 旋转；ArkTS 版**随 FLIP 的 `flyW` 从脊背宽度一路长到 1.28s**，视觉上已经是「随封面一起抽出来」，不做额外入场动画；旋转列为可选 P1（§6），默认**不做**。
- 点击圆环露出的那截（方封面外、圆盘内）与原型一致，会落到遮罩 → 收碟；圆盘本身 `hitTestBehavior(None)`，不吞事件。

---

## 2. 改动清单

| 文件 | 改动 |
|---|---|
| `entry/src/main/ets/components/PlaylistShelf.ets` | ① 顶部常量区加 3 个常量；② 改 `featureTargetY()`；③ 改 `FlyCard()`：根 Stack 内加 `VinylDisc` 子节点 + 封面包一层带投影的 `Stack`；④ 新增 `@Builder VinylDisc()` |
| 其它文件 | **不改** |

---

## 3. 常量（放到 `PlaylistShelf.ets` 顶部常量区，`FEATURE_MAX_VP` 之后）

```ts
/** 取碟黑胶圆盘直径 / 封面边长；四周露出的圆环宽 = (1.28 - 1) / 2 = 0.14 × 封面边长 */
const VINYL_RATIO: number = 1.28;
const VINYL_RIM: number = 0.14;
/** 黑胶同心纹路（相对圆盘直径的百分比；偶数亮线 / 奇数暗线；只画封面挡不住的 80%~98.8% 环带） */
const VINYL_RINGS: string[] = [
  '80%', '81.6%', '83.2%', '84.8%', '86.4%', '88%',
  '89.6%', '91.2%', '92.8%', '94.4%', '96%', '97.6%', '98.8%'
];
```

---

## 4. 目标位置：给圆环让位

现状（`PlaylistShelf.ets` 约 337 行）：

```ts
private featureTargetY(s: number): number {
  return this.barHeight + Math.max(8, Math.round((this.rackZoneH - s) * 0.30));
}
```

改为（对应原型 `TARGET.y: 22 → 34`，保证圆盘顶边不压进标题栏，至少留 4vp 呼吸；同时 `Math.max` 多参数在 ArkTS 合法）：

```ts
/** 大图目标纵坐标：架子区偏上落位；上方至少让出黑胶圆环 + 4vp */
private featureTargetY(s: number): number {
  const rim: number = Math.ceil(s * VINYL_RIM);
  return this.barHeight + Math.max(8, Math.round((this.rackZoneH - s) * 0.30), rim + 4);
}
```

数值自检（两种极端屏都要成立）：

| 场景 | `s` | `rackZoneH` | 偏移（减 `barHeight`） | 圆盘底 = 偏移 + `1.14s` | 要求 ≤ `rackZoneH` |
|---|---|---|---|---|---|
| 横屏矮窗（230vp 下限） | ≈161 | 230 | 27（`rim+4` 生效） | 210.5 | ✓ |
| 竖屏常规 | ≈226 | 360 | 40 | 297.6 | ✓ |
| 竖屏高屏 | 236 | 420 | 55 | 324.0 | ✓ |

---

## 5. 组件改造：`FlyCard` + 新增 `VinylDisc`

### 5.1 `FlyCard()`（约 895–942 行）

**改前**：

```ts
@Builder
FlyCard(): void {
  Stack() {
    CoverImage({ url: this.flyCoverUrl(), fillParent: true, imgRadius: 10, altText: '' })
  }
  .width(this.flyW)
  .height(this.flyH)
  .position({ x: this.flyX, y: this.flyY })
  // …translate / rotate / opacity / shadow / zIndex / onClick / gesture 不变
}
```

**改后**（根 Stack 显式居中；`VinylDisc` 是第一个子节点，先画 → 在下层；封面包一层 `Stack` 承接落在黑胶上的投影）：

```ts
@Builder
FlyCard(): void {
  Stack({ alignContent: Alignment.Center }) {
    // ① 黑胶圆盘：垫在封面背后（先绘制 = 在下层；直径 = 封面宽 × 1.28）
    this.VinylDisc()
    // ② 封面：外层 Stack 负责圆角投影（落在黑胶上）；CoverImage 自身不变
    Stack() {
      CoverImage({
        url: this.flyCoverUrl(),
        fillParent: true,
        imgRadius: 10,
        altText: ''
      })
    }
    .width('100%')
    .height('100%')
    .borderRadius(10)
    .shadow({ radius: 14, color: 'rgba(0, 0, 0, 0.62)', offsetX: 2, offsetY: 6 })
  }
  .width(this.flyW)
  .height(this.flyH)
  .position({ x: this.flyX, y: this.flyY })
  .translate({ x: this.dragDx * 0.82, y: this.dragDy * 0.4 })
  .rotate({
    y: 1,
    angle: this.flyRot + this.dragDx * 0.035,
    centerX: '50%',
    centerY: '50%',
    perspective: 900
  })
  // 拖动跟手透明度（保持原表达式不变，直接读 dragDx/dragDy）
  .opacity(Math.max(0.5, 1 - Math.min(0.45, Math.abs(this.dragDx) / 620 + Math.max(0, -this.dragDy) / 420)))
  .shadow({ radius: 30, color: 'rgba(0, 0, 0, 0.55)', offsetX: 0, offsetY: 18 })
  .zIndex(30)
  .onClick((): void => {
    if (Date.now() < this.suppressTapUntil) {
      return;
    }
    this.openSelected();
  })
  .gesture(
    PanGesture({ fingers: 1, direction: PanDirection.All, distance: 5 })
      .onActionStart((): void => {
        this.onPanStart();
      })
      .onActionUpdate((event: GestureEvent): void => {
        this.onPanUpdate(event);
      })
      .onActionEnd((): void => {
        this.onPanEnd();
      })
      .onActionCancel((): void => {
        this.springBack();
      })
  )
}
```

要点：

- 根 Stack **不加** `.clip(true)` —— 圆盘比根大 28%，靠子节点溢出绘制露出圆环；ArkUI 默认不裁剪。
- 根 Stack 原来的 `.shadow(radius 30…)` 保留即可（它画在子节点下面，不会盖到黑胶上；取碟展开后的「封面压黑胶」投影由内层封面 Stack 负责）。
- 圆盘的所有几何都从 `this.flyW` 推导，FLIP 期间 `flyW` 在 `animateTo(360ms)` 里逐帧变化 → 圆盘自动跟封面同心缩放，无需任何额外状态或动画。

### 5.2 新增 `@Builder VinylDisc()`（放在 `FlyCard()` 之前）

```ts
  /**
   * 取碟态黑胶圆盘：径向底色 + 角度反光 + 同心纹路 + 亮边 + 投影。
   * 尺寸完全由 flyW 推导（直径 = flyW × VINYL_RATIO），与 FlyCard 同帧缩放；
   * 只负责视觉，hitTestBehavior(None) 不抢点击/手势。
   */
  @Builder
  VinylDisc(): void {
    Stack({ alignContent: Alignment.Center }) {
      // 斜向高光（角度渐变）：两道主反光 + 两道弱反光，透明段留黑
      Column()
        .width('100%')
        .height('100%')
        .borderRadius('50%')
        .sweepGradient({
          center: ['50%', '50%'],
          start: 0,
          end: 360,
          rotation: 18,
          colors: [
            ['rgba(255, 255, 255, 0.26)', 0.0],
            ['rgba(255, 255, 255, 0)', 0.09],
            ['rgba(255, 255, 255, 0.13)', 0.24],
            ['rgba(255, 255, 255, 0)', 0.33],
            ['rgba(255, 255, 255, 0.22)', 0.53],
            ['rgba(255, 255, 255, 0)', 0.62],
            ['rgba(255, 255, 255, 0.11)', 0.795],
            ['rgba(255, 255, 255, 0)', 0.885],
            ['rgba(255, 255, 255, 0.26)', 1.0]
          ]
        })
      // 同心纹路：一明一暗交替；只覆盖 80%~98.8%，中心被封面遮住不需要画
      ForEach(VINYL_RINGS, (pct: string, i: number): void => {
        Column()
          .width(pct)
          .height(pct)
          .borderRadius('50%')
          .border({
            width: 1,
            color: i % 2 === 0 ? 'rgba(255, 255, 255, 0.105)' : 'rgba(0, 0, 0, 0.62)'
          })
      }, (pct: string, i: number): string => `${i}_${pct}`)
    }
    .id('pl_vinyl_disc')
    .width(this.flyW * VINYL_RATIO)
    .height(this.flyW * VINYL_RATIO)
    .borderRadius('50%')
    .radialGradient({
      center: ['50%', '36%'],
      radius: '72%',
      colors: [
        ['#3a3542', 0.0],
        ['#1d1a22', 0.36],
        ['#0b0a0e', 1.0]
      ]
    })
    .border({ width: 1.5, color: 'rgba(255, 255, 255, 0.18)' })
    .shadow({ radius: 24, color: 'rgba(0, 0, 0, 0.9)', offsetX: 0, offsetY: 14 })
    .hitTestBehavior(HitTestMode.None)
  }
```

实现依据 / 注意点：

- `radialGradient`、`sweepGradient` 是 ArkUI 通用属性（API 7+ / 12+），本工程已用 `radialGradient`（`ShimmerProgressBar.ets`）；`sweepGradient` 参数为 `{ center, start, end, rotation, colors }`。
- `radialGradient` 的 `radius: '72%'` 配合 `center: ['50%','36%']`，底边两角超出半径后落最后一色 `#0b0a0e`，与 CSS 一致。
- 纹路用「一明一暗 1vp 描边空 `Column`」叠同心圆实现（ArkUI 无 `repeating-radial-gradient`）；`width/height` 用百分比、`borderRadius('50%')` 已是本工程既有写法（`CoverDiscComponent.ets`）。
- 响应式依赖：`this.flyW` 是 `@Local`，`.width(this.flyW * VINYL_RATIO)` 是「表达式里直接访问」→ FLIP 动画期间逐帧刷新（遵循本文件 V2 约定，不要把 `flyW` 藏进普通方法调用）。
- `.id('pl_vinyl_disc')` 为验证用：`uitest dumpLayout` 里可直接看圆盘 bounds（宽高应 = 封面 × 1.28 且与封面同心）。
- 不设 `opacity / scale` 状态：取碟时圆盘从脊背宽度的 `1.28 × 17vp` 起随封套一起长到 `1.28s`，收碟时随封套缩回脊背一起消失（`flyShown=false` 卸载），不需要额外淡入淡出，也避免 `.animation()` 与外层 `animateTo` 时长打架。

---

## 6. 可选 P1：圆盘高光慢转（默认不做）

只有评审明确要「唱片在转」才加；影响面：`PlaylistShelf.ets` + 一行 import。

1. 顶部 import：`import { DECORATIVE_ANIM_FRAME_RATE } from '../common/constants/InteractionConstants';`
2. 常量：`const VINYL_SPIN_MS: number = 26000;`
3. 状态：`@Local vinylSpin: number = 0;`（只转 sweep 反光层，纹路圆环静止，与 CSS 版一致）
4. 把 `VinylDisc` 里的 sweep `Column` 包进一个 `Stack` 并加 `.rotate({ angle: this.vinylSpin })`（转的是 sweep 层，圆环仍留在外层不动）
5. `expandFrom()` 里 `this.flyShown = true;` 之后调用 `this.startVinylSpin()`；`deselect()` / `switchTo()` 开头调用 `this.stopVinylSpin()`：

```ts
/** 起转（参考 PulseDotProgressBar.startBreathe）：先瞬时归零再无限线性循环 */
private startVinylSpin(): void {
  this.getUIContext().animateTo({ duration: 0 }, (): void => {
    this.vinylSpin = 0;
  });
  this.getUIContext().animateTo({
    duration: VINYL_SPIN_MS,
    curve: Curve.Linear,
    iterations: -1,
    expectedFrameRateRange: DECORATIVE_ANIM_FRAME_RATE
  }, (): void => {
    this.vinylSpin = 360;
  });
}

private stopVinylSpin(): void {
  this.getUIContext().animateTo({ duration: 0 }, (): void => {
    this.vinylSpin = 0;
  });
}
```

风险：`iterations:-1` 会在取碟期间持续占渲染帧（已限制 30fps 装饰帧率，负载可控）；如果评审不要求动效，**不加这一段**。

---

## 7. 验收清单

### 视觉 / 几何
- [ ] 点任意脊背取碟：圆盘居中垫在封面后，四周露出约 `0.14 × 封面边长` 的黑色圆环（`s=236` 时单边约 33vp；横屏矮屏 `s≈161` 时约 23vp）。
- [ ] 圆盘上可辨：径向深灰底 + 两道斜向高光 + 明暗相间的同心圆纹路（≥8 圈）+ 外沿一圈细亮边 + 圆盘投影；**不是**纯黑块。
- [ ] 封面四边投影落在黑胶上，封面与圆盘层次清楚；圆盘顶边不压标题栏（`featureTargetY` 生效），底边不越过架子区（不盖信息区）。
- [ ] 深色封面（深夜单曲循环）与浅色封面（Lo-fi 自习室）都好看；浅色主题下圆环仍是黑胶质感。
- [ ] 未取碟的唱片架 / 封面墙 / 列表视图完全不受影响（圆盘只在 `flyShown` 时存在）。

### 交互
- [ ] 取碟：圆盘随封面从脊背位置一起放大，飞行途中始终与封面同心、不闪烁（360ms 内无尺寸跳变）。
- [ ] 横向拖拽：圆盘跟手平移 / 随封面一起 Y 轴倾斜 / 透明度同步下降；松手回弹或换碟正常。
- [ ] 换碟（左右滑过阈值）：旧封套收回时圆盘跟着缩回，新封套再抽出，**不残留**上一张的圆盘。
- [ ] 上滑进入详情 / 点封面 / 点「打开歌单」/ 点「播放全部」/ 点遮罩收碟：圆盘随 FlyCard 一起卸载或缩回，**不闪现**在架子或详情页。
- [ ] 点击圆环露出的部分：按遮罩处理 → 收碟（与原型一致）；点击封面仍是打开歌单；拖拽起点在圆环上不触发手势（不阻断、不误触）。
- [ ] 取碟后切「列表」视图 / 进多选 / 删掉当前歌单选（`playlists` 变）：组件卸载或被 `@Monitor` 强收，无报错、圆盘不残留。

### 构建 / 日志
- [ ] `assembleHap` 成功（注意还原临时 x86_64 配置，见 `.workbuddy/memory/2026-12-29.md`）。
- [ ] 模拟器 / 真机跑一遍无 `JSERROR`、无新增 ArkTS 警告（`sweepGradient` / `radialGradient` 参数类型检查通过）。

---

## 8. 验证步骤（模拟器 x86_64，`127.0.0.1:5555`）

> 装机前：`entry/build-profile.json5` 临时 `abiFilters: ["arm64-v8a","x86_64"]` + `napiLibFilterOption.excludes: []`，验证完**还原**。

```bash
export MSYS_NO_PATHCONV=1
HDC="E:/Program Files/Huawei/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe"
# 1) 构建（见 memory 中的 hvigor 命令）→ 装机 → 启动
"$HDC" -t 127.0.0.1:5555 install -r entry/build/default/outputs/default/entry-default-signed.hap
"$HDC" -t 127.0.0.1:5555 shell "aa force-stop com.chai.bilimusic; aa start -a EntryAbility -b com.chai.bilimusic -m entry"
# 2) 进歌单页 → 取碟（点击脊背）→ 导出布局，检查 pl_vinyl_disc
"$HDC" -t 127.0.0.1:5555 shell "uitest uiInput click 1220 1700; sleep 2; uitest uiInput click 1373 550; sleep 2"
"$HDC" -t 127.0.0.1:5555 shell "uitest dumpLayout -p /data/local/tmp/x.json; cat /data/local/tmp/x.json" > shot_layout.json
# 期望：存在 id=pl_vinyl_disc 的 Stack，bounds 宽高 = FlyCard 的 1.28 倍，中心点与 FlyCard 相同
# 3) 截图看肉眼效果（recv 被拦时走 base64）
"$HDC" -t 127.0.0.1:5555 shell "uitest screenCap -p /data/local/tmp/s.jpeg; base64 /data/local/tmp/s.jpeg" > shot.b64
```

- 必测数据：空歌单（曲目数「空」）/ 深色封面 / 浅色封面各取一次；横屏矮窗与竖屏各截一张。
- 交互回归：拖拽换碟、上滑进详情、点遮罩收碟、切列表再切回唱片架、删掉正在看的那张歌单。
- 错误检查：`"$HDC" shell "hilog -D | grep -iE 'JSERROR|Error message' | tail"`。

---

## 9. 备选方案 B（仅当纯组件方案效果不达标时再用）

如果真机上 `sweepGradient` 的反光过渡或 13 圈描边达不到原型的「花纹质感 / 性能」：

1. 用无头 Edge 打开原型 `#p5`，截出圆盘区域导出一张 512×512 透明 PNG/WebP（圆盘外径占满画布，纹路 + 高光烘焙在图里）→ 放 `entry/src/main/resources/base/media/pl_vinyl_disc.png`；
2. `VinylDisc` 简化为：
   ```ts
   Image($r('app.media.pl_vinyl_disc'))
     .width(this.flyW * VINYL_RATIO)
     .height(this.flyW * VINYL_RATIO)
     .objectFit(ImageFit.Contain)
     .interpolation(ImageInterpolation.High)
     .shadow({ radius: 24, color: 'rgba(0, 0, 0, 0.9)', offsetX: 0, offsetY: 14 })
     .hitTestBehavior(HitTestMode.None)
   ```
3. 其余（`featureTargetY`、封面投影、层级）与方案 A 完全一致；P1 慢转直接对 `Image` 加 `.rotate({ angle: this.vinylSpin })`。
4. 成本：多一张 ~30–60KB 资源；收益：视觉与原型 1:1、少 14 个节点。

---

## 10. 改动完成后的回滚

- 删除 `VinylDisc` builder 与 `FlyCard` 里的 `this.VinylDisc()`、恢复单 `CoverImage` 子节点；
- `featureTargetY` 还原为 `this.barHeight + Math.max(8, Math.round((this.rackZoneH - s) * 0.30))`；
- 删除 §3 三个常量（及 §6 的 import / 状态 / 方法，如加了的话）。
