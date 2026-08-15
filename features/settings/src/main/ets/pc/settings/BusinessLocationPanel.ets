import { TDLibService } from '@tgoh/core';
import { PCPageShell, PCSwitchRow } from '@tgoh/uicomponents';

/**
 * 商业位置设置面板 (R54 F03: Business 设置 UI B 之一)
 *
 * 语义: Telegram Business 商业位置 (tdesktop Settings > Business > Location)。
 * TDLib 链路 (L3 直连, 无引擎改动):
 * - 读: TDLibService.readMyBusinessInfo (R54 F03 新增) → businessInfo.location
 *   (td_api.tl:889 / td_api.h:2870: location{latitude,longitude} + address)
 * - 写: TDLibService.setBusinessLocation(lat, lng, address) (tl:14661 / td_api.h:59407);
 *   空经纬度 (0,0) + 空地址即清除商业位置
 *
 * 地图选择降级方案 (R54 F03):
 * - 官方客户端 (Android/iOS/tdesktop) 商业位置经地图选点; 本应用尚无地图组件
 *   (无 MapKit/ArcGIS 依赖, 引入地图 SDK 超出本轮范围), 降级为经纬度文本输入 +
 *   地址文本, 载荷与地图选点完全一致 (location + address)
 * - 纬度范围 [-90,90], 经度 [-180,180], 保存前校验; horizontal_accuracy 恒 0 (未知,
 *   服务端对商业位置不消费该字段)
 * - 非订阅用户 set* 被 TDLib 拒绝 (403), 保存 toast 展示原始错误
 */
@ComponentV2
export struct BusinessLocationPanel {
  /** i18n: 按资源名取文案 (entry 资源库 base 中文/en_US 英文; 缺失回退中文字面量) */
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

  /** 面板存活守卫 (异步回写前复查, R53 统一范式) */
  private disposed: boolean = false;

  @Local loaded: boolean = false;
  @Local loading: boolean = false;
  @Local busy: boolean = false;
  /** 商业位置总开关 (location 非空/空) */
  @Local locOn: boolean = false;
  @Local latInput: string = '';
  @Local lngInput: string = '';
  @Local addressInput: string = '';

  aboutToAppear(): void {
    this.disposed = false;
    this.load();
  }

  aboutToDisappear(): void {
    this.disposed = true;
  }

