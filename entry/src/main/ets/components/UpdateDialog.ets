/**
 * 应用内更新弹窗（UpdateDialog）：发现新版本时展示版本说明，应用内下载
 * HAP 安装包并引导安装。
 *
 * 数据通道：AppStorage 的 STORE_UPDATE_INFO（写入方 service/AppUpdater.ets
 * 的自动 / 手动检查，null = 关闭）—— 设置页手动检查与启动自动检查同一通道。
 * 本组件 UpdateDialogHost 挂 `Index.ets` 根部（与 WhatsNewDialogHost 同级），
 * @StorageProp @Watch 订阅：非 null 开弹窗、null 关弹窗。
 *
 * 弹窗框架与 components/WhatsNewDialog.ets 同款（细节坑见该文件头注释）：
 *   · 官方 `CustomContentDialog` + `CustomDialogController`
 *     （promptAction.openCustomDialog 会闪退，禁用）；
 *   · controller 必须是 @Component 成员（模块级 controller 编译过但永不显示），
 *     每次打开前按当次槽值重建（faqs-arkui-555）；
 *   · 按钮区**不放 CustomContentDialog 的 buttons 槽**（构造参数定格，无法随
 *     下载态切换），全部并入 contentBuilder 内经 @State 驱动 ——
 *     idle（说明 + 下载/跳转）→ downloading（进度 + 取消）→ done（引导安装）
 *     / error（重试）四态。
 *
 * 下载逻辑在 service/AppUpdater.ets（downloadUpdateHap），本组件只注入
 * 进度与取消回调。下载优先落公共 Download/BiliMusic，HarmonyOS 第三方应用
 * 无自装权限，完成态引导用户到文件管理器点击 HAP 安装（同签名证书可覆盖安装）。
 */

import { CustomContentDialog } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { STORE_UPDATE_INFO } from '../common/Constants';
import { UpdateInfo, UpdateDownloadCallbacks, downloadUpdateHap } from '../service/AppUpdater';
import { stripHtmlTags } from '../utils/TextUtil';
import { ToastState } from '../common/state/ToastState';
import { ThemeState } from '../common/state/ThemeState';

const TAG: string = '[UpdateDialog]';

/** 更新说明可滚动区域的最大高度（vp）：说明长时滚动、短时自适应收缩 */
const UPDATE_BODY_MAX_HEIGHT: number = 300;

/** 公共用户目录前缀（落盘路径以此为前缀时文案给相对路径） */
const PUBLIC_ROOT_PREFIX: string = '/storage/Users/currentUser/';

/** 下载状态：说明态（可发起下载） */
const DL_STATE_IDLE: string = 'idle';
/** 下载中 */
const DL_STATE_DOWNLOADING: string = 'downloading';
/** 下载完成（引导安装） */
const DL_STATE_DONE: string = 'done';
/** 下载失败（可重试） */
const DL_STATE_ERROR: string = 'error';

/**
 * 弹窗宿主：**唯一持有 CustomDialogController 的地方**。挂 `Index.ets` 根部，
 * 不渲染任何内容；@StorageProp 订阅 STORE_UPDATE_INFO 驱动开/关。
 */
@ComponentV2
export struct UpdateDialogHost {
  toast: ToastState = ToastState.instance();
  theme: ThemeState = ThemeState.instance();
  /** 更新信息（null = 关闭弹窗）；写入方 AppUpdater（STORE_UPDATE_INFO），StoreSync 镜像后 @SyncMonitor 驱动开关 */
  @Computed
  get updateInfo(): UpdateInfo | null {
    return this.toast.updateDialogInfo;
  }
  /** 主题色（按钮主色，与全局 8 色主题同步） */
  @Computed
  get themePrimary(): string {
    return this.theme.themePrimary;
  }
  /** 下载状态（DL_STATE_*，见常量注释） */
  @Local dlState: string = DL_STATE_IDLE;
  /** 已下载字节（进度条分子） */
  @Local received: number = 0;
  /** 总字节（0 = 未知，进度条转圈） */
  @Local total: number = 0;
  /** 下载失败文案（DL_STATE_ERROR 展示） */
  @Local errorText: string = '';
  /** 实际落盘路径（downloadUpdateHap 返回值，DL_STATE_DONE 引导文案用；'' = 尚未下载） */
  @Local savedPath: string = '';

  /** 取消标记：取消按钮置 true，downloadHapOnce 轮询探测中止 */
  private cancelRequested: boolean = false;
  /** controller：每次 open 前重建（faqs-arkui-555） */
  private updateController: CustomDialogController | null = null;

  /** 当前更新说明文本（release body 去 HTML 标签；空串不渲染该区域） */
  private bodyText(): string {
    const info: UpdateInfo | null = this.updateInfo;
    if (info === null) {
      return '';
    }
    return stripHtmlTags(info.body).trim();
  }

