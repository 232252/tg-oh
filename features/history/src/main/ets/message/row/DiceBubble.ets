// R64-2a: 自 pc/history/DiceBubble.ets 迁入 (纯移动)
import { TGDice, TGDiceSlotPart, formatTon } from '@tgoh/core';
import { computeStickerSize, StickerAnimView } from '../../pc/history/StickerAnimView';

/** 无动画数据降级: 骰子 emoji 字号 (vp) */
const DICE_EMOJI_FONT: number = 72;
/** 无动画数据降级: 点数字号 (vp) */
const DICE_VALUE_FONT: number = 28;
/** 骰子气泡圆角 (对照 MessageBubble 普通消息气泡) */
const DICE_RADIUS: number = 12;

/**
 * PC 风骰子/彩蛋消息气泡 (messageDice M1 / messageStakeDice R18B 38-5)
 * - TDLib 载荷内嵌 DiceStickers: 滚动动画 (initial_state) + 结果动画 (final_state),
 *   本地路径由映射层 (Media.ets messageDice 分支) 下载就绪后写入 TGDice, 渲染复用 StickerAnimView (rlottie 链路);
 *   路径未下载时按 initialFileId/finalFileId 经 StickerAnimView 走 MediaStore 下载 (贴纸同款链路)
 * - 老虎机 (diceStickersSlotMachine, R18B 38-5): 五贴纸 background/lever/left/center/right 组合 —
 *   机身全幅 + 三转轮横排 (中下部) + 拉杆右上角, 各部件滚动/结果动画随点击切换
 * - 未点击: 循环播放滚动动画 (无滚动动画时用结果动画循环兜底)
 * - 点击: 播放结果动画 (playOnce + stopOnLastFrame 停在最后一帧)
 * - stake dice: 机器下方金额行 (💎 押注 TON → 奖金 TON, nanoTON/1e9 formatTon)
 * - 无动画数据 (两个路径与两个 file 均为空): 降级为骰子 emoji + 点数静态展示
 */
@ReusableV2
@ComponentV2
export struct DiceBubble {
  /** 骰子消息数据 (messageDice/messageStakeDice 映射, 见 model/Models.TGDice); null=数据未就绪 (渲染降级为骰子 emoji) */
  @Param dice: TGDice | null = null;
  /** 出站/入站 (决定气泡底色) */
  @Param isOutgoing: boolean = false;
  /** 消息可用宽度 (vp; 0=未知, 贴纸尺寸回退默认上限 140vp) */
  @Param maxWidth: number = 0;
  /** 滚动动画 TDLib file.id (initial_state; 路径未下载时由 StickerAnimView 走 MediaStore 下载) */
  @Param initialFileId: number = 0;
  /** 结果动画 TDLib file.id (final_state; 同上) */
  @Param finalFileId: number = 0;
  /** 多选模式: 内容动作让位给切换选中 (与其余气泡惯例一致) */
  @Param selectMode: boolean = false;

  /** 是否已点击播放成功动画 (播完停最后一帧后锁定) */
  @Local played: boolean = false;

  aboutToAppear(): void {
    this.reload();
  }

  /** 复用钩子: 父行复用时按新骰子数据重载 */
  aboutToReuse(): void {
    this.reload();
  }

  private reload(): void {
    // 复用/重载: 回到未播放态 (新骰子重新可点成功动画)
    this.played = false;
  }

  /** 数据兜底: 引用为空时返回空骰子 (静态降级渲染, 不崩) */
  private d(): TGDice {
    if (this.dice === null || this.dice === undefined) {
      return { value: 0, emoji: '🎲', initialState: '', finalState: '', successFrame: 0 };
    }
    return this.dice;
  }

  /** 是否有动画贴纸数据 (滚动/结果动画任一路径或 file 就绪, file 就绪即触发下载播放) */
  private hasAnim(): boolean {
    return this.d().initialState.length > 0 || this.d().finalState.length > 0
      || this.initialFileId > 0 || this.finalFileId > 0;
  }

