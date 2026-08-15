/**
 * PC 矢量符号目录 (SymbolGlyph, 鸿蒙6 系统符号库)
 *
 * R55 fix-34: 兼作 PC 共享常量目录, 承接文件夹图标预置表 FOLDER_ICON_PRESETS
 * (emoji 预置, 非系统符号; 见文件尾段)。
 *
 * 统一登记 $r('sys.symbol.xxx') 资源供面板引用 —— 符号名编译期校验,
 * 无效名会导致 BUILD FAILED, 故集中在此一处维护, 引用方只 import 常量。
 * 官方语义: $r('sys.symbol.*') 为鸿蒙系统符号资源 (内置 SF 风格符号集), 仅由
 * SymbolGlyph 组件消费, 渲染为矢量 (无损缩放、fontColor 数组单色着色、随主题变色);
 * 官方建议优先系统符号以保持与系统视觉一致, 无等价符号再走 emoji 回退。
 *
 * 核验来源: 编译实测 + SDK toolchains/id_defined.json (openharmony,
 * 4027 symbol 条目) 逐名核验, 共 65 个有效符号名 (当前导出数, 见下)。
 * 曾尝试无效的: globe / photo / clipboard / internal_storage / rocket /
 * palette / theatermasks / desktopcomputer / shield / ellipsis / music_note /
 * tag / location / megaphone / door / turtle / chart_bar / shippingbox (对应行暂用 emoji 回退)。
 * 权威符号名表: SDK toolchains/id_defined.json (7495 项, 含布局资源需甄别)。
 */
export const SYM_BELL = $r('sys.symbol.bell');
export const SYM_LOCK = $r('sys.symbol.lock');
export const SYM_KEY = $r('sys.symbol.key');
export const SYM_PHONE = $r('sys.symbol.phone');
export const SYM_MESSAGE = $r('sys.symbol.message');
export const SYM_INFO = $r('sys.symbol.info_circle');
export const SYM_DOWNLOAD = $r('sys.symbol.arrow_down_circle');
export const SYM_GEAR = $r('sys.symbol.gearshape');
export const SYM_SEARCH = $r('sys.symbol.magnifyingglass');
export const SYM_STAR = $r('sys.symbol.star');
export const SYM_DOC = $r('sys.symbol.doc');
export const SYM_FOLDER = $r('sys.symbol.folder');
export const SYM_PERSON = $r('sys.symbol.person');
export const SYM_PERSON_SQUARE_FILL = $r('sys.symbol.person_square_fill'); // 🖼 背景虚化 (F06; 人物取景符号, 隐喻主体抠像; 名已核验: 26.0.0 id_defined.json 含 person_square_fill)
export const SYM_CAMERA = $r('sys.symbol.camera');
export const SYM_SWITCH_CAMERA = $r('sys.symbol.arrow_triangle_2_circlepath_camera'); // 🔄 切换摄像头 (id_defined.json 逐名核验: 20/23/26 三版本 symbol 条目均含; 编译实测已通过, 编译为资源 ID 125832425, 见 entry 构建缓存 PCSymbols.ts)
export const SYM_VIDEO = $r('sys.symbol.video');
export const SYM_MIC = $r('sys.symbol.mic');
// 经编译验证的候选符号 (无效名随即移除)
export const SYM_STORAGE = $r('sys.symbol.storagebox');
export const SYM_PALETTE = $r('sys.symbol.paintpalette');
export const SYM_MOON = $r('sys.symbol.moon'); // 🌙 夜间模式快捷开关 (id_defined.json 逐名核验: 20/23/26 三版本 symbol 条目均含, R52 X22)
export const SYM_DESKTOP = $r('sys.symbol.desktop');
export const SYM_TRASH = $r('sys.symbol.trash');
export const SYM_PAPERPLANE = $r('sys.symbol.paperplane');
export const SYM_DOWNLOAD2 = $r('sys.symbol.download');
export const SYM_CLOCK = $r('sys.symbol.clock');
export const SYM_SPEAKER = $r('sys.symbol.speaker');
export const SYM_BOOKMARK = $r('sys.symbol.bookmark');
export const SYM_REFRESH = $r('sys.symbol.arrow_clockwise');
export const SYM_GROUP = $r('sys.symbol.person_2');
export const SYM_PLUS = $r('sys.symbol.plus');
export const SYM_XMARK = $r('sys.symbol.xmark');
export const SYM_CHECKMARK = $r('sys.symbol.checkmark');
export const SYM_CHEVRON_RIGHT = $r('sys.symbol.chevron_right');
export const SYM_PLAY = $r('sys.symbol.play');
export const SYM_PAUSE = $r('sys.symbol.pause');
// 经 id_defined.json 逐名核验的候选符号 (photo/globe/shield/ellipsis/
// music_note/tag/location 等无对应符号, 沿用 emoji 回退)
export const SYM_PAPERCLIP = $r('sys.symbol.paperclip'); // 📎 附件
export const SYM_ENVELOPE = $r('sys.symbol.envelope'); // 📨 入群申请/邮件
export const SYM_PIN = $r('sys.symbol.pin'); // 📌 置顶
export const SYM_LINK = $r('sys.symbol.link'); // 🔗 链接
export const SYM_EDIT = $r('sys.symbol.square_and_pencil'); // ✏️/✎/📝 编辑
export const SYM_CROWN = $r('sys.symbol.crown'); // 👑 群主
export const SYM_BOLT = $r('sys.symbol.bolt'); // ⚡ 快速
export const SYM_EYE = $r('sys.symbol.eye'); // 👁 谁已读
export const SYM_BELL_SLASH = $r('sys.symbol.bell_slash'); // 🔕 静音
export const SYM_SPEAKER_SLASH = $r('sys.symbol.speaker_slash'); // 🔇 静音
export const SYM_SPEAKER_WAVE = $r('sys.symbol.speaker_wave_2'); // 🔊 音量
export const SYM_CALENDAR = $r('sys.symbol.calendar'); // 📅 日期
export const SYM_MUSIC_NOTE = $r('sys.symbol.music_note_list'); // 🎵 音频
export const SYM_FILM = $r('sys.symbol.film'); // 🎬 视频
export const SYM_DOC_TEXT = $r('sys.symbol.doc_text'); // 🗒 文本文档
export const SYM_BOOK = $r('sys.symbol.book'); // 📕 PDF 文档
export const SYM_MORE = $r('sys.symbol.more'); // ⋯ 更多
export const SYM_QUESTION = $r('sys.symbol.questionmark_circle_fill'); // ❓ FAQ
export const SYM_EXCLAMATION = $r('sys.symbol.exclamationmark_triangle'); // ⚠ 警告
export const SYM_HOURGLASS = $r('sys.symbol.hourglass'); // ⏳ 等待
export const SYM_ALARM = $r('sys.symbol.alarm'); // ⏰ 定时
export const SYM_STOP = $r('sys.symbol.stop_circle'); // ⏹ 停止
export const SYM_SMILE = $r('sys.symbol.face_smiling'); // 😊 表情面板
export const SYM_PHONE_DOWN = $r('sys.symbol.phone_down_fill'); // 📵 未接来电
export const SYM_ARROW_UP = $r('sys.symbol.arrow_up'); // ↑ 上移
export const SYM_ARROW_DOWN = $r('sys.symbol.arrow_down'); // ↓ 下移
export const SYM_ARROW_UP_RIGHT = $r('sys.symbol.arrow_up_right'); // ↗ 外链
export const SYM_TEXTFORMAT = $r('sys.symbol.textformat'); // 🔠 界面缩放
export const SYM_REPLY = $r('sys.symbol.arrowshape_turn_up_left'); // ↩ 回复
export const SYM_FORWARD = $r('sys.symbol.arrowshape_turn_up_right'); // ➦ 转发

