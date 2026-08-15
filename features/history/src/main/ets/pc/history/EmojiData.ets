/**
 * Emoji 分类数据表 (自 EmojiPanel 拆出, 纯数据无 UI 无逻辑)。
 * 9 分类 emoji + 中英文关键词表; 首 Tab "最近使用" 为 AppConfig 动态数据源, 不在此列。
 * 另含 emoji 短码联想表 EMOJI_SUGGEST (自 EmojiSuggestData 迁入; 原文件保留 export 转发, 调用方 import 路径零改动)。
 *
 * 【R24 FIX-42a-7 决策: 数据表不资源化 (运行数据)】
 * 本文件全部内容为运行期检索/渲染数据, 而非 UI 展示文案, 硬编码中文不转 $r()/rs() 资源:
 * 1. EMOJI_KEYWORDS 是关键词包含匹配的检索索引 (EmojiPanel 搜索: 输入 '笑'/'love'/'咖啡'
 *    均可命中), 中英文并列是数据内容本身; 资源化会把"数据"错当"翻译文案", 破坏检索语义。
 * 2. EMOJI_CATEGORIES/EMOJI_SUGGEST 为 emoji 枚举与短码表, 天然语言无关, 无资源化对象。
 * 3. UI 层可见文案 (分类 tab/搜索提示/空态等) 已独立走 rs() 资源化, 见 EmojiPanel
 *    (tab_recent/tab_animals/tab_food/emoji_search_hint/emoji_no_match 等 key, entry +
 *    features/history base/en_US 双持; tab_emoji/tab_activities/tab_travel/tab_objects/
 *    tab_symbols/tab_flags 落库 features/history base/en_US — 经 EmojiPanel.emojiTabLabel
 *    rs(keys[idx]) 变量取词, check_dead_keys 判存疑属预期, 不得删除)。
 * 4. 若未来需要按语言分区检索, 应扩展为数据驱动的关键词表 (按语言分区加载), 而非接入
 *    鸿蒙资源系统 — 资源系统面向 UI 展示文案, 不承载检索索引 (同 R23 数据字典/契约串原则)。
 * 复扫工具命中本文件的中文字面量均属此"设计性跳过"类别, 非资源化缺口。
 */

/** Emoji 分类定义 */
export interface EmojiCategory {
  icon: string;
  emojis: string[];
}

/** 9 分类 emoji 数据 (Tab 顺序: 最近热门/表情/动物/食物/活动/旅行/物品/符号/旗帜;
 *  旗帜类 30 个 = Android EmojiData.java data[11] 前 30, R46 A9 落地) */
export const EMOJI_CATEGORIES: EmojiCategory[] = [
  {
    icon: '🕘',
    // R61 (00-VERIFY P1): 分类0 原为"表情"分类前 30 个的精确子集 → 面板内整段重复。
    // 改为跨分类常用精选 (与其余 8 分类零交集), 承载"常用/最近"回退语义不变
    // (EmojiPanel 最近 tab 空时回退本集合)
    emojis: [
      '❤', '👍', '🔥', '😍', '😂', '🎉', '🙏', '😘', '💯', '🤣',
      '👏', '✨', '🥰', '😊', '💪', '😭', '🎂', '🌹', '😎', '✅',
      '🐶', '🍀', '⚽', '🎵', '🚀', '🌙', '💡', '🎯', '🌈', '🦄',
    ],
  },
  {
    icon: '😀',
    emojis: [
      '😀', '😃', '😄', '😁', '😆', '🥹', '😅', '😂', '🤣', '🥲',
      '☺', '😊', '😇', '🙂', '🙃', '😉', '😌', '😍', '🥰', '😘',
      '😗', '😙', '😚', '😋', '😛', '😝', '😜', '🤪', '🤨', '🧐',
      '🤓', '😎', '🥸', '🤩', '🥳', '🙂‍↕', '😏', '😒', '🙂‍↔', '😞',
      '😔', '😟', '😕', '🙁', '☹', '😣', '😖', '😫', '😩', '🥺',
      '😢', '😭', '😤', '😠', '😡', '🤬', '🤯', '😳', '🥵', '🥶',
      '😶‍🌫', '😱', '😨', '😰', '😥', '😓', '🤗', '🤔', '🫣', '🤭',
      '🫢', '🫡', '🤫', '🫠', '🤥', '😶', '🫥', '😐', '🫤', '😑',
      '🫨', '😬', '🙄', '😯', '😦', '😧', '😮', '😲', '🥱',
    ],
  },
  {
    icon: '🐶',
    emojis: [
      '🐶', '🐱', '🐭', '🐹', '🐰', '🦊', '🐻', '🐼', '🐻‍❄', '🐨',
      '🐯', '🦁', '🐮', '🐷', '🐽', '🐸', '🐵', '🙈', '🙉', '🙊',
      '🐒', '🐔', '🐧', '🐦', '🐤', '🐣', '🐥', '🪿', '🦆', '🐦‍⬛',
      '🦅', '🦉', '🦇', '🐺', '🐗', '🐴', '🦄', '🫎', '🐝', '🪱',
      '🐛', '🦋', '🐌', '🐞', '🐜', '🪰', '🪲', '🪳', '🦟', '🦗',
      '🕷', '🕸', '🦂', '🐢', '🐍', '🦎', '🦖', '🦕', '🐙', '🦑',
      '🪼', '🦐', '🦞', '🦀', '🐡', '🐠', '🐟', '🐬', '🐳', '🐋',
      '🫍', '🦈', '🦭', '🐊', '🐅', '🐆', '🦓', '🦍', '🦧', '🫈',
      '🦣', '🐘', '🦛', '🦏', '🐪',
    ],
  },
  {
    icon: '🍔',
    emojis: [
      '🍏', '🍎', '🍐', '🍊', '🍋', '🍋‍🟩', '🍌', '🍉', '🍇', '🍓',
      '🫐', '🍈', '🍒', '🍑', '🥭', '🍍', '🥥', '🥝', '🍅', '🍆',
      '🥑', '🫛', '🥦', '🥬', '🥒', '🌶', '🫑', '🌽', '🥕', '🫒',
      '🧄', '🧅', '🥔', '🫜', '🍠', '🫚', '🥐', '🥯', '🍞', '🥖',
      '🥨', '🧀', '🥚', '🍳', '🧈', '🥞', '🧇', '🥓', '🥩', '🍗',
      '🍖', '🦴', '🌭', '🍔', '🍟', '🍕', '🫓', '🥪', '🥙', '🧆',
      '🌮', '🌯', '🫔', '🥗', '🥘', '🫕', '🥫', '🫙', '🍝', '🍜',
      '🍲', '🍛', '🍣', '🍱', '🥟', '🦪', '🍤', '🍙', '🍚', '🍘',
      '🍥', '🥠', '🥮', '🍢', '🍡',
    ],
  },
  {
    icon: '⚽',
    emojis: [
      '⚽', '🏀', '🏈', '⚾', '🥎', '🎾', '🏐', '🏉', '🥏', '🎱',
      '🪀', '🏓', '🏸', '🏒', '🏑', '🥍', '🏏', '🪃', '🥅', '⛳',
      '🪁', '🛝', '🏹', '🎣', '🤿', '🥊', '🥋', '🎽', '🛹', '🛼',
      '🛷', '⛸', '🥌', '🎿', '⛷', '🏂', '🪂', '🏋‍♀', '🏋🏻‍♀', '🏋🏼‍♀',
      '🏋🏽‍♀', '🏋🏾‍♀', '🏋🏿‍♀', '🏋', '🏋🏻', '🏋🏼', '🏋🏽', '🏋🏾', '🏋🏿', '🏋‍♂',
      '🏋🏻‍♂', '🏋🏼‍♂', '🏋🏽‍♂', '🏋🏾‍♂', '🏋🏿‍♂', '🤼‍♀', '🤼', '🤼‍♂', '🤸‍♀', '🤸🏻‍♀',
      '🤸🏼‍♀', '🤸🏽‍♀', '🤸🏾‍♀', '🤸🏿‍♀', '🤸', '🤸🏻', '🤸🏼', '🤸🏽', '🤸🏾', '🤸🏿',
      '🤸‍♂', '🤸🏻‍♂', '🤸🏼‍♂', '🤸🏽‍♂', '🤸🏾‍♂',
    ],
  },
  {
    icon: '✈️',
    emojis: [
      '🚗', '🚕', '🚙', '🚌', '🚎', '🏎', '🚓', '🚑', '🚒', '🚐',
      '🛻', '🚚', '🚛', '🚜', '🦯', '🦽', '🦼', '🩼', '🛴', '🚲',
      '🛵', '🏍', '🛺', '🛞', '🚨', '🚔', '🚍', '🚘', '🚖', '🚡',
      '🚠', '🚟', '🚃', '🚋', '🚞', '🚝', '🚄', '🚅', '🚈', '🚂',
      '🚆', '🚇', '🚊', '🚉', '✈', '🛫', '🛬', '🛩', '💺', '🛰',
      '🚀', '🛸', '🚁', '🛶', '⛵', '🚤', '🛥', '🛳', '⛴', '🚢',
      '🛟', '⚓', '🪝', '⛽', '🚧', '🚦', '🚥', '🚏', '🗺', '🗿',
    ],
  },
  {
    icon: '💡',
    emojis: [
      '⌚', '📱', '📲', '💻', '⌨', '🖥', '🖨', '🖱', '🖲', '🕹',
      '🗜', '💽', '💾', '💿', '📀', '📼', '📷', '📸', '📹', '🎥',
      '📽', '🎞', '📞', '☎', '📟', '📠', '📺', '📻', '🎙', '🎚',
      '🎛', '🧭', '⏱', '⏲', '⏰', '🕰', '⌛', '⏳', '📡', '🔋',
      '🪫', '🔌', '💡', '🔦', '🕯', '🪔', '🧯', '🛢', '💸', '💵',
      '💴', '💶', '💷', '🪙', '💰', '💳', '🪪', '💎', '🪎', '⚖',
      '🪜', '🧰', '🪛', '🔧', '🔨',
    ],
  },
  {
    icon: '✅',
    emojis: [
      '🩷', '❤', '🧡', '💛', '💚', '🩵', '💙', '💜', '🖤', '🩶',
      '🤍', '🤎', '💔', '❤‍🔥', '❤‍🩹', '❣', '💕', '💞', '💓', '💗',
      '💖', '💘', '💝', '💟', '☮', '✝', '☪', '🕉', '☸', '🪯',
      '✡', '🔯', '🕎', '☯', '☦', '🛐', '⛎', '♈', '♉', '♊',
      '♋', '♌', '♍', '♎', '♏', '♐', '♑', '♒', '♓', '🆔',
      '⚛', '🉑', '☢', '☣', '📴', '📳', '🈶', '🈚', '🈸', '🈺',
      '🈷', '✴', '🆚', '💮', '🉐', '㊙', '㊗', '🈴', '🈵', '🈹',
    ],
  },
  {
    icon: '🏳️',
    emojis: [
      '🏳', '🏴', '🏴‍☠', '🏁', '🚩', '🏳‍🌈', '🏳‍⚧', '🇺🇳', '🇦🇫', '🇦🇽',
      '🇦🇱', '🇩🇿', '🇦🇸', '🇦🇩', '🇦🇴', '🇦🇮', '🇦🇶', '🇦🇬', '🇦🇷', '🇦🇲',
      '🇦🇼', '🇦🇺', '🇦🇹', '🇦🇿', '🇧🇸', '🇧🇭', '🇧🇩', '🇧🇧', '🇧🇾', '🇧🇪',
    ],
  },
];

/** Emoji 关键词表构建 (中英文, 覆盖高频表情)。
 *  未列入的 emoji 不可被搜到 (接受此取舍换取不引入大表依赖)。
 *  模块级常量只构建一次 (原组件内按需缓存, 语义不变)。
 *  注: 关键词为检索数据 (见文件头 R24 FIX-42a-7 决策), 不资源化 — 中英文并列是内容本身。 */