  /** 是否老虎机五贴纸组合 (diceStickersSlotMachine tl:7271 映射; 缺部件时按单贴纸降级) */
  private hasSlotMachine(): boolean {
    return this.d().slotMachine === true;
  }

  /** 是否 stake dice (messageStakeDice 映射, 押注金额 > 0 nanoTON) */
  private isStake(): boolean {
    const stake: number | undefined = this.d().stakeAmount;
    return stake !== undefined && stake > 0;
  }

  /** 是否有奖金 (prizeAmount 存在且 > 0; 局部变量规避 ArkTS 对重复方法调用的 undefined 收窄失效) */
  private hasPrize(): boolean {
    const prize: number | undefined = this.d().prizeAmount;
    return prize !== undefined && prize > 0;
  }

  /** 当前应展示的动画贴纸本地路径: 已播放→结果动画; 未播放→滚动动画, 无滚动动画用结果动画循环兜底 */
  private activePath(): string {
    if (this.played) return this.d().finalState;
    if (this.d().initialState.length > 0) return this.d().initialState;
    return this.d().finalState;
  }

  /** 当前应下载的动画贴纸 file id: 与 activePath 同序 (已播放→结果动画; 否则滚动动画, 无滚动动画用结果动画兜底;
   *  路径为空时 StickerAnimView 按此 fileId 走 MediaStore 下载) */
  private activeFileId(): number {
    if (this.played) return this.finalFileId;
    if (this.d().initialState.length > 0) return this.initialFileId;
    return this.finalFileId;
  }

  /** 动画贴纸显示尺寸: 骰子贴纸为方形, 按消息可用宽度自适应 (computeStickerSize 缺宽高回退 512 等比, 不拉伸) */
  private animDisplaySize(): number {
    return computeStickerSize(0, 0, this.maxWidth);
  }

  // ==================== 老虎机五贴纸组合 (R18B 38-5) ====================

  /** 老虎机整体显示尺寸 (方形, 同单贴纸) */
  private slotSize(): number {
    return this.animDisplaySize();
  }

  /** 老虎机单部件当前路径 (已播放→结果动画, 否则滚动动画) */
  private partPath(p: TGDiceSlotPart | undefined): string {
    if (p === undefined) return '';
    return this.played ? p.finalPath : p.initialPath;
  }

  /** 老虎机单部件当前 file id (与 partPath 同序) */
  private partFileId(p: TGDiceSlotPart | undefined): number {
    if (p === undefined) return 0;
    return this.played ? p.finalFileId : p.initialFileId;
  }

  /** 老虎机单部件动画视图 (无数据跳过; 复用 StickerAnimView 下载/渲染链路) */
  @Builder
  private slotPart(p: TGDiceSlotPart | undefined, size: number) {
    if (p !== undefined && (this.partPath(p).length > 0 || this.partFileId(p) > 0)) {
      StickerAnimView({
        fileId: this.partFileId(p),
        mediaWidth: 512,
        mediaHeight: 512,
        displaySize: size,
        playOnce: this.played,
        stopOnLastFrame: this.played,
        localPath: this.partPath(p),
      })
    }
  }

  /** 点击: 播放结果动画 (单次播放停最后一帧); 无结果动画 (路径与 file 均无) 或已播放则不响应 */
  private onTap(): void {
    if (this.played) return;
    if (this.hasSlotMachine()) {
      // 老虎机: 任一部件有结果动画 (路径或 file) 即整机切结果定格
      const d = this.d();
      const parts: (TGDiceSlotPart | undefined)[] = [d.slotBackground, d.slotLever, d.slotLeft, d.slotCenter, d.slotRight];
      const hasFinal: boolean = parts.some((p: TGDiceSlotPart | undefined): boolean =>
        p !== undefined && (p.finalPath.length > 0 || p.finalFileId > 0));
      if (!hasFinal) return;
      this.played = true;
      return;
    }
    if (this.d().finalState.length === 0 && this.finalFileId <= 0) return;
    this.played = true;
  }