  /** 进度百分比（0~100；total 未知恒 0，进度条转圈样式） */
  private progressPercent(): number {
    if (this.total <= 0) {
      return 0;
    }
    return Math.min(100, Math.floor(this.received * 100 / this.total));
  }

  /** 进度文案：已下 / 总量（MB，一位小数）；total 未知只显示已下 */
  private progressText(): string {
    const recvMb: string = (this.received / 1024 / 1024).toFixed(1);
    if (this.total > 0) {
      const totalMb: string = (this.total / 1024 / 1024).toFixed(1);
      return `${recvMb} / ${totalMb} MB · ${this.progressPercent()}%`;
    }
    return `${recvMb} MB`;
  }

  /** 下载完成引导文案：公共根给相对路径，沙箱根给完整路径 */
  private doneGuideText(): string {
    const info: UpdateInfo | null = this.updateInfo;
    const name: string = info !== null ? `BiliMusic_v${info.version}.hap` : '安装包';
    const saved: string = this.savedPath;
    if (saved.length === 0) {
      return `已下载完成，请到文件管理器找到 ${name} 点击安装（同签名可直接覆盖安装）`;
    }
    const slash: number = saved.lastIndexOf('/');
    const dir: string = slash > 0 ? saved.substring(0, slash) : saved;
    if (dir.startsWith(PUBLIC_ROOT_PREFIX)) {
      return `已下载到 ${dir.substring(PUBLIC_ROOT_PREFIX.length)}/，请到文件管理器找到 ${name} 点击安装（同签名可直接覆盖安装）`;
    }
    return `已下载到 ${dir}/${name}，请点击安装（同签名可直接覆盖安装）`;
  }

  /** 关闭弹窗通道：置空 STORE_UPDATE_INFO（@Watch 收 null 关 controller） */
  private dismiss(): void {
    AppStorage.setOrCreate(STORE_UPDATE_INFO, null);
  }

