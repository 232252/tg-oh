import { rs } from '@tgoh/core';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';

/**
 * 国家区号选择器 (1:1 参照 Android CountrySelectActivity)
 * 数据源: rawfile/assets/countries.txt  格式: code;iso;name;format
 * 交互: 搜索框 + 列表, 选中回调 onSelect(code, name)
 */

export interface CountryInfo {
  dialCode: string;   // 拨号代码, 如 "86"
  fullCode: string;   // 含+, 如 "+86"
  iso: string;        // 国家代码, 如 "CN"
  name: string;       // 国家名, 如 "China"
  format: string;     // 号码格式, 如 "XXX XXXX XXXX"
}

/**
 * LazyForEach 数据源: 内部持有当前列表 (全量 or 搜索过滤结果)。
 * 过滤时集合整体替换 (裁剪+可能重排), 逐项 diff 语义不成立,
 * 统一走 notifyDataReloaded 全量刷新 (FIX-07: ForEach → LazyForEach 虚拟化)。
 */
class CountryDataSource implements IDataSource {
  private items: CountryInfo[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): CountryInfo {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /** 整体替换数据 (初始加载 / 搜索过滤结果) 并全量通知刷新 */
  updateItems(items: CountryInfo[]): void {
    this.items = items;
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }
}

/** 从 rawfile 读取 countries.txt 并解析为 CountryInfo[] */
export async function loadCountries(ctx: common.Context): Promise<CountryInfo[]> {
  const rm = ctx.resourceManager;
  // getRawFileContent: rawfile 读取 API — 返回原始字节 Uint8Array (无编码转换, 解码由调用方
  // 负责); 路径相对 rawfile 根目录; 文件缺失/读取失败 reject → 调用方 loadCountryList try 兜底
  const raw: Uint8Array = await rm.getRawFileContent('assets/countries.txt');
  // util.TextDecoder 对非法 UTF-8 序列输出替换字符而非抛异常 (与 TDLibClient 同款)
  const text: string = util.TextDecoder.create('utf-8').decodeToString(raw);
  const list: CountryInfo[] = [];
  const lines: string[] = text.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i].trim();
    if (line.length === 0) {
      continue;
    }
    const parts: string[] = line.split(';');
    // 边界校验: 字段齐全 + 拨号代码为纯数字, 跳过损坏/异常行
    if (parts.length >= 3 && parts[0].length > 0 && parts[1].length > 0 && parts[2].length > 0) {
      let isDigits: boolean = true;
      for (let k: number = 0; k < parts[0].length; k++) {
        const ch: number = parts[0].charCodeAt(k);
        if (ch < 48 || ch > 57) {
          isDigits = false;
          break;
        }
      }
      if (isDigits) {
        list.push({
          dialCode: parts[0],
          fullCode: '+' + parts[0],
          iso: parts[1],
          name: parts[2],
          format: parts.length >= 4 ? parts[3] : ''
        });
      }
    }
  }
  // 按国家名排序
  list.sort((a: CountryInfo, b: CountryInfo) => a.name.localeCompare(b.name));
  return list;
}

/**
 * 国家选择弹窗组件 (契约 REFERENCE §3.1: bindSheet 承载, 禁止自定义全屏遮罩)
 * 用法: 父组件用 bindSheet 呈现本面板 (手机 detents MEDIUM/LARGE; 平板/2in1
 *       SheetType.CENTER + 固定宽 360-420vp), 通过 onSelect 回调;
 *       现状父组件 LoginScreen 已迁 bindSheet 承载 (LoginScreen.countrySheetOptions/
 *       countrySheetBuilder, LoginScreen.ets:837) — 自定义遮罩呈现已随第 7 波收口清零
 * V2 实现: 父组件为 @ComponentV2 时 V1 @Prop/@Watch 不联动, 须用 @Param + @Monitor
 */
@ComponentV2
export struct CountrySelectPanel {
  // @Monitor: 父组件异步加载完成后 allCountries 回流 → 重算列表
  @Param allCountries: CountryInfo[] = [];
  @Local searchQuery: string = '';
  /** hover 高亮键 (dialCode_iso 复合键 — countries.txt 中 ISO 非唯一 (GO×3/SH×2),
   *  纯 iso 判定会联动高亮同 ISO 多行, 与 LazyForEach 行键同源) */
  @Local hoveredKey: string = '';
  // LazyForEach 数据源 (FIX-07): 非响应式成员, 刷新由 updateItems → notifyDataReloaded 驱动
  private dataSource: CountryDataSource = new CountryDataSource();