  build() {
    Column() {
      Stack({ alignContent: Alignment.BottomEnd }) {
        if (this.hasSlotMachine()) {
          // 老虎机五贴纸组合: 机身背景全幅打底, 三转轮横排于机身中下部, 拉杆右上角
          Stack({ alignContent: Alignment.Bottom }) {
            this.slotPart(this.d().slotBackground, this.slotSize())
            // 拉杆: 右上角 (独立全幅子 Stack 顶右对齐, 不与背景/转轮互相挤压)
            Stack({ alignContent: Alignment.TopEnd }) {
              this.slotPart(this.d().slotLever, this.slotSize() * 0.32)
            }
            .width(this.slotSize())
            .height(this.slotSize())
            // 三转轮: 横排居中, 位于机身中下部 (底距 16% 处)
            Row({ space: this.slotSize() * 0.02 }) {
              this.slotPart(this.d().slotLeft, this.slotSize() * 0.27)
              this.slotPart(this.d().slotCenter, this.slotSize() * 0.27)
              this.slotPart(this.d().slotRight, this.slotSize() * 0.27)
            }
            .margin({ bottom: this.slotSize() * 0.16 })
          }
        } else if (this.hasAnim()) {
          // 动画贴纸: 未点击循环滚动动画 (或结果动画兜底), 点击后单次播放结果动画停在最后一帧
          StickerAnimView({
            fileId: this.activeFileId(),
            mediaWidth: 512,
            mediaHeight: 512,
            displaySize: this.animDisplaySize(),
            playOnce: this.played,
            stopOnLastFrame: this.played,
            localPath: this.activePath(),
          })
        } else {
          // 无动画数据: 降级为骰子 emoji + 点数
          Column() {
            Text(this.d().emoji.length > 0 ? this.d().emoji : '🎲')
              .fontSize(DICE_EMOJI_FONT)
            if (this.d().value > 0) {
              Text(String(this.d().value))
                .fontSize(DICE_VALUE_FONT)
                .fontWeight(FontWeight.Medium)
                .margin({ top: 4 })
            }
          }
          .padding(12)
        }
        // 点数角标 (右下角, 始终显示最终点数, 静态可读; stake 老虎机结果由下方金额行承载, 跳过;
        // 无动画数据降级态已展示大号点数, 角标会与居中点数文字右下角重叠 → 降级态不重复渲染)
        if (this.d().value > 0
          && (this.hasAnim() || this.hasSlotMachine())
          && !(this.hasSlotMachine() && this.isStake())) {
          Row() {
            Text(this.d().emoji.length > 0 ? this.d().emoji : '🎲')
              .fontSize(13)
            Text(String(this.d().value))
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .margin({ left: 3 })
          }
          .padding({ left: 7, right: 7, top: 3, bottom: 3 })
          .backgroundColor('#E6FFFFFF')
          .borderRadius(11)
          .margin({ right: 6, bottom: 6 })
        }
      }
      .onClick(() => {
        if (this.selectMode) return;   // 多选模式: 内容动作让位给切换选中
        this.onTap();
      })
      // stake 金额行 (R18B 38-5): 押注/奖金 nanoTON → formatTon 1e9 精度展示, 位于机器下方
      if (this.isStake()) {
        Row() {
          Text('💎 ' + formatTon(this.d().stakeAmount as number) + ' TON')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
          if (this.hasPrize()) {
            Text('→ ' + formatTon(this.d().prizeAmount) + ' TON')
              .fontSize(13)
              .margin({ left: 6 })
          }
        }
        .padding({ left: 7, right: 7, top: 3, bottom: 3 })
        .backgroundColor('#E6FFFFFF')
        .borderRadius(11)
        .margin({ top: 6 })
      }
    }
    .alignItems(HorizontalAlign.Start)
    .backgroundColor(this.isOutgoing ? $r('app.color.pc_bubble_out') : $r('app.color.pc_bubble_in'))
    .borderRadius(DICE_RADIUS)
  }
}
