// R64-D1: 自 ui/screens/DialogsScreen.ets 拆出 — 两个 bindSheet 面板宿主 + Sheet 承载选项
// 来源行区间: storyPostBuilder 829-833 / folderManagerBuilder 873-877 /
//            folderManagerSheetOptions 841-870 / storyPostSheetOptions 883-904
// 纯移动+组件化, 行为零变化: 面板渲染逐字保留; onDisappear 复位由页面经参数回调注入
// (页面传 () => { this.showXxx = false }, 与原闭包同语义), 设备形态判定逻辑原样保留。
import { StoryPostPanel } from '@tgoh/uicomponents';
import { FolderManagerPanel } from '../pc/dialogs/FolderManagerPanel';
import { deviceInfo } from '@kit.BasicServicesKit';

/** 发布故事 Sheet 内容宿主 (原 storyPostBuilder @Builder; R64-D1 拆出组件化)。
 *  关闭经 @Event onClose 上抛 (页面复位 showStoryPost)。 */
@ComponentV2
export struct StoryPostSheet {
  @Event onClose: () => void = () => {};

  build() {
    StoryPostPanel({
      onClose: () => { this.onClose(); },
    })
  }
}

/** 文件夹管理 Sheet 内容宿主 (原 folderManagerBuilder @Builder; R64-D1 拆出组件化)。
 *  关闭经 @Event onClose 上抛 (页面复位 showFolderManager)。 */
@ComponentV2
export struct FolderManagerSheet {
  @Event onClose: () => void = () => {};

  build() {
    FolderManagerPanel({
      onClose: () => { this.onClose(); },
    })
  }
}

/** 文件夹管理 Sheet 承载 (契约 §2.1.A / §3.11: 文件夹管理 → bindSheet, 禁止 if+自绘遮罩;
 *  手机 detents 半屏/全屏, 平板/2in1 CENTER 居中固定宽 — 判定同 LoginScreen.countrySheetOptions
 *  惯例 deviceInfo.deviceType === 'phone'); showClose/dragBar true; onDisappear 复位 (坑 #12)。
 *  FolderManagerPanel 内部遮罩/卡片布局不动, 由 Sheet 承载后遮罩点击/关闭钮/下滑均经
 *  onDisappear 复位 showFolderManager; 面板 @Local 随实例卸载重建, 二次打开无残留 (坑 #10)。
 *  R64-D1: 自 DialogsScreen.folderManagerSheetOptions() 拆出 — 复位回调由页面注入。 */
export function folderManagerSheetOptions(onDisappear: () => void): SheetOptions {
  // deviceInfo 读取防御 (惯例同 LoginScreen.countrySheetOptions): 读取异常回退手机形态
  // (detents 底部弹, 全形态可用)
  let isPhone: boolean = true;
  try {
    isPhone = deviceInfo.deviceType === 'phone';
  } catch (e) {
    // 读取失败 (异常环境): 回退手机形态
  }
  if (isPhone) {
    return {
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      showClose: true,
      dragBar: true,
      onDisappear: (): void => {
        onDisappear();
      },
    };
  }
  return {
    preferType: SheetType.CENTER,
    width: 380,
    height: 420,
    showClose: true,
    dragBar: true,
    onDisappear: (): void => {
      onDisappear();
    },
  };
}

/** 发布故事 Sheet 承载 (契约 §2.1.A: 手机 detents 半屏/全屏, 平板/2in1 SheetType.CENTER
 *  居中固定宽 — 判定同 folderManagerSheetOptions 的 deviceInfo.deviceType === 'phone' 惯例);
 *  手机维持历史 420 高半屏形态 (REFERENCE §3.11: 故事发布 Sheet 420); showClose/dragBar
 *  true; onDisappear 复位开关 (坑 #12, 二次打开无残留)。
 *  R64-D1: 自 DialogsScreen.storyPostSheetOptions() 拆出 — 复位回调由页面注入。 */
export function storyPostSheetOptions(onDisappear: () => void): SheetOptions {
  let isPhone: boolean = true;
  try {
    isPhone = deviceInfo.deviceType === 'phone';
  } catch (e) {
    // 读取失败 (异常环境): 回退手机形态
  }
  if (isPhone) {
    return {
      height: 420, showClose: true, dragBar: true,
      onDisappear: (): void => { onDisappear(); },
    };
  }
  return {
    preferType: SheetType.CENTER,
    width: 380,
    height: 420,
    showClose: true,
    dragBar: true,
    onDisappear: (): void => { onDisappear(); },
  };
}