  /** 下载入口：idle / error 态「下载更新」按钮 */
  private async startDownload(): Promise<void> {
    const info: UpdateInfo | null = this.updateInfo;
    if (info === null) {
      return;
    }
    this.cancelRequested = false;
    this.dlState = DL_STATE_DOWNLOADING;
    this.received = 0;
    this.total = info.hapSize;
    this.errorText = '';
    const callbacks: UpdateDownloadCallbacks = {
      onProgress: (received: number, total: number): void => {
        this.received = received;
        this.total = total;
      },
      isCancelled: (): boolean => this.cancelRequested
    };
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.savedPath = await downloadUpdateHap(info, callbacks, ctx);
      this.dlState = DL_STATE_DONE;
    } catch (e) {
      const err: Error = e instanceof Error ? e : new Error(JSON.stringify(e));
      if (err.message === '已取消') {
        // 取消回到说明态：用户可重新发起下载
        this.dlState = DL_STATE_IDLE;
        return;
      }
      this.errorText = err.message;
      this.dlState = DL_STATE_ERROR;
      console.error(`${TAG} download failed: ${err.message}`);
    }
  }

  /** 无 .hap 资产时的兜底：openLink 打开 release 页 */
  private async openReleasePage(): Promise<void> {
    const info: UpdateInfo | null = this.updateInfo;
    if (info === null) {
      return;
    }
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await ctx.openLink(info.htmlUrl);
    } catch (e) {
      console.error(`${TAG} openLink failed: ${JSON.stringify(e)}`);
    }
  }

  /** STORE_UPDATE_INFO 变化（@SyncMonitor 入口，V2）：非 null 开弹窗（先复位下载态），null 关弹窗 */
  @SyncMonitor('updateInfo')
  onInfoChanged(m: IMonitor): void {
    if (this.updateInfo !== null) {
      this.openUpdateDialog();
    } else {
      this.closeUpdateDialog();
    }
  }

  /** 开弹窗：复位下载态 → 按当次信息重建 controller → open */
  openUpdateDialog(): void {
    this.dlState = DL_STATE_IDLE;
    this.received = 0;
    this.total = 0;
    this.errorText = '';
    this.savedPath = '';
    this.cancelRequested = false;
    // 重入（上一个还没关又触发）：先关旧再开（WhatsNewDialogHost 同款防御）
    this.closeUpdateDialog();
    this.updateController = new CustomDialogController({
      builder: CustomContentDialog({
        primaryTitle: '发现新版本',
        // 按钮区不放 buttons 槽（构造参数定格无法随下载态切换），全部并入
        // contentBuilder 经 @State 驱动
        contentBuilder: (): void => {
          this.UpdateBody();
        }
      }),
      // 下载中防误触遮罩关闭：必须显式点按钮
      autoCancel: false,
      alignment: DialogAlignment.Center
    });
    try {
      this.updateController.open();
    } catch (e) {
      const err = e as BusinessError;
      console.error(`${TAG} open update dialog failed: ${err.code} ${err.message}`);
    }
  }

  /** 关弹窗（幂等：没开过直接返回） */
  closeUpdateDialog(): void {
    const controller: CustomDialogController | null = this.updateController;
    this.updateController = null;
    if (controller === null) {
      return;
    }
    try {
      controller.close();
    } catch (e) {
      const err = e as BusinessError;
      console.error(`${TAG} close update dialog failed: ${err.code} ${err.message}`);
    }
  }

  /** 主按钮（下载 / 重试 / 跳转）：主题色实底 */
  @Builder
  PrimaryButton(text: string, onTap: () => void) {
    Button(text)
      .fontSize(15)
      .fontWeight(FontWeight.Medium)
      .fontColor(Color.White)
      .backgroundColor(this.themePrimary)
      .borderRadius(22)
      .height(40)
      .layoutWeight(1)
      .onClick((): void => {
        onTap();
      })
  }

  /** 次按钮（以后再说 / 取消 / 关闭）：描边态 */
  @Builder
  SecondaryButton(text: string, onTap: () => void) {
    Button(text)
      .fontSize(15)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('app.color.text_primary'))
      .backgroundColor(Color.Transparent)
      .borderRadius(22)
      .borderWidth(1)
      .borderColor($r('app.color.text_secondary'))
      .height(40)
      .layoutWeight(1)
      .onClick((): void => {
        onTap();
      })
  }

  /** 弹窗正文：版本头 + 说明 + 四态操作区 */
  @Builder
  UpdateBody() {
    Column() {
      if (this.updateInfo !== null) {
        // ── 版本头 ──
        Row() {
          Text(`v${this.updateInfo.version}`)
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          if (this.updateInfo.publishedAt.length > 0) {
            Text(this.updateInfo.publishedAt)
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
              .margin({ left: 8 })
          }
        }
        .width('100%')

        // ── 更新说明（release body，去 HTML 标签；空则整段跳过）──
        if (this.bodyText().length > 0) {
          Scroll() {
            Text(this.bodyText())
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .lineHeight(20)
          }
          .width('100%')
          .align(Alignment.Top)
          .constraintSize({ maxHeight: UPDATE_BODY_MAX_HEIGHT })
          .margin({ top: 12 })
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
        }

        // ── 操作区（四态）──
        if (this.dlState === DL_STATE_IDLE) {
          Column() {
            if (this.updateInfo.hapUrl.length > 0) {
              Row({ space: 12 }) {
                this.SecondaryButton('以后再说', (): void => {
                  this.dismiss();
                })
                this.PrimaryButton('下载更新', (): void => {
                  this.startDownload();
                })
              }
            } else {
              // 该版本未附 .hap 资产：按钮变「去 GitHub 查看」
              this.PrimaryButton('去 GitHub 查看', (): void => {
                this.openReleasePage();
              })
            }
          }
          .width('100%')
          .margin({ top: 16 })
        } else if (this.dlState === DL_STATE_DOWNLOADING) {
          Column() {
            if (this.total > 0) {
              Progress({ value: this.progressPercent(), total: 100, type: ProgressType.Linear })
                .color(this.themePrimary)
                .width('100%')
                .height(8)
                .margin({ top: 4 })
            } else {
              LoadingProgress()
                .color(this.themePrimary)
                .width(36)
                .height(36)
                .margin({ top: 4 })
            }
            Text(this.progressText())
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .margin({ top: 8 })
            Row() {
              this.SecondaryButton('取消下载', (): void => {
                this.cancelRequested = true;
              })
            }
            .margin({ top: 12 })
          }
          .width('100%')
          .margin({ top: 16 })
        } else if (this.dlState === DL_STATE_DONE) {
          Column() {
            Text(this.doneGuideText())
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .lineHeight(20)
            Row() {
              this.PrimaryButton('完成', (): void => {
                this.dismiss();
              })
            }
            .margin({ top: 12 })
          }
          .width('100%')
          .margin({ top: 16 })
        } else {
          // DL_STATE_ERROR
          Column() {
            Text(`下载失败：${this.errorText}`)
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .lineHeight(20)
            Row({ space: 12 }) {
              this.SecondaryButton('关闭', (): void => {
                this.dismiss();
              })
              this.PrimaryButton('重试', (): void => {
                this.startDownload();
              })
            }
            .margin({ top: 12 })
          }
          .width('100%')
          .margin({ top: 16 })
        }
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** 宿主不渲染任何内容，仅承载 controller（WhatsNewDialogHost 同款） */
  build() {
    Column() {
    }
    .hitTestBehavior(HitTestMode.None)
  }
}