function buildEmojiKeywordMap(): Map<string, string> {
  const m: Map<string, string> = new Map();
  m.set('😀', '笑 happy smile 开心 哈');
  m.set('😁', '笑 grin 咧嘴 开心');
  m.set('😂', '笑 cry laugh 哭 大笑 哈哈');
  m.set('🤣', '笑 laugh rollover 笑死 大笑');
  m.set('😃', '笑 smile happy 开心');
  m.set('😄', '笑 smile happy 开心');
  m.set('😅', '笑 sweat laugh 汗 尴尬');
  m.set('😆', 'laugh 哈哈 大笑');
  m.set('😉', 'wink 眨眼');
  m.set('😊', 'smile blush 害羞 微笑 开心');
  m.set('😍', 'love heart eyes 爱 喜欢 心');
  m.set('😘', 'kiss love 亲 么么');
  m.set('😜', 'wink tongue 吐舌 眨眼');
  m.set('🤪', 'crazy zany 疯 鬼脸');
  m.set('😎', 'cool sunglass 酷 帅');
  m.set('🤔', 'think 考虑 想 思考');
  m.set('😴', 'sleep 睡 困');
  m.set('🥱', 'yawn 打哈欠 困');
  m.set('😭', 'cry sob 哭 大哭');
  m.set('😱', 'scream fear 吓 害怕 惊');
  m.set('🤗', 'hug 拥抱 抱');
  m.set('😇', 'angel halo 天使 善');
  m.set('🥰', 'love heart 爱 喜欢');
  m.set('🤯', 'shock mind explode 炸 惊');
  m.set('😠', 'angry rage 怒 生气');
  m.set('🥶', 'cold freeze 冷 冻');
  m.set('🤒', 'sick thermometer 病 发烧');
  m.set('👍', 'thumbs up like 赞 好 是');
  m.set('👎', 'thumbs down dislike 踩 差 不');
  m.set('👏', 'clap 鼓掌');
  m.set('🙏', 'pray thanks 拜 求 谢谢');
  m.set('💪', 'muscle strong 力量 强');
  m.set('🤝', 'handshake shake 握手 合作');
  m.set('✌️', 'victory peace 耶 胜利');
  m.set('❤️', 'love heart red 爱 心 红心');
  m.set('🧡', 'love heart orange 爱 心 橙');
  m.set('💛', 'love heart yellow 爱 心 黄');
  m.set('💚', 'love heart green 爱 心 绿');
  m.set('💙', 'love heart blue 爱 心 蓝');
  m.set('💜', 'love heart purple 爱 心 紫');
  m.set('💔', 'broken heart 分手 伤心 碎');
  m.set('🔥', 'fire hot 火 燃');
  m.set('🎉', 'party celebrate 庆祝 派对');
  m.set('🎁', 'gift present 礼物');
  m.set('💰', 'money 钱 财');
  m.set('⚽', 'football soccer 足球 球');
  m.set('🏀', 'basketball 篮球 球');
  m.set('🐶', 'dog 狗');
  m.set('🐱', 'cat 猫');
  m.set('🐭', 'mouse mouse 鼠');
  m.set('🐰', 'rabbit bunny 兔');
  m.set('🐻', 'bear 熊');
  m.set('🐼', 'panda 熊猫');
  m.set('🐨', 'koala 考拉 树袋熊');
  m.set('🐯', 'tiger 老虎');
  m.set('🦁', 'lion 狮子');
  m.set('🐮', 'cow 牛');
  m.set('🐷', 'pig 猪');
  m.set('🐸', 'frog 青蛙');
  m.set('🐵', 'monkey 猴');
  m.set('🍎', 'apple 苹果');
  m.set('🍌', 'banana 香蕉');
  m.set('🍉', 'watermelon 西瓜');
  m.set('🍇', 'grape 葡萄');
  m.set('🍓', 'strawberry 草莓');
  m.set('🍒', 'cherry 樱桃');
  m.set('🍑', 'peach 桃');
  m.set('🍔', 'burger hamburger 汉堡');
  m.set('🍕', 'pizza 披萨');
  m.set('🍟', 'fries 薯条');
  m.set('🍜', 'noodle ramen 面 拉');
  m.set('🍣', 'sushi 寿司');
  m.set('🍰', 'cake dessert 蛋糕 甜点');
  m.set('☕', 'coffee 咖啡');
  m.set('🍺', 'beer 啤酒');
  m.set('🍷', 'wine 红酒 酒');
  m.set('🚗', 'car 车 汽车');
  m.set('✈️', 'plane flight 飞机 飞');
  m.set('🚀', 'rocket 火箭');
  m.set('⌚', 'watch 表 手表');
  m.set('📱', 'phone mobile 手机');
  m.set('💻', 'laptop computer 电脑 笔记本');
  m.set('💡', 'bulb idea 灯泡 想法 主意');
  m.set('📷', 'camera photo 相机 照片');
  m.set('❄️', 'snow cold 雪 冷');
  m.set('☀️', 'sun 太阳 晴');
  m.set('🌙', 'moon 月亮 晚安');
  m.set('⭐', 'star 星');
  m.set('🌈', 'rainbow 彩虹');
  m.set('☔', 'rain umbrella 雨 伞');
  m.set('✅', 'check yes 对 好 确认');
  m.set('❌', 'cross no 错 不 叉');
  m.set('❓', 'question 问 疑问');
  m.set('❗', 'exclamation 感叹 注意');
  m.set('💯', 'hundred 100 满 赞');
  // R40 FIX-05 扩充 200 条 (gemoji 代理源英文 tags/主别名 + 手写中文; 中英并列, 与既有格式一致;
  // 覆盖分类表面缺词 emoji, 排序按肤色手势/分类热度/短码值优先级; 冲突以既有 95 条为准)
  m.set('🏂', 'snowboarder 滑雪 单板');
  m.set('🏋️', 'gym workout weight lifting 举重 健身 锻炼');
  m.set('🤼', 'wrestling 摔跤 格斗');
  m.set('🤸', 'cartwheeling 翻跟头 侧手翻');
  m.set('🤺', 'person fencing 击剑 剑');
  m.set('⛹️', 'basketball bouncing ball person 运球 打球');
  m.set('🤾', 'handball person 手球');
  m.set('🏌️', 'golfing 高尔夫 击球');
  m.set('🏇', 'horse racing 赛马 骑马');
  m.set('🧘', 'meditation lotus position 冥想 打坐 瑜伽');
  m.set('🏄', 'surfer 冲浪');
  m.set('🏊', 'swimmer 游泳');
  m.set('🤽', 'water polo 水球');
  m.set('🚣', 'rowboat 划船');
  m.set('🧗', 'bouldering climbing 攀岩 爬山');
  m.set('🚴', 'bicyclist 骑车 自行车');
  m.set('🚵', 'mountain bicyclist 山地车 骑行');
  m.set('☝️', 'point up 指 上 顶');
  m.set('✊', 'power fist raised 拳头 加油 力量');
  m.set('✋', 'highfive stop hand 手 举手 击掌');
  m.set('👇', 'point down 指 下');
  m.set('👈', 'point left 左 指');
  m.set('👉', 'point right 右 指');
  m.set('👋', 'goodbye wave 再见 挥手 拜拜');
  m.set('👌', 'ok hand 可以 好 没问题');
  m.set('🖐️', 'raised hand fingers splayed 手掌 举手');
  m.set('🤘', 'metal 摇滚 金属礼');
  m.set('🤙', 'call me hand 打电话 联系');
  m.set('🤞', 'luck hopeful crossed fingers 好运 祈祷 许愿');
  m.set('🤟', 'love you gesture 爱你');
  m.set('🕘', 'clock9 九点 钟');
  m.set('😋', 'tongue lick yum 好吃 馋 美味');
  m.set('😗', 'kissing 亲亲 亲');
  m.set('😙', 'kissing smiling eyes 亲亲 吻');
  m.set('😚', 'kissing closed eyes 亲亲 闭眼');
  m.set('🤭', 'quiet whoops hand over mouth 捂嘴 偷笑 嘘');
  m.set('🤫', 'silence quiet shushing face 嘘 安静 小声');
  m.set('🤥', 'liar lying face 说谎 撒谎 骗子');
  m.set('😶', 'mute silence no mouth 无语 沉默 没嘴');
  m.set('😐', 'meh neutral face 无奈 面无表情 一般');
  m.set('😑', 'expressionless 无语 面无表情');
  m.set('😬', 'grimacing 尴尬 咧嘴');
  m.set('🙄', 'roll eyes 翻白眼 无语');
  m.set('😯', 'silence speechless hushed 惊讶 安静 愣住');
  m.set('😪', 'tired sleepy 困 犯困 困倦');
  m.set('😌', 'whew relieved 放松 如释重负');
  m.set('😛', 'stuck out tongue 吐舌 调皮');
  m.set('😝', 'prank stuck out tongue closed eyes 吐舌 调皮');
  m.set('🤤', 'drooling face 流口水 馋');
  m.set('😒', 'meh unamused 不满 无语 嫌弃');
  m.set('😓', 'sweat 汗 冷汗 压力');
  m.set('😔', 'pensive 失落 难过 忧愁');
  m.set('😕', 'confused 困惑 迷茫 不解');
  m.set('🙃', 'upside down face 倒 反 开玩笑');
  m.set('🤑', 'rich money mouth face 发财 有钱 钱');
  m.set('😲', 'amazed gasp astonished 震惊 惊讶 哇');
  m.set('☹️', 'frowning face 皱眉 难过 不高兴');
  m.set('🙁', 'slightly frowning face 难过 皱眉 委屈');
  m.set('😖', 'confounded 纠结 苦恼 抓狂');
  m.set('😞', 'sad disappointed 失望 难过');
  m.set('😟', 'nervous worried 担心 焦虑 紧张');
  m.set('😤', 'smug triumph 生气 不服 哼');
  m.set('😢', 'sad tear cry 哭 流泪 伤心');
  m.set('😦', 'frowning 惊讶 皱眉');
  m.set('😧', 'stunned anguished 痛苦 惊愕 难受');
  m.set('😨', 'scared shocked oops fearful 害怕 惊吓 恐惧');
  m.set('😩', 'tired weary 累 疲惫 崩溃');
  m.set('😳', 'flushed 脸红 害羞 尴尬');
  m.set('🐹', 'pet hamster 仓鼠 宠物');
  m.set('🦊', 'fox face 狐狸');
  m.set('🙈', 'monkey blind ignore see no evil 捂眼 不看 非礼勿视');
  m.set('🙉', 'monkey deaf hear no evil 捂耳 不听');
  m.set('🙊', 'monkey mute hush speak no evil 捂嘴 不说');
  m.set('🐔', 'chicken 鸡 小鸡');
  m.set('🐧', 'penguin 企鹅');
  m.set('🐦', 'bird 鸟 小鸟');
  m.set('🐤', 'baby chick 小鸡 雏鸟');
  m.set('🦆', 'duck 鸭子');
  m.set('🦅', 'eagle 鹰');
  m.set('🦉', 'owl 猫头鹰');
  m.set('🦇', 'bat 蝙蝠');
  m.set('🐺', 'wolf 狼');
  m.set('🐗', 'boar 野猪');
  m.set('🐴', 'horse 马');
  m.set('🦄', 'unicorn 独角兽');
  m.set('🐝', 'bee 蜜蜂');
  m.set('🦋', 'butterfly 蝴蝶');
  m.set('🐌', 'slow snail 蜗牛 慢');
  m.set('🐞', 'bug lady beetle 瓢虫 甲虫');
  m.set('🐜', 'ant 蚂蚁');
  m.set('🦗', 'cricket 蟋蟀 蚂蚱');
  m.set('🕷️', 'spider 蜘蛛');
  m.set('🦂', 'scorpion 蝎子');
  m.set('🐢', 'slow turtle 乌龟 慢');
  m.set('🐍', 'snake 蛇');
  m.set('🦎', 'lizard 蜥蜴');
  m.set('🐙', 'octopus 章鱼');
  m.set('🦑', 'squid 鱿鱼');
  m.set('🦀', 'crab 螃蟹');
  m.set('🐡', 'blowfish 河豚');
  m.set('🐠', 'tropical fish 热带鱼');
  m.set('🐟', 'fish 鱼');
  m.set('🐬', 'dolphin 海豚');
  m.set('🐳', 'sea whale 鲸鱼');
  m.set('🐋', 'whale2 鲸');
  m.set('🦈', 'shark 鲨鱼');
  m.set('🐊', 'crocodile 鳄鱼');
  m.set('🐅', 'tiger2 虎');
  m.set('🐆', 'leopard 豹 猎豹');
  m.set('🦓', 'zebra 斑马');
  m.set('🦍', 'gorilla 大猩猩');
  m.set('🐘', 'elephant 大象');
  m.set('🦛', 'hippopotamus 河马');
  m.set('🦏', 'rhinoceros 犀牛');
  m.set('🐪', 'desert dromedary camel 骆驼');
  m.set('🍏', 'fruit green apple 苹果 青苹果 水果');
  m.set('🍐', 'pear 梨');
  m.set('🍊', 'tangerine 橘子 橙子 柑');
  m.set('🍋', 'lemon 柠檬');
  m.set('🫐', 'blueberries 蓝莓');
  m.set('🍈', 'melon 甜瓜 瓜');
  m.set('🥭', 'mango 芒果');
  m.set('🍍', 'pineapple 菠萝 凤梨');
  m.set('🥥', 'coconut 椰子');
  m.set('🥝', 'kiwi fruit 猕猴桃 奇异果');
  m.set('🍅', 'tomato 西红柿 番茄');
  m.set('🥑', 'avocado 牛油果 鳄梨');
  m.set('🥦', 'broccoli 西兰花 花椰菜');
  m.set('🥬', 'leafy green 青菜 蔬菜');
  m.set('🥒', 'cucumber 黄瓜');
  m.set('🌽', 'corn 玉米');
  m.set('🥕', 'carrot 胡萝卜');
  m.set('🧄', 'garlic 大蒜 蒜');
  m.set('🧅', 'onion 洋葱');
  m.set('🥔', 'potato 土豆 马铃薯');
  m.set('🍠', 'sweet potato 红薯 地瓜');
  m.set('🥐', 'croissant 羊角包 可颂 牛角包');
  m.set('🥯', 'bagel 贝果 面包圈');
  m.set('🍞', 'toast bread 面包 吐司');
  m.set('🥖', 'baguette bread 法棍 法式面包');
  m.set('🥨', 'pretzel 椒盐卷饼');
  m.set('🧀', 'cheese 奶酪 芝士');
  m.set('🥚', 'egg 鸡蛋 蛋');
  m.set('🍳', 'breakfast fried egg 煎蛋 早餐 鸡蛋');
  m.set('🧈', 'butter 黄油 奶油');
  m.set('🥞', 'pancakes 松饼 煎饼');
  m.set('🧇', 'waffle 华夫饼');
  m.set('🥓', 'bacon 培根');
  m.set('🥩', 'cut meat 肉 牛排 生肉');
  m.set('🍗', 'meat chicken poultry leg 鸡腿 肉');
  m.set('🍖', 'meat bone 排骨 肉');
  m.set('🌭', 'hotdog 热狗');
  m.set('🥪', 'sandwich 三明治');
  m.set('🥙', 'stuffed flatbread 肉夹馍 卷饼');
  m.set('🧆', 'falafel 炸豆丸 沙拉三明治');
  m.set('🌮', 'taco 玉米饼 墨西哥卷');
  m.set('🌯', 'burrito 墨西哥卷饼');
  m.set('🥗', 'green salad 沙拉 蔬菜沙拉');
  m.set('🥘', 'paella curry shallow pan food 烩饭 海鲜饭 咖喱');
  m.set('🍝', 'pasta spaghetti 意面 意大利面');
  m.set('🍱', 'bento 便当 盒饭');
  m.set('🍛', 'curry 咖喱 咖喱饭');
  m.set('🍲', 'stew 炖菜 火锅 汤锅');
  m.set('🏈', 'sports football 橄榄球');
  m.set('⚾', 'sports baseball 棒球');
  m.set('🥎', 'softball 垒球');
  m.set('🎾', 'sports tennis 网球');
  m.set('🏐', 'volleyball 排球');
  m.set('🏉', 'rugby football 英式橄榄球');
  m.set('🥏', 'flying disc 飞盘');
  m.set('🎱', 'pool billiards 8ball 台球 桌球 斯诺克');
  m.set('🪀', 'yo 悠悠球');
  m.set('🏓', 'ping pong 乒乓球');
  m.set('🏸', 'badminton 羽毛球');
  m.set('🏒', 'ice hockey 冰球');
  m.set('🏑', 'field hockey 曲棍球');
  m.set('🥍', 'lacrosse 长曲棍球');
  m.set('🏏', 'cricket game 板球');
  m.set('🥅', 'goal net 球门 射门');
  m.set('⛳', 'golf 高尔夫 球洞');
  m.set('🪁', 'kite 风筝');
  m.set('🏹', 'archery bow arrow 射箭 弓箭');
  m.set('🎣', 'fishing pole fish 钓鱼 鱼竿');
  m.set('🤿', 'diving mask 潜水 潜水面罩');
  m.set('🥊', 'boxing glove 拳击 拳套');
  m.set('🥋', 'martial arts uniform 武术 空手道');
  m.set('🎽', 'marathon running shirt sash 跑步 马拉松 背心');
  m.set('🛹', 'skateboard 滑板');
  m.set('🛼', 'roller skate 轮滑 旱冰');
  m.set('🛷', 'sled 雪橇');
  m.set('⛸️', 'skating ice skate 滑冰 溜冰');
  m.set('🎿', 'ski 滑雪 双板');
  m.set('⛷️', 'skier 滑雪 雪');
  m.set('🏆', 'award contest winner trophy 奖杯 冠军 获奖');
  m.set('🚕', 'taxi 出租车 的士');
  m.set('🚙', 'blue car 车 越野车');
  m.set('🚌', 'bus 公交车 巴士');
  m.set('🚎', 'trolleybus 电车 无轨电车');
  m.set('🏎️', 'racing car 赛车 跑车');
  m.set('🚓', 'police car 警车');
  return m;
}

