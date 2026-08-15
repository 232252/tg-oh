/**
 * 壁纸数据模型与纯数据解析 (自 WallpaperPanel 拆出)。
 * WallpaperItem 供 WallpaperPanel/WallpaperCloudGrid 引用; parseBackground 纯函数无副作用。
 */

/** 壁纸条目 (从 TDLib Background 解析) */
export interface WallpaperItem {
  id: string;
  name: string;
  /** 'fill' | 'wallpaper' | 'pattern' */
  type: string;
  /** 填充色 (backgroundTypeFill → backgroundFillSolid/Gradient 的首色) */
  primaryColor: number;
  /** 渐变第二色 (0 = 纯色) */
  secondaryColor: number;
  /** 渐变旋转角度 */
  rotationAngle: number;
  /** 图片壁纸 document.local.path (可能为空, 需下载) */
  documentPath: string;
  /** 图片壁纸文件 id (document.thumbnail.file.id 小图优先, 无则回落 document.document.id 原图;
   *  0/缺省 = 无可下载, 网格回退渐变占位; 网格经 MediaStore.download 拉取缩略图。
   *  可选: 既有 WallpaperItem 字面量 (WallpaperThumbnailCache 拷贝/PreviewOverlay 默认) 未含此字段) */
  documentFileId?: number;
  /** 原始 type JSON (用于 setDefaultBackground 透传) */
  rawType: Record<string, Object>;
  /** 是否模糊 (wallpaper 类型) */
  isBlurred: boolean;
  /** 是否移动 (wallpaper/pattern 类型) */
  isMoving: boolean;
}

/** 解析 TDLib Background 对象 → WallpaperItem */
export function parseBackground(bg: Record<string, Object>): WallpaperItem | null {
  try {
    const id = String(bg['id'] || '');
    const name = String(bg['name'] || '');
    const bgType = bg['type'] as Record<string, Object> || {};
    const typeStr = String(bgType['@type'] || '');
    let primaryColor = 0xF3F6FA;
    let secondaryColor = 0;
    let rotationAngle = 0;
    let documentPath = '';
    let isBlurred = false;
    let isMoving = false;
    // 图片壁纸文件 id: document.thumbnail.file.id (小图) 优先, 无则回落 document.document.id (原图);
    // fill 类型 document 为空恒 0 → 网格回退渐变 (与 WallpaperThumbnailCache.extractThumbFileId 同优先级)
    let documentFileId = 0;
    const bgDoc = bg['document'] as Record<string, Object> || {};
    const bgThumb = bgDoc['thumbnail'] as Record<string, Object> || {};
    const bgThumbFile = bgThumb['file'] as Record<string, Object> || {};
    const thumbId = (bgThumbFile['id'] as number) ?? 0;
    if (thumbId > 0) {
      documentFileId = thumbId;
    } else {
      const bgDocFile = bgDoc['document'] as Record<string, Object> || {};
      documentFileId = (bgDocFile['id'] as number) ?? 0;
    }

    if (typeStr === 'backgroundTypeFill') {
      const fill = bgType['fill'] as Record<string, Object> || {};
      const fillType = String(fill['@type'] || '');
      if (fillType === 'backgroundFillSolid') {
        // 注意: 纯黑 color=0 是合法值, 必须用 ?? 而非 ||, 否则被 falsy 吞掉回退浅蓝灰
        primaryColor = Number(fill['color'] ?? 0xF3F6FA);
      } else if (fillType === 'backgroundFillGradient') {
        primaryColor = Number(fill['top_color'] || 0);
        secondaryColor = Number(fill['bottom_color'] || 0);
        rotationAngle = Number(fill['rotation_angle'] || 0);
      } else if (fillType === 'backgroundFillFreeformGradient') {
        const colors = fill['colors'] as number[] || [];
        primaryColor = colors.length > 0 ? colors[0] : 0;
        secondaryColor = colors.length > 1 ? colors[1] : 0;
      }
    } else if (typeStr === 'backgroundTypeWallpaper') {
      isBlurred = Boolean(bgType['is_blurred']);
      isMoving = Boolean(bgType['is_moving']);
      const doc = bg['document'] as Record<string, Object> || {};
      const local = doc['local'] as Record<string, Object> || {};
      documentPath = String(local['path'] || '');
    } else if (typeStr === 'backgroundTypePattern') {
      isMoving = Boolean(bgType['is_moving']);
      const fill = bgType['fill'] as Record<string, Object> || {};
      const fillType = String(fill['@type'] || '');
      if (fillType === 'backgroundFillSolid') {
        // 纯黑 color=0 合法: ?? 而非 || (与 :64 solid 分支同源修复, R52 P2-9 一致)
        primaryColor = Number(fill['color'] ?? 0);
      } else if (fillType === 'backgroundFillGradient') {
        primaryColor = Number(fill['top_color'] || 0);
        secondaryColor = Number(fill['bottom_color'] || 0);
      }
      const doc = bg['document'] as Record<string, Object> || {};
      const local = doc['local'] as Record<string, Object> || {};
      documentPath = String(local['path'] || '');
    } else {
      return null;
    }

    return {
      id, name, type: typeStr,
      primaryColor, secondaryColor, rotationAngle,
      documentPath, documentFileId, rawType: bgType,
      isBlurred, isMoving,
    };
  } catch (e) {
    return null;
  }
}

/** int color (ARGB) → #RRGGBB string (忽略 alpha, 与 HistoryPanel.intToColorStr 一致) */
export function colorToHex(c: number): string {
  const r = (c >> 16) & 0xFF;
  const g = (c >> 8) & 0xFF;
  const b = c & 0xFF;
  return '#' + r.toString(16).padStart(2, '0') + g.toString(16).padStart(2, '0') + b.toString(16).padStart(2, '0');
}

/** 壁纸项是否携带有效填充色 (fill/pattern 类型必有 fill 字段 — TDLib 契约 backgroundTypeFill/Pattern.fill 必填;
 *  wallpaper 图片类型无颜色语义。渲染回退分支按「类型存在性」而非「颜色值 > 0」判定:
 *  纯黑 0x000000 是合法值, 值比较会把黑色吞掉回退占位灰 (R52 P2-9 同源, r53 audit 35 §6 纯黑边界 2 处) */
export function hasFillColor(item: WallpaperItem): boolean {
  return item.type === 'backgroundTypeFill' || item.type === 'backgroundTypePattern';
}