/** 文件夹图标预置项 (emoji 用于 UI 展示, name 为 chatFolderIcon 传输值) */
export interface FolderIconPreset {
  emoji: string;
  name: string;
}

/** 文件夹图标预置表 (30 项, 与 TDLib DialogFilter::init_icon_names / tl:3421-3423 一一对应;
 *  原始 emoji 会被 TDLib 以 "Invalid icon name specified" 拒收, 传输必须用 name;
 *  R55 fix-34: 由 FolderSideBar.FOLDER_ICONS / FolderManagerPanel.FOLDER_ICON_PRESETS
 *  双副本下沉共享 — 两份原为逐字节一致 (R55 第一轮核验), 消除跨 feature 漂移风险) */
export const FOLDER_ICON_PRESETS: FolderIconPreset[] = [
  { emoji: '💬', name: 'All' },
  { emoji: '✅', name: 'Unread' },
  { emoji: '🔔', name: 'Unmuted' },
  { emoji: '🤖', name: 'Bots' },
  { emoji: '📢', name: 'Channels' },
  { emoji: '👥', name: 'Groups' },
  { emoji: '👤', name: 'Private' },
  { emoji: '📁', name: 'Custom' },
  { emoji: '📋', name: 'Setup' },
  { emoji: '🐱', name: 'Cat' },
  { emoji: '👑', name: 'Crown' },
  { emoji: '⭐️', name: 'Favorite' },
  { emoji: '🌹', name: 'Flower' },
  { emoji: '🎮', name: 'Game' },
  { emoji: '🏠', name: 'Home' },
  { emoji: '❤️', name: 'Love' },
  { emoji: '🎭', name: 'Mask' },
  { emoji: '🍸', name: 'Party' },
  { emoji: '⚽️', name: 'Sport' },
  { emoji: '🎓', name: 'Study' },
  { emoji: '📈', name: 'Trade' },
  { emoji: '✈️', name: 'Travel' },
  { emoji: '💼', name: 'Work' },
  { emoji: '🛫', name: 'Airplane' },
  { emoji: '📕', name: 'Book' },
  { emoji: '💡', name: 'Light' },
  { emoji: '👍', name: 'Like' },
  { emoji: '💰', name: 'Money' },
  { emoji: '🎵', name: 'Note' },
  { emoji: '🎨', name: 'Palette' },
];