  private async load(): Promise<void> {
    if (this.loading) return;
    this.loading = true;
    try {
      const svc = TDLibService.getInstance();
      const biz = await svc.readMyBusinessInfo();
      if (biz !== null) {
        const loc = biz['location'] as Record<string, Object> | undefined;
        if (loc !== undefined && loc !== null) {
          const p = loc['location'] as Record<string, Object> | undefined;
          const lat: number = p !== undefined && p !== null ? ((p['latitude'] as number) ?? 0) : 0;
          const lng: number = p !== undefined && p !== null ? ((p['longitude'] as number) ?? 0) : 0;
          const addr: string = String(loc['address'] ?? '');
          // 服务端清除语义为 (0,0)+空地址; 该形态视为未设置
          if (lat !== 0 || lng !== 0 || addr.length > 0) {
            this.locOn = true;
            this.latInput = String(lat);
            this.lngInput = String(lng);
            this.addressInput = addr;
          }
        }
      }
      this.loaded = true;
    } catch (e) {
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_load_failed', '商业账户设置加载失败，请重试') });
      }
    } finally {
      this.loading = false;
    }
  }

  /** 数值输入解析 (Number('') = 0, 需先判空; 非法输入 NaN 走校验提示) */
  private parseCoord(s: string): number | null {
    const v: string = s.trim();
    if (v.length === 0) return null;
    const n: number = Number(v);
    return Number.isFinite(n) ? n : null;
  }

  private async save(): Promise<void> {
    if (!this.loaded || this.busy) return;
    let lat: number = 0;
    let lng: number = 0;
    const addr: string = this.addressInput.trim();
    if (this.locOn) {
      const latV = this.parseCoord(this.latInput);
      const lngV = this.parseCoord(this.lngInput);
      if (latV === null || lngV === null) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_loc_invalid', '请输入有效的经纬度') });
        return;
      }
      if (latV < -90 || latV > 90 || lngV < -180 || lngV > 180) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_loc_range', '纬度范围为 -90~90，经度范围为 -180~180') });
        return;
      }
      lat = latV;
      lng = lngV;
    }
    this.busy = true;
    try {
      await TDLibService.getInstance().setBusinessLocation(lat, lng, this.locOn ? addr : '');
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_saved', '商业账户设置已保存') });
        this.onClose();
      }
    } catch (e) {
      // 非订阅 403 / 网络失败等: 展示 TDLib 原始错误便于诊断
      if (!this.disposed) {
        this.getUIContext().getPromptAction().showToast(
          { message: this.rs('business_save_failed', '保存失败: ') + JSON.stringify(e) });
      }
    } finally {
      this.busy = false;
    }
  }

  build() {
    Column() {
      PCPageShell({
        mode: 'back',
        title: this.rs('business_location', '商业位置'),
        onBack: () => { this.onClose(); },
        contentBg: $r('app.color.pc_bg')
      }) {
        Column() {
          Text(this.rs('business_premium_hint', '商业账户功能需要 Telegram Business 订阅。'))
            .fontSize(11)
            .fontColor($r('app.color.pc_text_hint'))
            .width('100%')
            .padding({ left: 20, right: 20, top: 8 })

          PCSwitchRow({
            icon: '📍',
            label: this.rs('business_loc_on', '显示商业位置'),
            desc: this.rs('business_loc_on_desc', '在你的资料页显示位置与地址'),
            isOn: this.locOn,
            onChange: (v: boolean) => { this.locOn = v; }
          })

          if (this.locOn) {
            // 地图选择降级说明 (R54 F03 降级方案: 地图 SDK 未引入, 经纬度文本输入
            // 载荷与官方地图选点一致; 后续引入地图组件可无缝替换本输入区)
            Text(this.rs('business_loc_map_fallback', '地图选点暂不可用，请直接输入经纬度与地址'))
              .fontSize(11)
              .fontColor($r('app.color.pc_text_hint'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 8 })

            Text(this.rs('business_loc_lat', '纬度'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 10 })

            // 鸿蒙 API: TextInput type InputType.NUMBER_DECIMAL — 数字+小数点键盘
            // (官方语义; 键盘仍可输入多小数点, 故保存侧 Number 解析 + 范围校验兜底)
            TextInput({ placeholder: '23.1291', text: this.latInput })
              .height(40)
              .fontSize(14)
              .borderRadius(8)
              .backgroundColor($r('app.color.pc_input_bg'))
              .type(InputType.NUMBER_DECIMAL)
              .margin({ left: 20, right: 20, top: 4 })
              .onChange((v: string) => { this.latInput = v; })

            Text(this.rs('business_loc_lng', '经度'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 10 })

            TextInput({ placeholder: '113.2644', text: this.lngInput })
              .height(40)
              .fontSize(14)
              .borderRadius(8)
              .backgroundColor($r('app.color.pc_input_bg'))
              .type(InputType.NUMBER_DECIMAL)
              .margin({ left: 20, right: 20, top: 4 })
              .onChange((v: string) => { this.lngInput = v; })

            Text(this.rs('business_loc_address', '地址'))
              .fontSize(12)
              .fontColor($r('app.color.pc_text_secondary'))
              .width('100%')
              .padding({ left: 20, right: 20, top: 10 })

            TextInput({ placeholder: this.rs('business_loc_addr_ph', '街道、城市、国家'), text: this.addressInput })
              .height(40)
              .fontSize(14)
              .borderRadius(8)
              .backgroundColor($r('app.color.pc_input_bg'))
              .margin({ left: 20, right: 20, top: 4 })
              .onChange((v: string) => { this.addressInput = v; })
          }

          // 保存按钮 (加载完成前禁用: 防用默认值误覆盖服务端设置)
          Button(this.rs('contact_save', '保存'))
            .width('calc(100% - 32vp)')
            .height(44)
            .fontSize(15)
            .backgroundColor($r('app.color.pc_accent'))
            .enabled(this.loaded && !this.busy)
            .margin({ top: 20, bottom: 24 })
            .onClick(() => { this.save(); })
        }
        .width('100%')
        .padding({ top: 4, bottom: 8 })
      }
    }
    .width('92%')
    .constraintSize({ maxWidth: 440 })
    .height('85%')
    .constraintSize({ maxHeight: 640 })
    .backgroundColor($r('app.color.pc_header'))
    .borderRadius(12)
    .shadow({ radius: 32, color: $r('app.color.pc_shadow') })
    .clip(true)
  }
}