  @Event onSelect: (country: CountryInfo) => void = () => {};
  @Event onClose: () => void = () => {};

  aboutToAppear(): void {
    // 复位面板内状态: 作为 bindSheet 内容每次打开重建实例, 防旧搜索词/悬停高亮残留
    // (坑 #12: 弹层不复位 → 二次打开旧数据; 数据晚到场景由 onAllCountriesChange 兜底)
    this.searchQuery = '';
    this.hoveredKey = '';
    // 初始值同步 (@Monitor 不触发于初始化; 数据晚到场景由 onAllCountriesChange 兜底)
    this.doFilter();
  }

  /** allCountries 回流 (异步加载完成) → 重算列表, 防"数据晚到列表永久空白" */
  @Monitor('allCountries')
  onAllCountriesChange(): void {
    this.doFilter();
  }

  /** 行唯一键 (拨号码_ISO 复合键; countries.txt 中 ISO 非唯一, 纯 iso 会冲突) */
  private countryKey(c: CountryInfo): string {
    return c.dialCode + '_' + c.iso;
  }

  /** 过滤: 支持按国家名/ISO/拨号码搜索; 结果整体替换进 LazyForEach 数据源 */
  doFilter(): void {
    const q: string = this.searchQuery.trim().toLowerCase();
    if (q.length === 0) {
      this.dataSource.updateItems(this.allCountries);
      return;
    }
    const result: CountryInfo[] = [];
    for (let i = 0; i < this.allCountries.length; i++) {
      const c: CountryInfo = this.allCountries[i];
      if (c.name.toLowerCase().indexOf(q) >= 0 ||
          c.iso.toLowerCase().indexOf(q) >= 0 ||
          c.dialCode.indexOf(q) >= 0 ||
          c.fullCode.indexOf(q) >= 0) {
        result.push(c);
      }
    }
    this.dataSource.updateItems(result);
  }

  build() {
    Column() {
      // 顶栏: 标题 + 关闭
      Row() {
        Text(rs('select_country', '选择国家'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Text('✕')
          .fontSize(18)
          .fontColor($r('app.color.pc_text_secondary'))
          .onClick(() => { this.onClose(); })
          .accessibilityText(rs('close', '关闭'))
      }
      .width('100%')
      .height(52)
      .padding({ left: 16, right: 16 })

      // 搜索框
      TextInput({ placeholder: rs('search_country_hint', '搜索国家或区号'), text: this.searchQuery })
        .height(40)
        .fontSize(14)
        .borderRadius(8)
        .backgroundColor($r('app.color.pc_bg'))
        .margin({ left: 16, right: 16, bottom: 8 })
        .onChange((v: string) => {
          this.searchQuery = v;
          this.doFilter();
        })

      // 国家列表 (FIX-07: ForEach → LazyForEach, 按需实例化虚拟化滚动;
      // key 用 拨号码_ISO 复合键 — countries.txt 中 ISO 非唯一 (GO×3/SH×2), 纯 iso 键会冲突)
      List() {
        LazyForEach(this.dataSource, (c: CountryInfo) => {
          ListItem() {
            Row() {
              Column() {
                Text(c.name)
                  .fontSize(15)
                  .fontColor($r('app.color.pc_text'))
                  // 长国家名单行省略: 防换行撑高固定 56 行高内两行内容错位 (副标题/区号垂直偏移)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (c.format.length > 0) {
                  Text(c.format)
                    .fontSize(11)
                    .fontColor($r('app.color.pc_text_hint'))
                    .margin({ top: 2 })
                }
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Text(c.fullCode)
                .fontSize(15)
                .fontColor($r('app.color.pc_accent'))
                .fontWeight(FontWeight.Medium)
            }
            .width('100%')
            .height(56)
            .padding({ left: 16, right: 16 })
            // hover 键用行唯一复合键 (dialCode_iso), 防同 ISO 多行联动高亮 (R52 P3-06)
            .backgroundColor(this.hoveredKey === this.countryKey(c) ? $r('app.color.pc_hover') : Color.Transparent)
            .onHover((h: boolean) => { this.hoveredKey = h ? this.countryKey(c) : ''; })
            .animation({ duration: 120, curve: Curve.EaseOut })
          }
          .onClick(() => { this.onSelect(c); })
        }, (c: CountryInfo) => c.dialCode + '_' + c.iso)
      }
      .layoutWeight(1)
      .divider({ strokeWidth: 0.5, color: $r('app.color.pc_divider'), startMargin: 16, endMargin: 16 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.pc_header'))
  }
}