/** Emoji 关键词表 (中英文, 覆盖高频表情; 模块级只构建一次) */
export const EMOJI_KEYWORDS: Map<string, string> = buildEmojiKeywordMap();

/** 可肤色化 emoji 白名单 (支持肤色修饰符 U+1F3FB..FF 的人物/手势 emoji; 面类/动物/物品等不支持;
 *  以带 VS16 的正式变体形式收列, 无变体形式不弹肤色行; 与 EmojiPanel isSkinable 同源) */
export const SKINABLE_EMOJI: Set<string> = new Set([
  // 手势
  '👍', '👎', '👏', '🙏', '💪', '🤝', '✌️',
  '👋', '✋', '✊', '👌', '🤙', '☝️', '👇', '👈', '👉', '🖐️', '🤞', '🤟', '🤘',
  // 人物活动 (⛷️ 滑雪者等不支持肤色变体, 不入列)
      '🤼', '🤸', '🤺', '⛹️', '🤾', '🏌️', '🏇', '🧘', '🏄', '🏊', '🤽', '🚣', '🧗', '🚴', '🚵', '🏂', '🏋️',
]);

/** Emoji 短码联想表 (' :短码 ' → emoji; 自 EmojiSuggestData 迁入, 原文件保留 export 转发兼容调用方)。
 *  与 EMOJI_KEYWORDS 用途不同 (关键词表面向 EmojiPanel 关键词包含匹配, 本表面向 Composer ':' 短码前缀匹配),
 *  故各自独立维护。匹配规则: 键为 ':' 后的短码, 包含/前缀命中即联想 (前 8 个)。
 *  仅数据表无 UI 无逻辑; 联想检测/计算/替换逻辑仍由 Composer 持有 (computeEmojiSuggestions 等)。
 *  扩充来源 (R39 FIX-13): Android 联想为服务端 messages.getEmojiKeywords 下发, 仓库无静态表;
 *  以 gemoji 短码集 (github/gemoji, 1913 键) 为代理源, 取常用增量并入; 同名冲突以本表现有值为准。 */
