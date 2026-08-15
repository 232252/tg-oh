import { AppConfig, Dialogs, TDLibService } from '@tgoh/core';
import { i18n } from '@kit.LocalizationKit';
import { PCPageShell, PCRow } from '@tgoh/uicomponents';


interface LangItem {
  code: string;
  label: string;
  native: string;
  
  supported: boolean;
}


 /**
 * PC 风语言选择页 (阶段五S.3: 即时生效)
 * - 切换即调用 i18n.System.setAppPreferredLanguage, $r('app.string.*') 文案随资源系统切换
 * - 部分组件缓存了字符串字面量, 完全一致需重启 (提示保留)
 * - F27: 列表项由 i18n.System.getSystemLanguages() 动态生成, 仅硬编码可用集 (zh-Hans/en-US) 可点, 其余置灰
 *
 * 骨架收敛: 头栏 → PCPageShell, 语言行 → PCRow (行内自持 hover)
 */
@ComponentV2
export struct LanguageSelectPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量,
   *  动态占位经 %1$d/%1$s 由资源系统替换, 与 SettingsPanel.rs 同款) */
  private rs(key: string, fallback: string, ...args: Array<string | number>): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host) {
        return host.resourceManager.getStringByNameSync(key, ...args);
      }
    } catch (e) {
      // 资源缺失回退中文字面量
    }
    return fallback;
  }
  @Param onClose: () => void = () => {};
  @Local lang: string = 'zh-hans';

  
  /** 可用语言集 (aboutToAppear 构建: 字段初始化期 getUIContext 不可用, rs() 恒回退中文,
   *  英文界面 label 永久失效 — 38-entry-pc-settings.md:137) */
  private langs: LangItem[] = [];

  
  private buildLangs(): LangItem[] {
    return [
      { code: 'zh-hans', label: this.rs('lang_zh_hans', '简体中文'), native: this.rs('lang_zh_hans', '简体中文'), supported: true },
      { code: 'en', label: 'English', native: 'English', supported: true },
    ];
  }

  
  /** 展示语言列表 (F27: aboutToAppear 经系统语言列表构建; build 中 ForEach 直接消费 —
   *  契约 §3 #5: 渲染字段必须 @Local, 赋值才触发刷新) */
  @Local displayLangs: LangItem[] = [];

  aboutToAppear(): void {
    this.langs = this.buildLangs();
    this.lang = AppConfig.getInstance().language;
    // F27: 系统语言动态化 — 取系统语言列表生成展示项, 失败时回退可用集保证面板可切换
    try {
      const locale = this.lang === 'en' ? 'en-US' : 'zh-Hans';
      const items: LangItem[] = [];
      // 鸿蒙 API: i18n.System.getSystemLanguages() — 系统已安装语言列表 (官方语义;
      // 失败抛异常 → catch 回退可用集, 保证面板可切换)
      i18n.System.getSystemLanguages().forEach((code: string) => {
        const internal = this.toInternalCode(code);
        const item: LangItem = {
          code: internal === '' ? code : internal,
          // 鸿蒙 API: i18n.System.getDisplayLanguage(code, locale, true) — 以 locale 为界面语言
          // 取 code 语言的本地显示名 (第三参 true=本地化名称, 官方语义)
          label: i18n.System.getDisplayLanguage(code, locale, true),
          native: code,
          supported: internal !== ''
        };
        items.push(item);
      });
      // 兜底: 系统语言列表可能不含 zh-Hans/en-US (如设备仅装一种语言), 否则可用集全消失、无法切换;
      // 把可用集中未出现在系统列表的项补到列表头, 保证至少两项可点;
      // 不能用 unshift 逐个插入 (后插的排最前, 列表逆序) — 先收集再 concat 保持 this.langs 原序 (RB-7)
      const missing: LangItem[] = [];
      this.langs.forEach((l: LangItem) => {
        if (!items.some((it: LangItem): boolean => it.code === l.code)) {
          missing.push(l);
        }
      });
      this.displayLangs = missing.concat(items);
      // F27: 多个系统语言码可归一为同一内部码 (如 zh-Hans-CN/zh-Hans-HK → zh-hans, en-US/en-GB → en),
      // 直接 concat 会重复展示同一语言 → 按内部码 (item.code) 去重, 保留首个 (系统列表序);
      // 去重不改变缺失兜底结果 (some 判断只看码存在性, 与重复项无关)
      const seen: Set<string> = new Set<string>();
      const deduped: LangItem[] = [];
      this.displayLangs.forEach((it: LangItem) => {
        if (seen.has(it.code)) return;
        seen.add(it.code);
        deduped.push(it);
      });
      this.displayLangs = deduped;
    } catch (e) {
      this.displayLangs = this.langs;
    }
  }

  
   /**
   * F27: 系统语言码 → 可用集内部码 (zh-hans/en); 不在可用集返回空串
   * 系统码常带区域后缀 (zh-Hans-CN/en-US), 按前缀归一以命中可用集
   * (系统码具体形态假设需真机验证)
   */
  private toInternalCode(code: string): string {
    const c = code.toLowerCase();
    if (c.startsWith('zh-hans')) return 'zh-hans';
    if (c === 'en' || c.startsWith('en-us')) return 'en';
    return '';
  }

  private select(code: string): void {
    if (this.lang === code) return;
    this.lang = code;
    AppConfig.getInstance().language = code;
    AppConfig.getInstance().save();
    // 阶段五S.3: 即时应用首选语言 (资源文案立即切换, 少量缓存字面量重启后一致)
    try {
      // 鸿蒙 API: i18n.System.setAppPreferredLanguage — 设置应用首选语言 (应用级即时生效,
      // $r('app.string.*') 资源随之切换; 失败抛异常 → catch 仅持久化, 重启后 EntryAbility 兜底)
      i18n.System.setAppPreferredLanguage(code === 'en' ? 'en-US' : 'zh-Hans');
    } catch (e) {
      // 应用失败仅持久化, 重启后由 EntryAbility 兜底应用
    }
    // R49 F57: TDLib 侧语言同步 — setOption('language_pack_id'/'localization_target')
    // 触发语言包自动下载, TDLib 服务消息/系统文案随 UI 切换
    // (system_language_code 已在 setTdlibParameters 接线; 失败仅记日志, 不阻塞切换,
    // 各客户端连接就绪时也会自应用)
    TDLibService.getInstance().applyLanguagePack();
    // R26 C11: 数据层固化文案重刷 — 收藏夹标题 (24-1) 在 Dialogs.upsert 时按当时语言取词,
    // 语言切换不触发 upsert; refreshLocalizedTitles 重覆盖 self chat 标题 + notify,
    // 会话列表行/顶栏随扇出刷新 (与上方 setAppPreferredLanguage 资源切换互补)
    Dialogs.getInstance().refreshLocalizedTitles();
    this.getUIContext().getPromptAction().showToast({ message: code === 'en' ? 'Language switched' : this.rs('lang_switched', '语言已切换') });
  }

  build() {
    PCPageShell({
      mode: 'back',
      title: $r('app.string.settings_language'),
      onBack: () => { this.onClose(); }
    }) {
      Column() {
        ForEach(this.displayLangs, (item: LangItem, index: number) => {
          PCRow({
            label: item.label,
            desc: item.native,
            value: item.supported ? (this.lang === item.code ? '✓' : '') : this.rs('lang_not_supported', '界面暂未支持'),
            clickable: item.supported,
            onRowClick: () => { this.select(item.code); }
          })
          // F27: 不可用项整行置灰 (PCRow 无禁用态, 用透明度弱化)
          .opacity(item.supported ? 1 : 0.5)
          // 末行不渲染尾分隔线 (卡片圆角底缘, 防多余横线)
          if (index < this.displayLangs.length - 1) {
            Divider().color($r('app.color.pc_divider'))
          }
        }, (item: LangItem) => item.native)
      }
      .width('100%')
      .backgroundColor($r('app.color.pc_header'))
      .borderRadius(10)
      .margin({ top: 8, left: 12, right: 12 })
    }
  }
}