export const EMOJI_SUGGEST: Record<string, string> = {
  '+1': '👍', '-1': '👎', '100': '💯', '1234': '🔢', '1st_place_medal': '🥇', '2nd_place_medal': '🥈',
  '3rd_place_medal': '🥉', '8ball': '🎱', '911': '🚨', 'a': '🅰️', 'ab': '🆎', 'abacus': '🧮',
  'abc': '🔤', 'abcd': '🔡', 'accept': '🉑', 'accessibility': '♿', 'accordion': '🪗', 'achoo': '🤧',
  'adhesive_bandage': '🩹', 'adult': '🧑', 'aerial_tramway': '🚡', 'afghanistan': '🇦🇫', 'airplane': '✈️', 'airport': '🛄',
  'aland_islands': '🇦🇽', 'alarm_clock': '⏰', 'albania': '🇦🇱', 'alembic': '⚗️', 'algeria': '🇩🇿', 'alien': '👽',
  'alphabet': '🔤', 'amazed': '😲', 'ambulance': '🚑', 'america': '🇺🇸', 'american_samoa': '🇦🇸', 'amphora': '🏺',
  'anatomical_heart': '🫀', 'anchor': '⚓', 'andorra': '🇦🇩', 'angel': '😇', 'anger': '💢', 'angola': '🇦🇴',
  'angry': '😡', 'anguilla': '🇦🇮', 'anguished': '😧', 'announcement': '📢', 'annoyed': '😠', 'ant': '🐜',
  'antarctica': '🇦🇶', 'antigua_barbuda': '🇦🇬', 'applause': '👏', 'apple': '🍎', 'approve': '👍', 'aquarius': '♒',
  'archery': '🏹', 'argentina': '🇦🇷', 'aries': '♈', 'armenia': '🇦🇲', 'arrow_backward': '◀️', 'arrow_double_down': '⏬',
  'arrow_double_up': '⏫', 'arrow_down': '⬇️', 'arrow_down_small': '🔽', 'arrow_forward': '▶️', 'arrow_heading_down': '⤵️', 'arrow_heading_up': '⤴️',
  'arrow_left': '⬅️', 'arrow_lower_left': '↙️', 'arrow_lower_right': '↘️', 'arrow_right': '➡️', 'arrow_right_hook': '↪️', 'arrow_up': '⬆️',
  'arrow_up_down': '↕️', 'arrow_up_small': '🔼', 'arrow_upper_left': '↖️', 'arrow_upper_right': '↗️', 'arrows_clockwise': '🔃', 'arrows_counterclockwise': '🔄',
  'art': '🎨', 'articulated_lorry': '🚛', 'artificial_satellite': '🛰️', 'artist': '🧑‍🎨', 'aruba': '🇦🇼', 'ascension_island': '🇦🇨',
  'asterisk': '*️⃣', 'astonished': '😲', 'astronaut': '🧑‍🚀', 'athletic_shoe': '👟', 'atm': '🏧', 'atom_symbol': '⚛️',
  'attack': '👊', 'aubergine': '🍆', 'australia': '🇦🇺', 'austria': '🇦🇹', 'auto_rickshaw': '🛺', 'autumn': '🍂',
  'avocado': '🥑', 'award': '🏆', 'axe': '🪓', 'azerbaijan': '🇦🇿', 'b': '🅱️', 'baby': '👶',
  'baby_bottle': '🍼', 'baby_chick': '🐤', 'baby_symbol': '🚼', 'back': '🔙', 'bacon': '🥓', 'badger': '🦡',
  'badminton': '🏸', 'bag': '👜', 'bagel': '🥯', 'baggage_claim': '🛄', 'bags': '🛍️', 'baguette_bread': '🥖',
  'bahamas': '🇧🇸', 'bahrain': '🇧🇭', 'balance_scale': '⚖️', 'bald_man': '👨‍🦲', 'bald_woman': '👩‍🦲', 'ballet_shoes': '🩰',
  'balloon': '🎈', 'ballot_box': '🗳️', 'ballot_box_with_check': '☑️', 'bamboo': '🎍', 'banana': '🍌', 'bang': '❗',
  'bangbang': '‼️', 'bangladesh': '🇧🇩', 'banjo': '🪕', 'bank': '🏦', 'bar_chart': '📊', 'barbados': '🇧🇧',
  'barber': '💈', 'barf': '🤢', 'baseball': '⚾', 'basket': '🧺', 'basketball': '⛹️', 'basketball_man': '⛹️‍♂️',
  'basketball_woman': '⛹️‍♀️', 'bat': '🦇', 'bath': '🛀', 'bathtub': '🛁', 'battery': '🔋', 'bawling': '😭',
  'beach': '🐚', 'beach_umbrella': '🏖️', 'beans': '🫘', 'bear': '🐻', 'bearded_person': '🧔', 'beauty': '💅',
  'beaver': '🦫', 'bed': '🛏️', 'bee': '🐝', 'beer': '🍺', 'beers': '🍻', 'beetle': '🪲',
  'beginner': '🔰', 'belarus': '🇧🇾', 'belgium': '🇧🇪', 'belize': '🇧🇿', 'bell': '🔔', 'bell_pepper': '🫑',
  'bellhop_bell': '🛎️', 'benin': '🇧🇯', 'bento': '🍱', 'bermuda': '🇧🇲', 'beverage_box': '🧃', 'bhutan': '🇧🇹',
  'bicep': '💪', 'bicycle': '🚲', 'bicyclist': '🚴', 'bike': '🚲', 'biking_man': '🚴‍♂️', 'biking_woman': '🚴‍♀️',
  'bikini': '👙', 'billed_cap': '🧢', 'billiards': '🎱', 'biohazard': '☣️', 'bird': '🐦', 'birthday': '🥳',
  'bison': '🦬', 'biting_lip': '🫦', 'black_bird': '🐦‍⬛', 'black_cat': '🐈‍⬛', 'black_circle': '⚫', 'black_flag': '🏴',
  'black_heart': '🖤', 'black_joker': '🃏', 'black_large_square': '⬛', 'black_medium_small_square': '◾', 'black_medium_square': '◼️', 'black_nib': '✒️',
  'black_small_square': '▪️', 'black_square_button': '🔲', 'blind': '🙈', 'block': '🚫', 'blond_haired_man': '👱‍♂️', 'blond_haired_person': '👱',
  'blond_haired_woman': '👱‍♀️', 'blonde_woman': '👱‍♀️', 'blossom': '🌼', 'blow': '💨', 'blowfish': '🐡', 'blown': '🤯',
  'blue_book': '📘', 'blue_car': '🚙', 'blue_heart': '💙', 'blue_square': '🟦', 'blueberries': '🫐', 'blush': '😊',
  'boar': '🐗', 'boat': '⛵', 'bolivia': '🇧🇴', 'bomb': '💣', 'bone': '🦴', 'book': '📖',
  'bookmark': '🔖', 'bookmark_tabs': '📑', 'books': '📚', 'boom': '💥', 'boomerang': '🪃', 'boot': '👢',
  'bosnia_herzegovina': '🇧🇦', 'botswana': '🇧🇼', 'bottle': '🍾', 'bouldering': '🧗', 'bouncing_ball_man': '⛹️‍♂️', 'bouncing_ball_person': '⛹️',
  'bouncing_ball_woman': '⛹️‍♀️', 'bouquet': '💐', 'bouvet_island': '🇧🇻', 'bow': '🙇', 'bow_and_arrow': '🏹', 'bowing_man': '🙇‍♂️',
  'bowing_woman': '🙇‍♀️', 'bowl_with_spoon': '🥣', 'bowling': '🎳', 'boxing_glove': '🥊', 'boy': '👦', 'brain': '🧠',
  'brazil': '🇧🇷', 'bread': '🍞', 'breakfast': '🍳', 'breast_feeding': '🤱', 'bricks': '🧱', 'bride_with_veil': '👰‍♀️',
  'bridge_at_night': '🌉', 'briefcase': '💼', 'british': '🇬🇧', 'british_indian_ocean_territory': '🇮🇴', 'british_virgin_islands': '🇻🇬', 'broccoli': '🥦',
  'broken_heart': '💔', 'bronze': '🥉', 'broom': '🧹', 'brown_circle': '🟤', 'brown_heart': '🤎', 'brown_square': '🟫',
  'brunei': '🇧🇳', 'bubble_tea': '🧋', 'bubbles': '🫧', 'bubbly': '🍾', 'bucket': '🪣', 'bug': '🐛',
  'building_construction': '🏗️', 'bulb': '💡', 'bulgaria': '🇧🇬', 'bullettrain_front': '🚅', 'bullettrain_side': '🚄', 'bunny': '👯',
  'burger': '🍔', 'burkina_faso': '🇧🇫', 'burma': '🇲🇲', 'burn': '🔥', 'burrito': '🌯', 'burundi': '🇧🇮',
  'bury': '👎', 'bus': '🚌', 'business': '👨‍💼', 'business_suit_levitating': '🕴️', 'busstop': '🚏', 'bust_in_silhouette': '👤',
  'busts_in_silhouette': '👥', 'butter': '🧈', 'butterfly': '🦋', 'cactus': '🌵', 'cafe': '☕', 'cake': '🍰',
  'calendar': '📅', 'call': '📲', 'call_me_hand': '🤙', 'calling': '📲', 'cambodia': '🇰🇭', 'camel': '🐫',
  'camera': '📷', 'camera_flash': '📸', 'cameroon': '🇨🇲', 'camping': '🏕️', 'canada': '🫎', 'canary_islands': '🇮🇨',
  'cancer': '♋', 'candle': '🕯️', 'candy': '🍬', 'canned_food': '🥫', 'canoe': '🛶', 'cape_verde': '🇨🇻',
  'capital_abcd': '🔠', 'capricorn': '♑', 'car': '🚗', 'card_file_box': '🗃️', 'card_index': '📇', 'card_index_dividers': '🗂️',
  'caribbean_netherlands': '🇧🇶', 'carousel_horse': '🎠', 'carpentry_saw': '🪚', 'carrot': '🥕', 'cartwheeling': '🤸', 'cat': '🐱',
  'cat2': '🐈', 'cayman_islands': '🇰🇾', 'cd': '💿', 'celebration': '🥳', 'central_african_republic': '🇨🇫', 'ceuta_melilla': '🇪🇦',
  'chad': '🇹🇩', 'chains': '⛓️', 'chair': '🪑', 'champagne': '🍾', 'chart': '💹', 'chart_with_downwards_trend': '📉',
  'chart_with_upwards_trend': '📈', 'checkered_flag': '🏁', 'cheers': '🥂', 'cheese': '🧀', 'chef': '👨‍🍳', 'cherries': '🍒',
  'cherry_blossom': '🌸', 'chess_pawn': '♟️', 'chestnut': '🌰', 'chicken': '🐔', 'child': '👶', 'children_crossing': '🚸',
  'chile': '🇨🇱', 'china': '🇨🇳', 'chipmunk': '🐿️', 'chocolate_bar': '🍫', 'chocolates': '💝', 'chop': '🔪',
  'chopsticks': '🥢', 'christmas': '🎅', 'christmas_island': '🇨🇽', 'christmas_tree': '🎄', 'church': '⛪', 'cigarette': '🚬',
  'cinema': '🎦', 'circus_tent': '🎪', 'city_sunrise': '🌇', 'city_sunset': '🌆', 'cityscape': '🏙️', 'cl': '🆑',
  'clamp': '🗜️', 'clap': '👏', 'clapper': '🎬', 'classical_building': '🏛️', 'classy': '🎩', 'climbing': '🧗',
  'climbing_man': '🧗‍♂️', 'climbing_woman': '🧗‍♀️', 'clinking_glasses': '🥂', 'clipboard': '📋', 'clipperton_island': '🇨🇵', 'clock1': '🕐',
  'clock10': '🕙', 'clock1030': '🕥', 'clock11': '🕚', 'clock1130': '🕦', 'clock12': '🕛', 'clock1230': '🕧',
  'clock130': '🕜', 'clock2': '🕑', 'clock230': '🕝', 'clock3': '🕒', 'clock330': '🕞', 'clock4': '🕓',
  'clock430': '🕟', 'clock5': '🕔', 'clock530': '🕠', 'clock6': '🕕', 'clock630': '🕡', 'clock7': '🕖',
  'clock730': '🕢', 'clock8': '🕗', 'clock830': '🕣', 'clock9': '🕘', 'clock930': '🕤', 'closed_book': '📕',
  'closed_lock_with_key': '🔐', 'closed_umbrella': '🌂', 'cloud': '☁️', 'cloud_with_lightning': '🌩️', 'cloud_with_lightning_and_rain': '⛈️', 'cloud_with_rain': '🌧️',
  'cloud_with_snow': '🌨️', 'clown_face': '🤡', 'clubs': '♣️', 'cn': '🇨🇳', 'coat': '🧥', 'cockroach': '🪳',
  'cocktail': '🍸', 'coconut': '🥥', 'cocos_islands': '🇨🇨', 'coder': '👨‍💻', 'coffee': '☕', 'coffin': '⚰️',
  'coin': '🪙', 'cold': '❄️', 'cold_face': '🥶', 'cold_sweat': '😰', 'college': '🎓', 'collision': '💥',
  'colombia': '🇨🇴', 'comet': '☄️', 'comment': '💬', 'comoros': '🇰🇲', 'compass': '🧭', 'computer': '💻',
  'computer_mouse': '🖱️', 'confetti_ball': '🎊', 'confounded': '😖', 'confused': '😕', 'congo_brazzaville': '🇨🇬', 'congo_kinshasa': '🇨🇩',
  'congratulations': '㊗️', 'console': '🎮', 'construction': '🚧', 'construction_worker': '👷', 'construction_worker_man': '👷‍♂️', 'construction_worker_woman': '👷‍♀️',
  'contest': '🏆', 'control_knobs': '🎛️', 'controller': '🎮', 'convenience_store': '🏪', 'cook': '🧑‍🍳', 'cook_islands': '🇨🇰',
  'cookie': '🍪', 'cool': '😎', 'cop': '👮', 'copyright': '©️', 'coral': '🪸', 'corn': '🌽',
  'costa_rica': '🇨🇷', 'cote_divoire': '🇨🇮', 'couch_and_lamp': '🛋️', 'couple': '🧑‍🤝‍🧑', 'couple_with_heart': '💑', 'couple_with_heart_man_man': '👨‍❤️‍👨',
  'couple_with_heart_woman_man': '👩‍❤️‍👨', 'couple_with_heart_woman_woman': '👩‍❤️‍👩', 'couplekiss': '💏', 'couplekiss_man_man': '👨‍❤️‍💋‍👨', 'couplekiss_man_woman': '👩‍❤️‍💋‍👨', 'couplekiss_woman_woman': '👩‍❤️‍💋‍👩',
  'cow': '🐮', 'cow2': '🐄', 'cowboy_hat_face': '🤠', 'crab': '🦀', 'crap': '💩', 'crayon': '🖍️',
  'cream': '💰', 'credit_card': '💳', 'crescent_moon': '🌙', 'cricket': '🦗', 'cricket_game': '🏏', 'croatia': '🇭🇷',
  'crocodile': '🐊', 'croissant': '🥐', 'crossed_fingers': '🤞', 'crossed_flags': '🎌', 'crossed_swords': '⚔️', 'crown': '🤴',
  'cruise': '🛳️', 'crush': '😍', 'crutch': '🩼', 'cry': '😢', 'crying_cat_face': '😿', 'crystal_ball': '🔮',
  'cuba': '🇨🇺', 'cucumber': '🥒', 'cup_with_straw': '🥤', 'cupcake': '🧁', 'cupid': '💘', 'curacao': '🇨🇼',
  'curling_stone': '🥌', 'curly_haired_man': '👨‍🦱', 'curly_haired_woman': '👩‍🦱', 'curly_loop': '➰', 'currency_exchange': '💱', 'curry': '🥘',
  'cursing_face': '🤬', 'custard': '🍮', 'customs': '🛃', 'cut': '🔪', 'cut_of_meat': '🥩', 'cutlery': '🍴',
  'cyclone': '🌀', 'cyprus': '🇨🇾', 'czech_republic': '🇨🇿', 'dad': '👨', 'dagger': '🗡️', 'dancer': '💃',
  'dancers': '👯', 'dancing_men': '👯‍♂️', 'dancing_women': '👯‍♀️', 'danger': '💀', 'dango': '🍡', 'dark_sunglasses': '🕶️',
  'dart': '🎯', 'dash': '💨', 'date': '🧑‍🤝‍🧑', 'de': '🇩🇪', 'dead': '💀', 'deaf': '🙉',
  'deaf_man': '🧏‍♂️', 'deaf_person': '🧏', 'deaf_woman': '🧏‍♀️', 'deal': '🤝', 'deciduous_tree': '🌳', 'deer': '🦌',
  'denied': '🙅', 'denmark': '🇩🇰', 'department_store': '🏬', 'derelict_house': '🏚️', 'desert': '🐪', 'desert_island': '🏝️',
  'design': '🎨', 'desktop': '💻', 'desktop_computer': '🖥️', 'dessert': '🍰', 'detective': '🕵️', 'devil': '😈',
  'diamond': '💎', 'diamond_shape_with_a_dot_inside': '💠', 'diamonds': '♦️', 'dice': '🎲', 'diego_garcia': '🇩🇬', 'dining': '🍽️',
  'dinner': '🍽️', 'dinosaur': '🦕', 'directory': '📁', 'disappointed': '😞', 'disappointed_relieved': '😥', 'disapprove': '👎',
  'disco': '🪩', 'disguised_face': '🥸', 'disgusted': '🤢', 'diving_mask': '🤿', 'diya_lamp': '🪔', 'dizzy': '💫',
  'dizzy_face': '😵', 'djibouti': '🇩🇯', 'dna': '🧬', 'do_not_litter': '🚯', 'doctor': '👨‍⚕️', 'document': '📜',
  'dodo': '🦤', 'dog': '🐶', 'dog2': '🐕', 'dollar': '💰', 'dolls': '🎎', 'dolphin': '🐬',
  'dominica': '🇩🇲', 'dominican_republic': '🇩🇴', 'donkey': '🫏', 'door': '🚪', 'dotted_line_face': '🫥', 'doughnut': '🍩',
  'dove': '🕊️', 'dragon': '🐉', 'dragon_face': '🐲', 'drama': '🎭', 'dread': '🫠', 'dress': '💃',
  'drink': '🍸', 'drinks': '🍻', 'dromedary_camel': '🐪', 'drooling_face': '🤤', 'drop_of_blood': '🩸', 'droplet': '💧',
  'drum': '🥁', 'duck': '🦆', 'dumpling': '🥟', 'dvd': '📀', 'e-mail': '📧', 'eagle': '🦅',
  'ear': '👂', 'ear_of_rice': '🌾', 'ear_with_hearing_aid': '🦻', 'earphones': '🎧', 'earth_africa': '🌍', 'earth_americas': '🌎',
  'earth_asia': '🌏', 'ecuador': '🇪🇨', 'education': '🎓', 'egg': '🥚', 'eggplant': '🍆', 'egypt': '🇪🇬',
  'eight': '8️⃣', 'eight_pointed_black_star': '✴️', 'eight_spoked_asterisk': '✳️', 'eject_button': '⏏️', 'el_salvador': '🇸🇻', 'electric_plug': '🔌',
  'elephant': '🐘', 'elevator': '🛗', 'elf': '🧝', 'elf_man': '🧝‍♂️', 'elf_woman': '🧝‍♀️', 'email': '💌',
  'emergency': '🚨', 'empty_nest': '🪹', 'end': '🔚', 'engaged': '💍', 'england': '🏴󠁧󠁢󠁥󠁮󠁧󠁿', 'envelope': '💌',
  'envelope_with_arrow': '📩', 'environment': '♻️', 'equatorial_guinea': '🇬🇶', 'eritrea': '🇪🇷', 'es': '🇪🇸', 'espresso': '☕',
  'estonia': '🇪🇪', 'ethiopia': '🇪🇹', 'eu': '🇪🇺', 'euro': '💶', 'european_castle': '🏰', 'european_post_office': '🏤',
  'european_union': '🇪🇺', 'evergreen_tree': '🌲', 'evil': '😈', 'exclamation': '❗', 'exercise': '🏃', 'explode': '💥',
  'exploding_head': '🤯', 'expressionless': '😑', 'eye': '👁️', 'eye_speech_bubble': '👁️‍🗨️', 'eyeglasses': '👓', 'eyes': '🤩',
  'face_exhaling': '😮‍💨', 'face_holding_back_tears': '🥹', 'face_in_clouds': '😶‍🌫️', 'face_with_diagonal_mouth': '🫤', 'face_with_head_bandage': '🤕', 'face_with_open_eyes_and_hand_over_mouth': '🫢',
  'face_with_peeking_eye': '🫣', 'face_with_spiral_eyes': '😵‍💫', 'face_with_thermometer': '🤒', 'facepalm': '🤦', 'facepunch': '👊', 'factory': '🏭',
  'factory_worker': '🧑‍🏭', 'fairy': '🧚', 'fairy_man': '🧚‍♂️', 'fairy_woman': '🧚‍♀️', 'falafel': '🧆', 'falkland_islands': '🇫🇰',
  'fallen_leaf': '🍂', 'family': '👪', 'family_man_boy': '👨‍👦', 'family_man_boy_boy': '👨‍👦‍👦', 'family_man_girl': '👨‍👧', 'family_man_girl_boy': '👨‍👧‍👦',
  'family_man_girl_girl': '👨‍👧‍👧', 'family_man_man_boy': '👨‍👨‍👦', 'family_man_man_boy_boy': '👨‍👨‍👦‍👦', 'family_man_man_girl': '👨‍👨‍👧', 'family_man_man_girl_boy': '👨‍👨‍👧‍👦', 'family_man_man_girl_girl': '👨‍👨‍👧‍👧',
  'family_man_woman_boy': '👨‍👩‍👦', 'family_man_woman_boy_boy': '👨‍👩‍👦‍👦', 'family_man_woman_girl': '👨‍👩‍👧', 'family_man_woman_girl_boy': '👨‍👩‍👧‍👦', 'family_man_woman_girl_girl': '👨‍👩‍👧‍👧', 'family_woman_boy': '👩‍👦',
  'family_woman_boy_boy': '👩‍👦‍👦', 'family_woman_girl': '👩‍👧', 'family_woman_girl_boy': '👩‍👧‍👦', 'family_woman_girl_girl': '👩‍👧‍👧', 'family_woman_woman_boy': '👩‍👩‍👦', 'family_woman_woman_boy_boy': '👩‍👩‍👦‍👦',
  'family_woman_woman_girl': '👩‍👩‍👧', 'family_woman_woman_girl_boy': '👩‍👩‍👧‍👦', 'family_woman_woman_girl_girl': '👩‍👩‍👧‍👧', 'farmer': '🧑‍🌾', 'faroe_islands': '🇫🇴', 'fast': '💨',
  'fast_forward': '⏩', 'father': '👨', 'fax': '📠', 'fearful': '😨', 'feather': '🪶', 'feet': '👣',
  'female_detective': '🕵️‍♀️', 'female_sign': '♀️', 'ferris_wheel': '🎡', 'ferry': '⛴️', 'festival': '🎆', 'field_hockey': '🏑',
  'fiji': '🇫🇯', 'file_cabinet': '🗄️', 'file_folder': '📁', 'film': '🎥', 'film_projector': '📽️', 'film_strip': '🎞️',
  'finish': '🏁', 'finland': '🇫🇮', 'fire': '🔥', 'fire_engine': '🚒', 'fire_extinguisher': '🧯', 'firecracker': '🧨',
  'firefighter': '🧑‍🚒', 'fireworks': '🎆', 'first_quarter_moon': '🌓', 'first_quarter_moon_with_face': '🌛', 'fish': '🐟', 'fish_cake': '🍥',
  'fishing_pole_and_fish': '🎣', 'fist': '✊', 'fist_left': '🤛', 'fist_oncoming': '👊', 'fist_raised': '✊', 'fist_right': '🤜',
  'five': '5️⃣', 'flag': '🇩🇪', 'flags': '🎏', 'flamingo': '🦩', 'flashlight': '🔦', 'flat_shoe': '🥿',
  'flatbread': '🫓', 'fleur_de_lis': '⚜️', 'flex': '💪', 'flight': '✈️', 'flight_arrival': '🛬', 'flight_departure': '🛫',
  'flipper': '🐬', 'flirt': '😉', 'floppy_disk': '💾', 'flower': '🌸', 'flower_playing_cards': '🎴', 'flowers': '💐',
  'flushed': '😳', 'flute': '🪈', 'fly': '🪽', 'flying_disc': '🥏', 'flying_saucer': '🛸', 'fog': '🌫️',
  'foggy': '🌁', 'folding_hand_fan': '🪭', 'fondue': '🫕', 'foot': '🦶', 'football': '🏈', 'footprints': '👣',
  'forbidden': '🚫', 'fork_and_knife': '🍴', 'formal': '👔', 'fortune': '🔮', 'fortune_cookie': '🥠', 'foul': '🤬',
  'fountain': '⛲', 'fountain_pen': '🖋️', 'four': '4️⃣', 'four_leaf_clover': '🍀', 'fox_face': '🦊', 'fr': '🇫🇷',
  'framed_picture': '🖼️', 'france': '🇫🇷', 'free': '🆓', 'freezing': '🥶', 'french': '🇫🇷', 'french_guiana': '🇬🇫',
  'french_polynesia': '🇵🇫', 'french_southern_territories': '🇹🇫', 'fresh': '🆕', 'fried_egg': '🍳', 'fried_shrimp': '🍤', 'fries': '🍟',
  'frog': '🐸', 'frowning': '😦', 'frowning_face': '☹️', 'frowning_man': '🙍‍♂️', 'frowning_person': '🙍', 'frowning_woman': '🙍‍♀️',
  'fruit': '🍌', 'fu': '🖕', 'fuelpump': '⛽', 'full_moon': '🌕', 'full_moon_with_face': '🌝', 'funeral': '⚰️',
  'funeral_urn': '⚱️', 'fungus': '🍄', 'gabon': '🇬🇦', 'gambia': '🇬🇲', 'gambling': '🎲', 'game': '👾',
  'game_die': '🎲', 'garlic': '🧄', 'gasp': '🫢', 'gb': '🇬🇧', 'gear': '⚙️', 'geek': '🤓',
  'gem': '💎', 'gemini': '♊', 'genie': '🧞', 'genie_man': '🧞‍♂️', 'genie_woman': '🧞‍♀️', 'georgia': '🇬🇪',
  'germ': '🦠', 'germany': '🇩🇪', 'ghana': '🇬🇭', 'ghost': '👻', 'gibraltar': '🇬🇮', 'gift': '🎁',
  'gift_heart': '💝', 'ginger_root': '🫚', 'giraffe': '🦒', 'girl': '👧', 'girls': '👩', 'glasses': '🤓',
  'global': '🌐', 'globe': '🌍', 'globe_with_meridians': '🌐', 'gloves': '🧤', 'goal_net': '🥅', 'goat': '🐐',
  'goggles': '🥽', 'gold': '🏅', 'golf': '⛳', 'golfing': '🏌️', 'golfing_man': '🏌️‍♂️', 'golfing_woman': '🏌️‍♀️',
  'goodbye': '👋', 'goofy': '🤪', 'goose': '🪿', 'gorilla': '🦍', 'graduation': '👨‍🎓', 'grapes': '🍇',
  'graph': '📈', 'gratitude': '🥹', 'greece': '🇬🇷', 'green': '🍵', 'green_apple': '🍏', 'green_book': '📗',
  'green_circle': '🟢', 'green_heart': '💚', 'green_salad': '🥗', 'green_square': '🟩', 'greenland': '🇬🇱', 'grenada': '🇬🇩',
  'grey_exclamation': '❕', 'grey_heart': '🩶', 'grey_question': '❔', 'grimacing': '😬', 'grin': '😁', 'grinning': '😀',
  'groggy': '🥴', 'groom': '🤵', 'group': '👥', 'guadeloupe': '🇬🇵', 'guam': '🇬🇺', 'guard': '💂',
  'guardsman': '💂‍♂️', 'guardswoman': '💂‍♀️', 'guatemala': '🇬🇹', 'guernsey': '🇬🇬', 'guide_dog': '🦮', 'guinea': '🇬🇳',
  'guinea_bissau': '🇬🇼', 'guitar': '🎸', 'gun': '🔫', 'guyana': '🇬🇾', 'gym': '🏋️', 'haha': '😃',
  'hair_pick': '🪮', 'haircut': '💇', 'haircut_man': '💇‍♂️', 'haircut_woman': '💇‍♀️', 'haiti': '🇭🇹', 'halloween': '👻',
  'halt': '🙅', 'hamburger': '🍔', 'hammer': '🔨', 'hammer_and_pick': '⚒️', 'hammer_and_wrench': '🛠️', 'hamsa': '🪬',
  'hamster': '🐹', 'hand': '✋', 'hand_over_mouth': '🤭', 'hand_with_index_finger_and_thumb_crossed': '🫰', 'handbag': '👜', 'handball_person': '🤾',
  'handshake': '🤝', 'hankey': '💩', 'happy': '😀', 'hash': '#️⃣', 'hat': '🎩', 'hatched_chick': '🐥',
  'hatching_chick': '🐣', 'headphones': '🎧', 'headstone': '🪦', 'health': '💉', 'health_worker': '🧑‍⚕️', 'hear': '👂',
  'hear_no_evil': '🙉', 'heard_mcdonald_islands': '🇭🇲', 'heart': '💘', 'heart_decoration': '💟', 'heart_eyes': '😍', 'heart_eyes_cat': '😻',
  'heart_hands': '🫶', 'heart_on_fire': '❤️‍🔥', 'heartbeat': '💓', 'heartpulse': '💗', 'hearts': '♥️', 'heat': '🥵',
  'heavy_check_mark': '✔️', 'heavy_division_sign': '➗', 'heavy_dollar_sign': '💲', 'heavy_equals_sign': '🟰', 'heavy_exclamation_mark': '❗', 'heavy_heart_exclamation': '❣️',
  'heavy_minus_sign': '➖', 'heavy_multiplication_x': '✖️', 'heavy_plus_sign': '➕', 'hedgehog': '🦔', 'helicopter': '🚁', 'helmet': '👷',
  'help': '🆘', 'herb': '🌿', 'hibiscus': '🌺', 'high_brightness': '🔆', 'high_heel': '👠', 'highfive': '✋',
  'hijab': '🧕', 'hiking_boot': '🥾', 'hindu_temple': '🛕', 'hippopotamus': '🦛', 'hocho': '🔪', 'hole': '🕳️',
  'home': '👪', 'honduras': '🇭🇳', 'honey_pot': '🍯', 'honeybee': '🐝', 'hong_kong': '🇭🇰', 'honk': '🪿',
  'hook': '🪝', 'hooray': '🙌', 'hope': '🙏', 'hopeful': '🤞', 'horns': '😈', 'horror': '😱',
  'horse': '🐴', 'horse_racing': '🏇', 'hospital': '🏥', 'hot': '😅', 'hot_face': '🥵', 'hot_pepper': '🌶️',
  'hotdog': '🌭', 'hotel': '🏨', 'hotsprings': '♨️', 'hourglass': '⌛', 'hourglass_flowing_sand': '⏳', 'house': '🏠',
  'house_with_garden': '🏡', 'houses': '🏘️', 'hugs': '🤗', 'hungary': '🇭🇺', 'hurt': '🤕', 'hush': '🤐',
  'hushed': '😯', 'hut': '🛖', 'hyacinth': '🪻', 'ice': '🥶', 'ice_cream': '🍨', 'ice_cube': '🧊',
  'ice_hockey': '🏒', 'ice_skate': '⛸️', 'icecream': '🍦', 'iceland': '🇮🇸', 'id': '🆔', 'idea': '💡',
  'identification_card': '🪪', 'ideograph_advantage': '🉐', 'ignore': '🙈', 'ill': '😷', 'imp': '👿', 'impressed': '😮',
  'inbox_tray': '📥', 'incoming': '📲', 'incoming_envelope': '📨', 'index_pointing_at_the_viewer': '🫵', 'india': '🇮🇳', 'indonesia': '🇮🇩',
  'infinity': '♾️', 'information': '💁‍♂️', 'information_desk_person': '💁', 'information_source': 'ℹ️', 'innocent': '😇', 'international': '🌍',
  'interrobang': '⁉️', 'investigate': '🔬', 'invisible': '🫥', 'iphone': '📱', 'iran': '🇮🇷', 'iraq': '🇮🇶',
  'ireland': '🇮🇪', 'isle_of_man': '🇮🇲', 'israel': '🇮🇱', 'it': '🇮🇹', 'italy': '🇮🇹', 'ivory': '🇨🇮',
  'izakaya_lantern': '🏮', 'jack_o_lantern': '🎃', 'jamaica': '🇯🇲', 'japan': '🗾', 'japanese_castle': '🏯', 'japanese_goblin': '👺',
  'japanese_ogre': '👹', 'jar': '🫙', 'jeans': '👖', 'jellyfish': '🪼', 'jersey': '🇯🇪', 'jigsaw': '🧩',
  'jordan': '🇯🇴', 'joy': '😃', 'joy_cat': '😹', 'joystick': '🕹️', 'jp': '🇯🇵', 'judge': '🧑‍⚖️',
  'juggling_person': '🤹', 'justice': '👨‍⚖️', 'kaaba': '🕋', 'kangaroo': '🦘', 'karl': '🌁', 'kazakhstan': '🇰🇿',
  'keeling': '🇨🇨', 'kenya': '🇰🇪', 'key': '🔑', 'keyboard': '⌨️', 'keycap_ten': '🔟', 'khanda': '🪯',
  'kick_scooter': '🛴', 'kimono': '👘', 'king': '👑', 'kiribati': '🇰🇮', 'kiss': '💋', 'kissing': '😗',
  'kissing_cat': '😽', 'kissing_closed_eyes': '😚', 'kissing_heart': '😘', 'kissing_smiling_eyes': '😙', 'kite': '🪁', 'kiwi_fruit': '🥝',
  'kneeling_man': '🧎‍♂️', 'kneeling_person': '🧎', 'kneeling_woman': '🧎‍♀️', 'knife': '🔪', 'knot': '🪢', 'koala': '🐨',
  'koko': '🈁', 'korea': '🇰🇷', 'kosovo': '🇽🇰', 'kr': '🇰🇷', 'kuwait': '🇰🇼', 'kyrgyzstan': '🇰🇬',
  'lab_coat': '🥼', 'label': '🏷️', 'laboratory': '🔬', 'lacrosse': '🥍', 'ladder': '🪜', 'lady_beetle': '🐞',
  'lantern': '🏮', 'laos': '🇱🇦', 'large_blue_circle': '🔵', 'large_blue_diamond': '🔷', 'large_orange_diamond': '🔶', 'last_quarter_moon': '🌗',
  'last_quarter_moon_with_face': '🌜', 'latin_cross': '✝️', 'latvia': '🇱🇻', 'laugh': '😄', 'laughing': '😆', 'launch': '🚀',
  'law': '👮', 'leaf': '🍃', 'leafy_green': '🥬', 'leaves': '🍃', 'lebanon': '🇱🇧', 'ledger': '📒',
  'left_luggage': '🛅', 'left_right_arrow': '↔️', 'left_speech_bubble': '🗨️', 'leftwards_arrow_with_hook': '↩️', 'leftwards_hand': '🫲', 'leftwards_pushing_hand': '🫷',
  'leg': '🦵', 'lemon': '🍋', 'leo': '♌', 'leopard': '🐆', 'lesotho': '🇱🇸', 'letter': '✉️',
  'letters': '🔠', 'level_slider': '🎚️', 'liar': '🤥', 'liberia': '🇱🇷', 'libra': '♎', 'library': '📚',
  'libya': '🇱🇾', 'lick': '😋', 'liechtenstein': '🇱🇮', 'life preserver': '🛟', 'light': '💡', 'light_blue_heart': '🩵',
  'light_rail': '🚈', 'lightning': '⚡', 'limit': '⛔', 'link': '🔗', 'lion': '🦁', 'lips': '👄',
  'lipstick': '💋', 'listen': '👂', 'lithuania': '🇱🇹', 'lizard': '🦎', 'llama': '🦙', 'lobster': '🦞',
  'location': '📌', 'lock': '🔒', 'lock_with_ink_pen': '🔏', 'lol': '🤣', 'lollipop': '🍭', 'long_drum': '🪘',
  'look': '👀', 'loop': '🔁', 'lotion_bottle': '🧴', 'lotus': '🪷', 'lotus_position': '🧘', 'lotus_position_man': '🧘‍♂️',
  'lotus_position_woman': '🧘‍♀️', 'loud_sound': '🔊', 'loudspeaker': '📢', 'love': '🥰', 'love_hotel': '🏩', 'love_letter': '💌',
  'love_you_gesture': '🤟', 'low_battery': '🪫', 'low_brightness': '🔅', 'luck': '🤞', 'luggage': '🧳', 'lungs': '🫁',
  'luxembourg': '🇱🇺', 'lying_face': '🤥', 'm': 'Ⓜ️', 'macau': '🇲🇴', 'macedonia': '🇲🇰', 'mad': '😠',
  'madagascar': '🇲🇬', 'mag': '🔍', 'mag_right': '🔎', 'mage': '🧙', 'mage_man': '🧙‍♂️', 'mage_woman': '🧙‍♀️',
  'magic_wand': '🪄', 'magnet': '🧲', 'mahjong': '🀄', 'mailbox': '📫', 'mailbox_closed': '📪', 'mailbox_with_mail': '📬',
  'mailbox_with_no_mail': '📭', 'makeup': '💄', 'malawi': '🇲🇼', 'malaysia': '🇲🇾', 'maldives': '🇲🇻', 'male_detective': '🕵️‍♂️',
  'male_sign': '♂️', 'mali': '🇲🇱', 'malta': '🇲🇹', 'mammoth': '🦣', 'man': '👨', 'man_artist': '👨‍🎨',
  'man_astronaut': '👨‍🚀', 'man_beard': '🧔‍♂️', 'man_cartwheeling': '🤸‍♂️', 'man_cook': '👨‍🍳', 'man_dancing': '🕺', 'man_facepalming': '🤦‍♂️',
  'man_factory_worker': '👨‍🏭', 'man_farmer': '👨‍🌾', 'man_feeding_baby': '👨‍🍼', 'man_firefighter': '👨‍🚒', 'man_health_worker': '👨‍⚕️', 'man_in_manual_wheelchair': '👨‍🦽',
  'man_in_motorized_wheelchair': '👨‍🦼', 'man_in_tuxedo': '🤵‍♂️', 'man_judge': '👨‍⚖️', 'man_juggling': '🤹‍♂️', 'man_mechanic': '👨‍🔧', 'man_office_worker': '👨‍💼',
  'man_pilot': '👨‍✈️', 'man_playing_handball': '🤾‍♂️', 'man_playing_water_polo': '🤽‍♂️', 'man_scientist': '👨‍🔬', 'man_shrugging': '🤷‍♂️', 'man_singer': '👨‍🎤',
  'man_student': '👨‍🎓', 'man_teacher': '👨‍🏫', 'man_technologist': '👨‍💻', 'man_with_gua_pi_mao': '👲', 'man_with_probing_cane': '👨‍🦯', 'man_with_turban': '👳‍♂️',
  'man_with_veil': '👰‍♂️', 'mandarin': '🍊', 'mango': '🥭', 'manicure': '💅', 'mans_shoe': '👞', 'mantelpiece_clock': '🕰️',
  'manual_wheelchair': '🦽', 'maple_leaf': '🍁', 'maracas': '🪇', 'marathon': '🏃', 'marriage': '🤵', 'marshall_islands': '🇲🇭',
  'martial_arts_uniform': '🥋', 'martinique': '🇲🇶', 'mask': '😷', 'massage': '💆', 'massage_man': '💆‍♂️', 'massage_woman': '💆‍♀️',
  'mate': '🧉', 'mauritania': '🇲🇷', 'mauritius': '🇲🇺', 'mayotte': '🇾🇹', 'meat': '🍗', 'meat_on_bone': '🍖',
  'mechanic': '🧑‍🔧', 'mechanical_arm': '🦾', 'mechanical_leg': '🦿', 'medal_military': '🎖️', 'medal_sports': '🏅', 'medical_symbol': '⚕️',
  'medicine': '💊', 'meditation': '🧘', 'mega': '📣', 'meh': '😐', 'melon': '🍈', 'melting_face': '🫠',
  'memo': '📝', 'men_wrestling': '🤼‍♂️', 'mending_heart': '❤️‍🩹', 'menorah': '🕎', 'mens': '🚹', 'mermaid': '🧜‍♀️',
  'merman': '🧜‍♂️', 'merperson': '🧜', 'metal': '🤘', 'metrics': '📈', 'metro': '🚇', 'mexico': '🇲🇽',
  'microbe': '🦠', 'micronesia': '🇫🇲', 'microphone': '🎤', 'microscope': '🔬', 'middle_finger': '🖕', 'milestone': '🏁',
  'military_helmet': '🪖', 'milk': '🍼', 'milk_glass': '🥛', 'milky_way': '🌌', 'mind': '🤯', 'minibus': '🚐',
  'minidisc': '💽', 'mirror': '🪞', 'mirror_ball': '🪩', 'mobile': '📱', 'mobile_phone_off': '📴', 'moldova': '🇲🇩',
  'monaco': '🇲🇨', 'money': '💵', 'money_mouth_face': '🤑', 'money_with_wings': '💸', 'moneybag': '💰', 'mongolia': '🇲🇳',
  'monkey': '🙈', 'monkey_face': '🐵', 'monocle_face': '🧐', 'monorail': '🚝', 'monster': '👹', 'montenegro': '🇲🇪',
  'montserrat': '🇲🇸', 'moon': '🌔', 'moon_cake': '🥮', 'moose': '🫎', 'morning': '⏰', 'morocco': '🇲🇦',
  'mortar_board': '🎓', 'mosque': '🕌', 'mosquito': '🦟', 'motor_boat': '🛥️', 'motor_scooter': '🛵', 'motorcycle': '🏍️',
  'motorized_wheelchair': '🦼', 'motorway': '🛣️', 'mount_fuji': '🗻', 'mountain': '⛰️', 'mountain_bicyclist': '🚵', 'mountain_biking_man': '🚵‍♂️',
  'mountain_biking_woman': '🚵‍♀️', 'mountain_cableway': '🚠', 'mountain_railway': '🚞', 'mountain_snow': '🏔️', 'mouse': '🐭', 'mouse2': '🐁',
  'mouse_trap': '🪤', 'movie': '🎦', 'movie_camera': '🎥', 'moyai': '🗿', 'mozambique': '🇲🇿', 'mrs_claus': '🤶',
  'mule': '🫏', 'muscle': '💪', 'mushroom': '🍄', 'music': '🎶', 'musical_keyboard': '🎹', 'musical_note': '🎵',
  'musical_score': '🎼', 'mustache': '👨', 'mute': '😶', 'mx_claus': '🧑‍🎄', 'myanmar': '🇲🇲', 'nail_care': '💅',
  'name_badge': '📛', 'namibia': '🇳🇦', 'national_park': '🏞️', 'nauru': '🇳🇷', 'nauseated_face': '🤢', 'nazar_amulet': '🧿',
  'necktie': '👔', 'needle': '💉', 'negative_squared_cross_mark': '❎', 'nepal': '🇳🇵', 'nerd_face': '🤓', 'nervous': '😟',
  'nest_with_eggs': '🪺', 'nesting_dolls': '🪆', 'netherlands': '🇳🇱', 'neutral_face': '😐', 'new': '🆕', 'new_caledonia': '🇳🇨',
  'new_moon': '🌑', 'new_moon_with_face': '🌚', 'new_zealand': '🇳🇿', 'newborn': '👶', 'newspaper': '📰', 'newspaper_roll': '🗞️',
  'next_track_button': '⏭️', 'ng': '🆖', 'ng_man': '🙅‍♂️', 'ng_woman': '🙅‍♀️', 'nicaragua': '🇳🇮', 'niger': '🇳🇪',
  'nigeria': '🇳🇬', 'night': '🌙', 'night_with_stars': '🌃', 'nine': '9️⃣', 'ninja': '🥷', 'niue': '🇳🇺',
  'no_bell': '🔕', 'no_bicycles': '🚳', 'no_entry': '⛔', 'no_entry_sign': '🚫', 'no_good': '🙅', 'no_good_man': '🙅‍♂️',
  'no_good_woman': '🙅‍♀️', 'no_mobile_phones': '📵', 'no_mouth': '😶', 'no_pedestrians': '🚷', 'no_smoking': '🚭', 'non-potable_water': '🚱',
  'noodle': '🍜', 'norfolk_island': '🇳🇫', 'north_korea': '🇰🇵', 'northern_mariana_islands': '🇲🇵', 'norway': '🇳🇴', 'nose': '👃',
  'note': '📝', 'notebook': '📓', 'notebook_with_decorative_cover': '📔', 'notes': '🎶', 'notification': '🔔', 'number': '#️⃣',
  'numbers': '🔢', 'nurse': '👨‍⚕️', 'nursing': '🤱', 'nut_and_bolt': '🔩', 'o': '⭕', 'o2': '🅾️',
  'ocean': '🌊', 'octopus': '🐙', 'oden': '🍢', 'off': '🔕', 'office': '🏢', 'office_worker': '🧑‍💼',
  'oil_drum': '🛢️', 'ok': '👍', 'ok_hand': '👌', 'ok_man': '🙆‍♂️', 'ok_person': '🙆', 'ok_woman': '🙆‍♀️',
  'old_key': '🗝️', 'older_adult': '🧓', 'older_man': '👴', 'older_woman': '👵', 'olive': '🫒', 'om': '🕉️',
  'oman': '🇴🇲', 'on': '🔛', 'oncoming_automobile': '🚘', 'oncoming_bus': '🚍', 'oncoming_police_car': '🚔', 'oncoming_taxi': '🚖',
  'one': '1️⃣', 'one_piece_swimsuit': '🩱', 'onion': '🧅', 'oops': '😨', 'open_book': '📖', 'open_file_folder': '📂',
  'open_hands': '👐', 'open_mouth': '😮', 'open_umbrella': '☂️', 'ophiuchus': '⛎', 'orange': '🍊', 'orange_book': '📙',
  'orange_circle': '🟠', 'orange_heart': '🧡', 'orange_square': '🟧', 'orangutan': '🦧', 'orbit': '🛰️', 'orthodox_cross': '☦️',
  'otter': '🦦', 'outbox_tray': '📤', 'owl': '🦉', 'ox': '🐂', 'oyster': '🦪', 'package': '📦',
  'paella': '🥘', 'page_facing_up': '📄', 'page_with_curl': '📃', 'pager': '📟', 'paint': '🎨', 'paintbrush': '🖌️',
  'painter': '👨‍🎨', 'pakistan': '🇵🇰', 'palau': '🇵🇼', 'palestinian_territories': '🇵🇸', 'palm_down_hand': '🫳', 'palm_tree': '🌴',
  'palm_up_hand': '🫴', 'palms_up_together': '🤲', 'panama': '🇵🇦', 'pancakes': '🥞', 'panda_face': '🐼', 'pants': '👖',
  'paperclip': '📎', 'paperclips': '🖇️', 'papua_new_guinea': '🇵🇬', 'parachute': '🪂', 'paraguay': '🇵🇾', 'parasol_on_ground': '⛱️',
  'parents': '👪', 'parking': '🅿️', 'parrot': '🦜', 'part_alternation_mark': '〽️', 'partly_sunny': '⛅', 'party': '🎂',
  'partying_face': '🥳', 'passenger_ship': '🛳️', 'passport_control': '🛂', 'password': '🔑', 'pasta': '🍝', 'pause_button': '⏸️',
  'paw_prints': '🐾', 'pea_pod': '🫛', 'peace': '✌️', 'peace_symbol': '☮️', 'peach': '🍑', 'peacock': '🦚',
  'peanuts': '🥜', 'pear': '🍐', 'pen': '🖊️', 'pencil': '📝', 'pencil2': '✏️', 'penguin': '🐧',
  'pensive': '😔', 'people_holding_hands': '🧑‍🤝‍🧑', 'people_hugging': '🫂', 'perfect': '💯', 'performing_arts': '🎭', 'persevere': '😣',
  'person_bald': '🧑‍🦲', 'person_curly_hair': '🧑‍🦱', 'person_feeding_baby': '🧑‍🍼', 'person_fencing': '🤺', 'person_in_manual_wheelchair': '🧑‍🦽', 'person_in_motorized_wheelchair': '🧑‍🦼',
  'person_in_tuxedo': '🤵', 'person_red_hair': '🧑‍🦰', 'person_white_hair': '🧑‍🦳', 'person_with_crown': '🫅', 'person_with_probing_cane': '🧑‍🦯', 'person_with_turban': '👳',
  'person_with_veil': '👰', 'peru': '🇵🇪', 'pet': '🐶', 'petri_dish': '🧫', 'phew': '😥', 'philippines': '🇵🇭',
  'phone': '☎️', 'photo': '📷', 'piano': '🎹', 'pick': '⛏️', 'pickup_truck': '🛻', 'pie': '🥧',
  'pig': '🐷', 'pig2': '🐖', 'pig_nose': '🐽', 'pill': '💊', 'pilot': '🧑‍✈️', 'pinata': '🪅',
  'pinched_fingers': '🤌', 'pinching_hand': '🤏', 'pineapple': '🍍', 'ping_pong': '🏓', 'pink_heart': '🩷', 'pirate': '☠️',
  'pirate_flag': '🏴‍☠️', 'pisces': '♓', 'pitcairn_islands': '🇵🇳', 'pizza': '🍕', 'placard': '🪧', 'place_of_worship': '🛐',
  'plant': '🌱', 'plate_with_cutlery': '🍽️', 'play': '🎮', 'play_or_pause_button': '⏯️', 'playground_slide': '🛝', 'pleading_face': '🥺',
  'please': '🙏', 'pleased': '😄', 'plunger': '🪠', 'podcast': '🎙️', 'point_down': '👇', 'point_left': '👈',
  'point_right': '👉', 'point_up': '☝️', 'point_up_2': '👆', 'poison': '💀', 'poland': '🇵🇱', 'polar_bear': '🐻‍❄️',
  'police_car': '🚓', 'police_officer': '👮', 'policeman': '👮‍♂️', 'policewoman': '👮‍♀️', 'poodle': '🐩', 'pool': '🎱',
  'poop': '💩', 'popcorn': '🍿', 'portugal': '🇵🇹', 'post_office': '🏣', 'postal_horn': '📯', 'postbox': '📮',
  'potable_water': '🚰', 'potato': '🥔', 'potted_plant': '🪴', 'pouch': '👝', 'poultry_leg': '🍗', 'pound': '💷',
  'pouring_liquid': '🫗', 'pout': '😡', 'pouting_cat': '😾', 'pouting_face': '🙎', 'pouting_man': '🙎‍♂️', 'pouting_woman': '🙎‍♀️',
  'power': '✊', 'praise': '👏', 'prank': '😜', 'pray': '🙏', 'prayer_beads': '📿', 'pregnant_man': '🫃',
  'pregnant_person': '🫄', 'pregnant_woman': '🤰', 'present': '🎁', 'press': '📰', 'pretzel': '🥨', 'previous_track_button': '⏮️',
  'pride': '🏳️‍🌈', 'prince': '🤴', 'princess': '👸', 'printer': '🖨️', 'private': '🔒', 'probing_cane': '🦯',
  'professor': '👨‍🏫', 'prosper': '🖖', 'proud': '😊', 'puerto_rico': '🇵🇷', 'punch': '👊', 'puppy': '🥺',
  'purple_circle': '🟣', 'purple_heart': '💜', 'purple_square': '🟪', 'purse': '👛', 'pushpin': '📌', 'put_litter_in_its_place': '🚮',
  'qatar': '🇶🇦', 'queen': '👑', 'question': '❓', 'quiet': '🤭', 'rabbit': '🐰', 'rabbit2': '🐇',
  'raccoon': '🦝', 'racehorse': '🐎', 'racing_car': '🏎️', 'radio': '📻', 'radio_button': '🔘', 'radioactive': '☢️',
  'rage': '😡', 'railway_car': '🚃', 'railway_track': '🛤️', 'rain': '🌂', 'rainbow': '🌈', 'rainbow_flag': '🏳️‍🌈',
  'raised_back_of_hand': '🤚', 'raised_eyebrow': '🤨', 'raised_hand': '✋', 'raised_hand_with_fingers_splayed': '🖐️', 'raised_hands': '🙌', 'raising_hand': '🙋',
  'raising_hand_man': '🙋‍♂️', 'raising_hand_woman': '🙋‍♀️', 'ram': '🐏', 'ramen': '🍜', 'rat': '🐀', 'razor': '🪒',
  'receipt': '🧾', 'record_button': '⏺️', 'recorder': '🪈', 'recycle': '♻️', 'red_car': '🚗', 'red_circle': '🔴',
  'red_envelope': '🧧', 'red_haired_man': '👨‍🦰', 'red_haired_woman': '👩‍🦰', 'red_square': '🟥', 'registered': '®️', 'relaxed': '☺️',
  'relieved': '😌', 'reminder_ribbon': '🎗️', 'repeat': '🔁', 'repeat_one': '🔂', 'rescue_worker_helmet': '⛑️', 'research': '👨‍🔬',
  'respect': '🫡', 'restroom': '🚻', 'retro': '👾', 'return': '↩️', 'reunion': '🇷🇪', 'revolving_hearts': '💞',
  'rewind': '⏪', 'rhinoceros': '🦏', 'ribbon': '🎀', 'rice': '🍚', 'rice_ball': '🍙', 'rice_cracker': '🍘',
  'rice_scene': '🎑', 'rich': '🤑', 'right_anger_bubble': '🗯️', 'rightwards_hand': '🫱', 'rightwards_pushing_hand': '🫸', 'ring': '💍',
  'ring_buoy': '🛟', 'ringed_planet': '🪐', 'robot': '🤖', 'rock': '🪨', 'rocket': '🚀', 'rockstar': '👨‍🎤',
  'rofl': '🤣', 'roll_eyes': '🙄', 'roll_of_paper': '🧻', 'roller_coaster': '🎢', 'roller_skate': '🛼', 'romania': '🇷🇴',
  'rooster': '🐓', 'rose': '🌹', 'rosette': '🏵️', 'rotating_light': '🚨', 'round_pushpin': '📍', 'rowboat': '🚣',
  'rowing_man': '🚣‍♂️', 'rowing_woman': '🚣‍♀️', 'royal': '🤴', 'ru': '🇷🇺', 'rugby_football': '🏉', 'runner': '🏃',
  'running': '🏃', 'running_man': '🏃‍♂️', 'running_shirt_with_sash': '🎽', 'running_woman': '🏃‍♀️', 'russia': '🇷🇺', 'rwanda': '🇷🇼',
  'sa': '🈂️', 'sad': '😢', 'safety_pin': '🧷', 'safety_vest': '🦺', 'sagittarius': '♐', 'sailboat': '⛵',
  'sake': '🍶', 'salt': '🧂', 'saluting_face': '🫡', 'samoa': '🇼🇸', 'san_marino': '🇸🇲', 'sandal': '👡',
  'sandwich': '🥪', 'santa': '🎅', 'sao_tome_principe': '🇸🇹', 'sarcasm': '🫠', 'sari': '🥻', 'sassy_man': '💁‍♂️',
  'sassy_woman': '💁‍♀️', 'satellite': '📡', 'satisfied': '😆', 'saudi_arabia': '🇸🇦', 'sauna_man': '🧖‍♂️', 'sauna_person': '🧖',
  'sauna_woman': '🧖‍♀️', 'sauropod': '🦕', 'save': '💾', 'saxophone': '🎷', 'scared': '😨', 'scarf': '🧣',
  'schedule': '📅', 'school': '👨‍🏫', 'school_satchel': '🎒', 'science': '🔬', 'scientist': '🧑‍🔬', 'scissors': '✂️',
  'score': '💯', 'scorpion': '🦂', 'scorpius': '♏', 'scotland': '🏴󠁧󠁢󠁳󠁣󠁴󠁿', 'scream': '😱', 'scream_cat': '🙀',
  'screen': '💻', 'screwdriver': '🪛', 'scroll': '📜', 'sea': '🐳', 'seal': '🦭', 'search': '🔍',
  'seat': '💺', 'secret': '㊙️', 'security': '🔒', 'see': '👀', 'see_no_evil': '🙈', 'seedling': '🌱',
  'selfie': '🤳', 'semaphore': '🚦', 'senegal': '🇸🇳', 'sensu': '🪭', 'serbia': '🇷🇸', 'service_dog': '🐕‍🦺',
  'seven': '7️⃣', 'sewing_needle': '🪡', 'seychelles': '🇸🇨', 'shaker': '🪇', 'shaking_face': '🫨', 'shallow_pan_of_food': '🥘',
  'shamrock': '☘️', 'shark': '🦈', 'shaved_ice': '🍧', 'sheep': '🐑', 'shell': '🐚', 'shield': '🛡️',
  'shinto_shrine': '⛩️', 'shiny': '✨', 'ship': '⚓', 'shipping': '📦', 'shirt': '👔', 'shit': '💩',
  'shock': '🫢', 'shocked': '😨', 'shoe': '👞', 'shoot': '🔫', 'shopping': '🛍️', 'shopping_cart': '🛒',
  'shorts': '🩳', 'shower': '🛀', 'shrimp': '🦐', 'shrug': '🤷', 'shuffle': '🔀', 'shushing_face': '🤫',
  'sick': '😷', 'sierra_leone': '🇸🇱', 'signal': '📡', 'signal_strength': '📶', 'silence': '🤫', 'silly': '😜',
  'silver': '🥈', 'sing': '🎤', 'singapore': '🇸🇬', 'singer': '🧑‍🎤', 'sint_maarten': '🇸🇽', 'six': '6️⃣',
  'six_pointed_star': '🔯', 'skateboard': '🛹', 'skating': '⛸️', 'ski': '🎿', 'skier': '⛷️', 'skull': '💀',
  'skull_and_crossbones': '☠️', 'skunk': '🦨', 'skyline': '🏙️', 'sled': '🛷', 'sleeping': '😴', 'sleeping_bed': '🛌',
  'sleepy': '😪', 'sleuth': '🕵️', 'slightly_frowning_face': '🙁', 'slightly_smiling_face': '🙂', 'slot_machine': '🎰', 'sloth': '🦥',
  'slovakia': '🇸🇰', 'slovenia': '🇸🇮', 'slow': '🐢', 'small_airplane': '🛩️', 'small_blue_diamond': '🔹', 'small_orange_diamond': '🔸',
  'small_red_triangle': '🔺', 'small_red_triangle_down': '🔻', 'smartphone': '📱', 'smell': '👃', 'smile': '😀', 'smile_cat': '😸',
  'smiley': '😃', 'smiley_cat': '😺', 'smiling_face_with_tear': '🥲', 'smiling_face_with_three_hearts': '🥰', 'smiling_imp': '😈', 'smirk': '😏',
  'smirk_cat': '😼', 'smoking': '🚬', 'smug': '😏', 'snail': '🐌', 'snake': '🐍', 'sneaker': '👟',
  'sneezing_face': '🤧', 'snowboarder': '🏂', 'snowflake': '❄️', 'snowman': '⛄', 'snowman_with_snow': '☃️', 'soap': '🧼',
  'sob': '😭', 'soccer': '⚽', 'socks': '🧦', 'softball': '🥎', 'solomon_islands': '🇸🇧', 'somalia': '🇸🇴',
  'soon': '🔜', 'sos': '🆘', 'sound': '👂', 'south_africa': '🇿🇦', 'south_georgia_south_sandwich_islands': '🇬🇸', 'south_sudan': '🇸🇸',
  'spa': '💆', 'space': '👨‍🚀', 'space_invader': '👾', 'spades': '♠️', 'spaghetti': '🍝', 'spain': '🇪🇸',
  'sparkle': '❇️', 'sparkler': '🎇', 'sparkles': '✨', 'sparkling_heart': '💖', 'speak_no_evil': '🙊', 'speaker': '🔈',
  'speaking_head': '🗣️', 'speech_balloon': '💬', 'speechless': '😯', 'speed': '🐎', 'speedboat': '🚤', 'spicy': '🌶️',
  'spider': '🕷️', 'spider_web': '🕸️', 'spiral_calendar': '🗓️', 'spiral_notepad': '🗒️', 'spock': '🖖', 'sponge': '🧽',
  'spoon': '🥄', 'sport': '👟', 'sports': '⚽', 'spring': '🌸', 'squid': '🦑', 'sri_lanka': '🇱🇰',
  'st_barthelemy': '🇧🇱', 'st_helena': '🇸🇭', 'st_kitts_nevis': '🇰🇳', 'st_lucia': '🇱🇨', 'st_martin': '🇲🇫', 'st_pierre_miquelon': '🇵🇲',
  'st_vincent_grenadines': '🇻🇨', 'stadium': '🏟️', 'standing_man': '🧍‍♂️', 'standing_person': '🧍', 'standing_woman': '🧍‍♀️', 'star': '💫',
  'star2': '🌟', 'star_and_crescent': '☪️', 'star_of_david': '✡️', 'star_struck': '🤩', 'stars': '🌠', 'station': '🚉',
  'stats': '📊', 'statue_of_liberty': '🗽', 'steam_locomotive': '🚂', 'steamy': '🧖', 'stethoscope': '🩺', 'stew': '🍲',
  'stone': '🗿', 'stop': '✋', 'stop_button': '⏹️', 'stop_sign': '🛑', 'stopwatch': '⏱️', 'straight_ruler': '📏',
  'strawberry': '🍓', 'strong': '💪', 'struggling': '😣', 'stuck_out_tongue': '😛', 'stuck_out_tongue_closed_eyes': '😝', 'stuck_out_tongue_winking_eye': '😜',
  'student': '🧑‍🎓', 'studio_microphone': '🎙️', 'stuffed_flatbread': '🥙', 'stunned': '😧', 'subscription': '💳', 'sudan': '🇸🇩',
  'summer': '🍹', 'sun_behind_large_cloud': '🌥️', 'sun_behind_rain_cloud': '🌦️', 'sun_behind_small_cloud': '🌤️', 'sun_with_face': '🌞', 'sunflower': '🌻',
  'sunglasses': '😎', 'sunny': '☀️', 'sunrise': '🌅', 'sunrise_over_mountains': '🌄', 'superhero': '🦸', 'superhero_man': '🦸‍♂️',
  'superhero_woman': '🦸‍♀️', 'supervillain': '🦹', 'supervillain_man': '🦹‍♂️', 'supervillain_woman': '🦹‍♀️', 'surfer': '🏄', 'surfing_man': '🏄‍♂️',
  'surfing_woman': '🏄‍♀️', 'suriname': '🇸🇷', 'surprise': '😮', 'sushi': '🍣', 'suspension_railway': '🚟', 'suspicious': '🤨',
  'svalbard_jan_mayen': '🇸🇯', 'swan': '🦢', 'swaziland': '🇸🇿', 'sweat': '😥', 'sweat_drops': '💦', 'sweat_smile': '😅',
  'sweating': '🥵', 'sweden': '🇸🇪', 'sweet': '🍬', 'sweet_potato': '🍠', 'swim_brief': '🩲', 'swimmer': '🏊',
  'swimming_man': '🏊‍♂️', 'swimming_woman': '🏊‍♀️', 'swirl': '🌀', 'switzerland': '🇨🇭', 'symbols': '🔣', 'synagogue': '🕍',
  'sync': '🔄', 'syria': '🇸🇾', 'syringe': '💉', 't-rex': '🦖', 'taco': '🌮', 'tada': '🎉',
  'tag': '🏷️', 'taiwan': '🇹🇼', 'tajikistan': '🇹🇯', 'takeout_box': '🥡', 'tamale': '🫔', 'tanabata_tree': '🎋',
  'tangerine': '🍊', 'tanzania': '🇹🇿', 'target': '🎯', 'taste': '👅', 'taurus': '♉', 'taxi': '🚕',
  'tea': '🍵', 'teacher': '🧑‍🏫', 'team': '👥', 'teapot': '🫖', 'tear': '😢', 'tears': '😂',
  'technologist': '🧑‍💻', 'teddy_bear': '🧸', 'telephone': '☎️', 'telephone_receiver': '📞', 'telescope': '🔭', 'tempura': '🍤',
  'tennis': '🎾', 'tent': '⛺', 'test_tube': '🧪', 'thailand': '🇹🇭', 'thanks': '🙇', 'thanksgiving': '🦃',
  'theater': '🎭', 'thermometer': '🌡️', 'thinking': '🤔', 'thong_sandal': '🩴', 'thought_balloon': '💭', 'thread': '🧵',
  'three': '3️⃣', 'thumbsdown': '👎', 'thumbsup': '👍', 'thunder': '⚡', 'ticket': '🎫', 'tickets': '🎟️',
  'tiger': '🐯', 'tiger2': '🐅', 'time': '⌛', 'timer_clock': '⏲️', 'timor_leste': '🇹🇱', 'tipping_hand_man': '💁‍♂️',
  'tipping_hand_person': '💁', 'tipping_hand_woman': '💁‍♀️', 'tired': '😪', 'tired_face': '😫', 'tm': '™️', 'toast': '🍞',
  'togo': '🇹🇬', 'toilet': '🚽', 'tokelau': '🇹🇰', 'tokyo_tower': '🗼', 'tomato': '🍅', 'tonga': '🇹🇴',
  'tongue': '😋', 'tool': '🔨', 'toolbox': '🧰', 'tooth': '🦷', 'toothbrush': '🪥', 'top': '🔝',
  'tophat': '🎩', 'tornado': '🌪️', 'tr': '🇹🇷', 'trackball': '🖲️', 'tracks': '👣', 'tractor': '🚜',
  'trademark': '™️', 'traffic_light': '🚥', 'train': '🚂', 'train2': '🚆', 'tram': '🚊', 'transgender_flag': '🏳️‍⚧️',
  'transgender_symbol': '⚧️', 'trash': '🗑️', 'travel': '🗺️', 'triangular_flag_on_post': '🚩', 'triangular_ruler': '📐', 'trident': '🔱',
  'trinidad_tobago': '🇹🇹', 'tristan_da_cunha': '🇹🇦', 'triumph': '😤', 'troll': '🧌', 'trolleybus': '🚎', 'trophy': '🏆',
  'tropical_drink': '🍹', 'tropical_fish': '🐠', 'truck': '🚚', 'trumpet': '🎺', 'tshirt': '👕', 'tulip': '🌷',
  'tumbler_glass': '🥃', 'tunisia': '🇹🇳', 'turkey': '🦃', 'turkmenistan': '🇹🇲', 'turks_caicos_islands': '🇹🇨', 'turtle': '🐢',
  'tuvalu': '🇹🇻', 'tv': '📺', 'twisted_rightwards_arrows': '🔀', 'two': '2️⃣', 'two_hearts': '💕', 'two_men_holding_hands': '👬',
  'two_women_holding_hands': '👭', 'u5272': '🈹', 'u5408': '🈴', 'u55b6': '🈺', 'u6307': '🈯', 'u6708': '🈷️',
  'u6709': '🈶', 'u6e80': '🈵', 'u7121': '🈚', 'u7533': '🈸', 'u7981': '🈲', 'u7a7a': '🈳',
  'ufo': '👽', 'uganda': '🇺🇬', 'uk': '🇬🇧', 'ukraine': '🇺🇦', 'umbrella': '☔', 'unamused': '😒',
  'underage': '🔞', 'unicorn': '🦄', 'united': '🇺🇸', 'united_arab_emirates': '🇦🇪', 'united_nations': '🇺🇳', 'university': '🎓',
  'unlock': '🔓', 'up': '🆙', 'upset': '😫', 'upside_down_face': '🙃', 'uruguay': '🇺🇾', 'us': '🇺🇸',
  'us_outlying_islands': '🇺🇲', 'us_virgin_islands': '🇻🇮', 'user': '👤', 'users': '👥', 'uzbekistan': '🇺🇿', 'v': '✌️',
  'vacation': '🍹', 'vampire': '🧛', 'vampire_man': '🧛‍♂️', 'vampire_woman': '🧛‍♀️', 'vanuatu': '🇻🇺', 'vatican_city': '🇻🇦',
  'venezuela': '🇻🇪', 'vertical_traffic_light': '🚦', 'vhs': '📼', 'vibration_mode': '📳', 'victory': '✌️', 'video': '🎥',
  'video_camera': '📹', 'video_game': '🎮', 'vietnam': '🇻🇳', 'violin': '🎻', 'virgo': '♍', 'volcano': '🌋',
  'volleyball': '🏐', 'volume': '🔇', 'vomiting_face': '🤮', 'vs': '🆚', 'vulcan_salute': '🖖', 'wacky': '🤪',
  'waffle': '🧇', 'wales': '🏴󠁧󠁢󠁷󠁬󠁳󠁿', 'walking': '🚶', 'walking_man': '🚶‍♂️', 'walking_woman': '🚶‍♀️', 'wallis_futuna': '🇼🇫',
  'waning_crescent_moon': '🌘', 'waning_gibbous_moon': '🌖', 'warning': '⚠️', 'wastebasket': '🗑️', 'watch': '👀', 'water': '💦',
  'water_buffalo': '🐃', 'water_polo': '🤽', 'watermelon': '🍉', 'wave': '👋', 'wavy_dash': '〰️', 'waxing_crescent_moon': '🌒',
  'waxing_gibbous_moon': '🌔', 'wc': '🚽', 'weapon': '🔫', 'weary': '😩', 'weather': '☀️', 'wedding': '🤵',
  'weight_lifting': '🏋️', 'weight_lifting_man': '🏋️‍♂️', 'weight_lifting_woman': '🏋️‍♀️', 'western_sahara': '🇪🇭', 'whale': '🐳', 'whale2': '🐋',
  'wheel': '🛞', 'wheel_of_dharma': '☸️', 'wheelchair': '♿', 'whew': '😌', 'whine': '😫', 'whisky': '🥃',
  'white_check_mark': '✅', 'white_circle': '⚪', 'white_flag': '🏳️', 'white_flower': '💮', 'white_haired_man': '👨‍🦳', 'white_haired_woman': '👩‍🦳',
  'white_heart': '🤍', 'white_large_square': '⬜', 'white_medium_small_square': '◽', 'white_medium_square': '◻️', 'white_small_square': '▫️', 'white_square_button': '🔳',
  'whoops': '🤭', 'wifi': '📶', 'wilted_flower': '🥀', 'wind': '💨', 'wind_chime': '🎐', 'wind_face': '🌬️',
  'window': '🪟', 'wine_glass': '🍷', 'wing': '🪽', 'wink': '😉', 'winner': '🏆', 'winter': '❄️',
  'wip': '🚧', 'wireless': '🛜', 'wish': '🙏', 'wizard': '🧙', 'wolf': '🐺', 'woman': '👩',
  'woman_artist': '👩‍🎨', 'woman_astronaut': '👩‍🚀', 'woman_beard': '🧔‍♀️', 'woman_cartwheeling': '🤸‍♀️', 'woman_cook': '👩‍🍳', 'woman_dancing': '💃',
  'woman_facepalming': '🤦‍♀️', 'woman_factory_worker': '👩‍🏭', 'woman_farmer': '👩‍🌾', 'woman_feeding_baby': '👩‍🍼', 'woman_firefighter': '👩‍🚒', 'woman_health_worker': '👩‍⚕️',
  'woman_in_manual_wheelchair': '👩‍🦽', 'woman_in_motorized_wheelchair': '👩‍🦼', 'woman_in_tuxedo': '🤵‍♀️', 'woman_judge': '👩‍⚖️', 'woman_juggling': '🤹‍♀️', 'woman_mechanic': '👩‍🔧',
  'woman_office_worker': '👩‍💼', 'woman_pilot': '👩‍✈️', 'woman_playing_handball': '🤾‍♀️', 'woman_playing_water_polo': '🤽‍♀️', 'woman_scientist': '👩‍🔬', 'woman_shrugging': '🤷‍♀️',
  'woman_singer': '👩‍🎤', 'woman_student': '👩‍🎓', 'woman_teacher': '👩‍🏫', 'woman_technologist': '👩‍💻', 'woman_with_headscarf': '🧕', 'woman_with_probing_cane': '👩‍🦯',
  'woman_with_turban': '👳‍♀️', 'woman_with_veil': '👰‍♀️', 'womans_clothes': '👚', 'womans_hat': '👒', 'women_wrestling': '🤼‍♀️', 'womens': '🚺',
  'wood': '🌲', 'woozy_face': '🥴', 'workout': '💦', 'world': '🌍', 'world_map': '🗺️', 'worm': '🪱',
  'worried': '😟', 'wow': '😮', 'wrench': '🔧', 'wrestling': '🤼', 'writing_hand': '✍️', 'x': '❌',
  'x_ray': '🩻', 'yarn': '🧶', 'yawning_face': '🥱', 'yellow_circle': '🟡', 'yellow_heart': '💛', 'yellow_square': '🟨',
  'yemen': '🇾🇪', 'yen': '💴', 'yes': '🆗', 'yin_yang': '☯️', 'yo_yo': '🪀', 'yum': '😋',
  'zambia': '🇿🇲', 'zany_face': '🤪', 'zap': '⚡', 'zebra': '🦓', 'zero': '0️⃣', 'zimbabwe': '🇿🇼',
  'zipper_mouth_face': '🤐', 'zombie': '🧟', 'zombie_man': '🧟‍♂️', 'zombie_woman': '🧟‍♀️', 'zoom': '🔍', 'zzz': '😴',
};
