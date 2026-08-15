// R38 FIX-04 (A4 档): 客户端 URL/实体兜底检测 —— Android WEB_URL + addUrlsByPattern 的 ArkTS 移植
// 无实体文本兜底 (老消息/离线缓存/本地消息等 TDLib 未下发实体时, 消息渲染链本地检测可点实体)
//
// Android 出处 (参照库 Telegram/TMessagesProj, 只读):
//   - LinkifyPort.java:7-215            WEB_URL 完整正则 (IANA 顶级域名白名单 + 严格主机名 + IPv4 + 端口 + 路径/查询)
//   - AndroidUtilities.java:1245-1259   makeUrl 前缀规则 (无协议补 http://, 协议大小写归一)
//   - AndroidUtilities.java:1292-1300   sUrlMatchFilter (前置 @ 拒绝, 防邮箱串扰)
//   - AndroidUtilities.java:1407-1450   pruneOverlaps (重叠 URL 保留长者)
//   - MessageObject.java:7639-7758      addUrlsByPattern + urlPattern(:7657, patternType=0 消息文本路径)
//
// 语义对齐:
//   - offset/length 按 UTF-16 码元计 (与 TDLib textEntity 一致; JS 字符串长度/索引天然 UTF-16)
//   - 正则用 'u' 标志: 补充平面区间 (\uD840\uDC00-\uD87F\uDFFD 等) 按码点解析, 与 Java 补充字符语义一致
//   - Java (?i:...) 内联标志组 (ES2025 提案, 鸿蒙运行时不可依赖) 展开为逐字符大小写类
//   - Java \s = [ \t\n\x0B\f\r] (不含 NBSP 等), 显式写类保持逐字节一致
//   - Java 字符类交集 &&[^\u00A0[\u2000-\u200A]\u2028\u2029\u202F\u3000]] 展开为预减区间
//   - JS 'u' 标志下字符类外的非语法字符恒等转义非法 (Java 任意 \X 恒等转义合法):
//     \_ \: \% \@ \- 等类外出现处全部裸写 (语义不变; 类内转义保留)
//   - Java (?<!:\/\/) 后顾断言改为无协议匹配后置 '//' 前缀检查 (语义等价, 规避运行时后顾支持差异)
//   - 有意不复刻 Android gatherLinks 的 Spannable 预处理 (AndroidUtilities.java:1263-1270:
//     '─'→空格、尾 '_'→'a'), 那会改变渲染文本与偏移, 且仅防 Java 正则历史性问题

/** 检测到的实体; offset/length 按 UTF-16 码元计, 与 TDLib textEntity 一致 */
export interface Entity {
  /** 'url' / 'mention' / 'hashtag' / 'cashtag' / 'bot_command' */
  type: string;
  offset: number;
  length: number;
  /** 仅 url 类实体非空 (makeUrl 前缀规则: 无协议补 http://, 大小写归一) */
  url: string;
}

// ---------------------------------------------------------------------------
// 正则片段 (LinkifyPort.java 逐片段移植; 片段内转义与 Java 源字符串逐字节一致:
// Java "\\-" 与 ArkTS '\\-' 解码后同为正则源 \-, Java "\u0434" 与 ArkTS '\u0434' 同为字符)

/** LinkifyPort.java:7-122 IANA 顶级域名白名单 (含 IDN 与 xn-- 国际化域名枚举) */
const IANA_TOP_LEVEL_DOMAINS: string = '(?:'
  + '(?:aaa|adnl|aarp|abb|abbott|abogado|academy|accenture|accountant|accountants|aco|active'
  + '|actor|ads|adult|aeg|aero|afl|agency|aig|airforce|airtel|allfinanz|alsace|amica|amsterdam'
  + '|android|apartments|app|apple|aquarelle|aramco|archi|army|arpa|arte|asia|associates'
  + '|attorney|auction|audio|auto|autos|axa|azure|a[cdefgilmoqrstuwxz])'
  + '|(?:band|bank|bar|barcelona|barclaycard|barclays|bargains|bauhaus|bayern|bbc|bbva'
  + '|bcn|beats|beer|bentley|berlin|best|bet|bharti|bible|bid|bike|bing|bingo|bio|biz|black'
  + '|blackfriday|bloomberg|blue|bms|bmw|bnl|bnpparibas|boats|bom|bond|boo|boots|boutique'
  + '|bradesco|bridgestone|broadway|broker|brother|brussels|budapest|build|builders|business'
  + '|buzz|bzh|b[abdefghijmnorstvwyz])'
  + '|(?:cab|cafe|cal|camera|camp|cancerresearch|canon|capetown|capital|car|caravan|cards'
  + '|care|career|careers|cars|cartier|casa|cash|casino|cat|catering|cba|cbn|ceb|center|ceo'
  + '|cern|cfa|cfd|chanel|channel|chat|cheap|chloe|christmas|chrome|church|cipriani|cisco'
  + '|citic|city|cityeats|claims|cleaning|click|clinic|clothing|cloud|club|clubmed|coach'
  + '|codes|coffee|college|cologne|com|commbank|community|company|computer|comsec|condos'
  + '|construction|consulting|contractors|cooking|cool|coop|corsica|country|coupons|courses'
  + '|credit|creditcard|creditunion|cricket|crown|crs|cruises|csc|cuisinella|cymru|cyou|c[acdfghiklmnoruvwxyz])'
  + '|(?:dabur|dad|dance|date|dating|datsun|day|dclk|deals|degree|delivery|dell|delta'
  + '|democrat|dental|dentist|desi|design|dev|diamonds|diet|digital|direct|directory|discount'
  + '|dnp|docs|dog|doha|domains|doosan|download|drive|durban|dvag|d[ejkmoz])'
  + '|(?:earth|eat|edu|education|email|emerck|energy|engineer|engineering|enterprises'
  + '|epson|equipment|erni|esq|estate|eurovision|eus|events|everbank|exchange|expert|exposed'
  + '|express|e[cegrstu])'
  + '|(?:fage|fail|fairwinds|faith|family|fan|fans|farm|fashion|feedback|ferrero|film'
  + '|final|finance|financial|firmdale|fish|fishing|fit|fitness|flights|florist|flowers|flsmidth'
  + '|fly|foo|football|forex|forsale|forum|foundation|frl|frogans|fund|furniture|futbol|fyi'
  + '|f[ijkmor])'
  + '|(?:gal|gallery|game|garden|gbiz|gdn|gea|gent|genting|ggee|gift|gifts|gives|giving'
  + '|glass|gle|global|globo|gmail|gmo|gmx|gold|goldpoint|golf|goo|goog|google|gop|gov|grainger'
  + '|graphics|gratis|green|gripe|group|gucci|guge|guide|guitars|guru|g[abdefghilmnpqrstuwy])'
  + '|(?:hamburg|hangout|haus|healthcare|help|here|hermes|hiphop|hitachi|hiv|hockey|holdings'
  + '|holiday|homedepot|homes|honda|horse|host|hosting|hoteles|hotmail|house|how|hsbc|hyundai'
  + '|h[kmnrtu])'
  + '|(?:ibm|icbc|ice|icu|ifm|iinet|immo|immobilien|industries|infiniti|info|ing|ink|institute'
  + '|insure|int|international|investments|ipiranga|irish|ist|istanbul|itau|iwc|i[delmnoqrst])'
  + '|(?:jaguar|java|jcb|jetzt|jewelry|jlc|jll|jobs|joburg|jprs|juegos|j[emop])'
  + '|(?:kaufen|kddi|kia|kim|kinder|kitchen|kiwi|koeln|komatsu|krd|kred|kyoto|k[eghimnprwyz])'
  + '|(?:lacaixa|lancaster|land|landrover|lasalle|lat|latrobe|law|lawyer|lds|lease|leclerc'
  + '|legal|lexus|lgbt|liaison|lidl|life|lifestyle|lighting|limited|limo|linde|link|live'
  + '|lixil|loan|loans|lol|london|lotte|lotto|love|ltd|ltda|lupin|luxe|luxury|l[abcikrstuvy])'
  + '|(?:madrid|maif|maison|man|management|mango|market|marketing|markets|marriott|mba'
  + '|media|meet|melbourne|meme|memorial|men|menu|meo|miami|microsoft|mil|mini|mma|mobi|moda'
  + '|moe|moi|mom|monash|money|montblanc|mormon|mortgage|moscow|motorcycles|mov|movie|movistar'
  + '|mtn|mtpc|mtr|museum|mutuelle|m[acdeghklmnopqrstuvwxyz])'
  + '|(?:nadex|nagoya|name|navy|nec|net|netbank|network|neustar|new|news|nexus|ngo|nhk'
  + '|nico|ninja|nissan|nokia|nra|nrw|ntt|nyc|n[acefgilopruz])'
  + '|(?:obi|office|okinawa|omega|one|ong|onl|online|ooo|oracle|orange|org|organic|osaka'
  + '|otsuka|ovh|om)'
  + '|(?:page|panerai|paris|partners|parts|party|pet|pharmacy|philips|photo|photography'
  + '|photos|physio|piaget|pics|pictet|pictures|ping|pink|pizza|place|play|playstation|plumbing'
  + '|plus|pohl|poker|porn|post|praxi|press|pro|prod|productions|prof|properties|property'
  + '|protection|pub|p[aefghklmnrstwy])'
  + '|(?:qpon|quebec|qa)'
  + '|(?:racing|realtor|realty|recipes|red|redstone|rehab|reise|reisen|reit|ren|rent|rentals'
  + '|repair|report|republican|rest|restaurant|review|reviews|rich|ricoh|rio|rip|rocher|rocks'
  + '|rodeo|rsvp|ruhr|run|rwe|ryukyu|r[eosuw])'
  + '|(?:saarland|sakura|sale|samsung|sandvik|sandvikcoromant|sanofi|sap|sapo|sarl|saxo'
  + '|sbs|sca|scb|schmidt|scholarships|school|schule|schwarz|science|scor|scot|seat|security'
  + '|seek|sener|services|seven|sew|sex|sexy|shiksha|shoes|show|shriram|singles|site|ski'
  + '|sky|skype|sncf|soccer|social|software|sohu|solar|solutions|sony|soy|space|spiegel|spreadbetting'
  + '|srl|stada|starhub|statoil|stc|stcgroup|stockholm|studio|study|style|sucks|supplies'
  + '|supply|support|surf|surgery|suzuki|swatch|swiss|sydney|systems|s[abcdeghijklmnortuvxyz])'
  + '|(?:ton|tab|taipei|tatamotors|tatar|tattoo|tax|taxi|team|tech|technology|tel|telefonica'
  + '|temasek|tennis|thd|theater|theatre|tickets|tienda|tips|tires|tirol|today|tokyo|tools'
  + '|top|toray|toshiba|tours|town|toyota|toys|trade|trading|training|travel|trust|tui|t[cdfghjklmnortvwz])'
  + '|(?:ubs|university|uno|uol|u[agksyz])'
  + '|(?:vacations|vana|vegas|ventures|versicherung|vet|viajes|video|villas|vin|virgin'
  + '|vision|vista|vistaprint|viva|vlaanderen|vodka|vote|voting|voto|voyage|v[aceginu])'
  + '|(?:wales|walter|wang|watch|webcam|website|wed|wedding|weir|whoswho|wien|wiki|williamhill'
  + '|win|windows|wine|wme|work|works|world|wtc|wtf|w[fs])'
  + '|(?:\u03b5\u03bb|\u0431\u0435\u043b|\u0434\u0435\u0442\u0438|\u043a\u043e\u043c|\u043c\u043a\u0434'
  + '|\u043c\u043e\u043d|\u043c\u043e\u0441\u043a\u0432\u0430|\u043e\u043d\u043b\u0430\u0439\u043d'
  + '|\u043e\u0440\u0433|\u0440\u0443\u0441|\u0440\u0444|\u0441\u0430\u0439\u0442|\u0441\u0440\u0431'
  + '|\u0443\u043a\u0440|\u049b\u0430\u0437|\u0570\u0561\u0575|\u05e7\u05d5\u05dd|\u0627\u0631\u0627\u0645\u0643\u0648'
  + '|\u0627\u0644\u0627\u0631\u062f\u0646|\u0627\u0644\u062c\u0632\u0627\u0626\u0631|\u0627\u0644\u0633\u0639\u0648\u062f\u064a\u0629'
  + '|\u0627\u0644\u0645\u063a\u0631\u0628|\u0627\u0645\u0627\u0631\u0627\u062a|\u0627\u06cc\u0631\u0627\u0646'
  + '|\u0628\u0627\u0632\u0627\u0631|\u0628\u06be\u0627\u0631\u062a|\u062a\u0648\u0646\u0633'
  + '|\u0633\u0648\u062f\u0627\u0646|\u0633\u0648\u0631\u064a\u0629|\u0634\u0628\u0643\u0629'
  + '|\u0639\u0631\u0627\u0642|\u0639\u0645\u0627\u0646|\u0641\u0644\u0633\u0637\u064a\u0646'
  + '|\u0642\u0637\u0631|\u0643\u0648\u0645|\u0645\u0635\u0631|\u0645\u0644\u064a\u0633\u064a\u0627'
  + '|\u0645\u0648\u0642\u0639|\u0915\u0949\u092e|\u0928\u0947\u091f|\u092d\u093e\u0930\u0924'
  + '|\u0938\u0902\u0917\u0920\u0928|\u09ad\u09be\u09b0\u09a4|\u0a2d\u0a3e\u0a30\u0a24|\u0aad\u0abe\u0ab0\u0aa4'
  + '|\u0b87\u0ba8\u0bcd\u0ba4\u0bbf\u0baf\u0bbe|\u0b87\u0bb2\u0b99\u0bcd\u0b95\u0bc8|\u0b9a\u0bbf\u0b99\u0bcd\u0b95\u0baa\u0bcd\u0baa\u0bc2\u0bb0\u0bcd'
  + '|\u0c2d\u0c3e\u0c30\u0c24\u0c4d|\u0dbd\u0d82\u0d9a\u0dcf|\u0e04\u0e2d\u0e21|\u0e44\u0e17\u0e22'
  + '|\u10d2\u10d4|\u307f\u3093\u306a|\u30b0\u30fc\u30b0\u30eb|\u30b3\u30e0|\u4e16\u754c'
  + '|\u4e2d\u4fe1|\u4e2d\u56fd|\u4e2d\u570b|\u4e2d\u6587\u7f51|\u4f01\u4e1a|\u4f5b\u5c71'
  + '|\u4fe1\u606f|\u5065\u5eb7|\u516b\u5366|\u516c\u53f8|\u516c\u76ca|\u53f0\u6e7e|\u53f0\u7063'
  + '|\u5546\u57ce|\u5546\u5e97|\u5546\u6807|\u5728\u7ebf|\u5927\u62ff|\u5a31\u4e50|\u5de5\u884c'
  + '|\u5e7f\u4e1c|\u6148\u5584|\u6211\u7231\u4f60|\u624b\u673a|\u653f\u52a1|\u653f\u5e9c'
  + '|\u65b0\u52a0\u5761|\u65b0\u95fb|\u65f6\u5c1a|\u673a\u6784|\u6de1\u9a6c\u9521|\u6e38\u620f'
  + '|\u70b9\u770b|\u79fb\u52a8|\u7ec4\u7ec7\u673a\u6784|\u7f51\u5740|\u7f51\u5e97|\u7f51\u7edc'
  + '|\u8c37\u6b4c|\u96c6\u56e2|\u98de\u5229\u6d66|\u9910\u5385|\u9999\u6e2f|\ub2f7\ub137'
  + '|\ub2f7\ucef4|\uc0bc\uc131|\ud55c\uad6d|xbox'
  + '|xerox|xin|xn--11b4c3d|xn--1qqw23a|xn--30rr7y|xn--3bst00m|xn--3ds443g'
  + '|xn--3e0b707e|xn--3pxu8k|xn--42c2d9a|xn--45brj9c|xn--45q11c|xn--4gbrim'
  + '|xn--55qw42g|xn--55qx5d|xn--6frz82g|xn--6qq986b3xl|xn--80adxhks'
  + '|xn--80ao21a|xn--80asehdb|xn--80aswg|xn--90a3ac|xn--90ais|xn--9dbq2a'
  + '|xn--9et52u|xn--b4w605ferd|xn--c1avg|xn--c2br7g|xn--cg4bki|xn--clchc0ea0b2g2a9gcd'
  + '|xn--czr694b|xn--czrs0t|xn--czru2d|xn--d1acj3b|xn--d1alf|xn--efvy88h'
  + '|xn--estv75g|xn--fhbei|xn--fiq228c5hs|xn--fiq64b|xn--fiqs8s|xn--fiqz9s'
  + '|xn--fjq720a|xn--flw351e|xn--fpcrj9c3d|xn--fzc2c9e2c|xn--gecrj9c'
  + '|xn--h2brj9c|xn--hxt814e|xn--i1b6b1a6a2e|xn--imr513n|xn--io0a7i'
  + '|xn--j1aef|xn--j1amh|xn--j6w193g|xn--kcrx77d1x4a|xn--kprw13d|xn--kpry57d'
  + '|xn--kput3i|xn--l1acc|xn--lgbbat1ad8j|xn--mgb9awbf|xn--mgba3a3ejt'
  + '|xn--mgba3a4f16a|xn--mgbaam7a8h|xn--mgbab2bd|xn--mgbayh7gpa|xn--mgbbh1a71e'
  + '|xn--mgbc0a9azcg|xn--mgberp4a5d4ar|xn--mgbpl2fh|xn--mgbtx2b|xn--mgbx4cd0ab'
  + '|xn--mk1bu44c|xn--mxtq1m|xn--ngbc5azd|xn--node|xn--nqv7f|xn--nqv7fs00ema'
  + '|xn--nyqy26a|xn--o3cw4h|xn--ogbpf8fl|xn--p1acf|xn--p1ai|xn--pgbs0dh'
  + '|xn--pssy2u|xn--q9jyb4c|xn--qcka1pmc|xn--qxam|xn--rhqv96g|xn--s9brj9c'
  + '|xn--ses554g|xn--t60b56a|xn--tckwe|xn--unup4y|xn--vermgensberater-ctb'
  + '|xn--vermgensberatung-pwb|xn--vhquv|xn--vuq861b|xn--wgbh1c|xn--wgbl6a'
  + '|xn--xhq521b|xn--xkc2al3hye2a|xn--xkc2dl3a5ee0h|xn--y9a3aq|xn--yfro4i67o'
  + '|xn--ygbi2ammx|xn--zfr164b|xperia|xxx|xyz)'
  + '|(?:yachts|yamaxun|yandex|yodobashi|yoga|yokohama|youtube|y[et])'
  + '|(?:zara|zip|zone|zuerich|z[amw]))';

/** LinkifyPort.java:167 PUNYCODE_TLD (国际化域名 xn-- 形态; Java 的 \- 类外恒等转义在 'u' 标志下非法, 裸写) */
const PUNYCODE_TLD: string = 'xn--[\\w\\-]{0,58}\\w';

/**
 * LinkifyPort.java:142-160 UCS_CHAR_FIXED — Java 字符类交集
 *   [.. && [^\u00A0 [\u2000-\u200A] \u2028 \u2029 \u202F \u3000]] 展开为预减区间:
 *   \u00A0-\uD7FF 减去 {\u00A0, \u2000-\u200A, \u2028, \u2029, \u202F, \u3000}
 *   = \u00A1-\u1FFF + \u200B-\u2027 + \u202A-\u202E + \u2030-\u2FFF + \u3001-\uD7FF;
 *   补充平面区间 (13 段, Java 原文已剔除 \uD800\uDC00-\uD83F\uDFFD 首段) 原样保留。
 *   'u' 标志下 \uD840\uDC00-\uD87F\uDFFD 按码点区间解析 (与 Java 补充字符语义一致)。
 *   注意: 本常量只含类内容 (无外层括号) — Java 的 [LABEL_CHAR] 类内嵌类结构会在
 *   'u' 标志下产生类外字面 ']' (非法转义语境), 组合类时直接内联本内容
 */
const UCS_CHAR_FIXED: string = '\u00A1-\u1FFF' + '\u200B-\u2027' + '\u202A-\u202E' + '\u2030-\u2FFF' + '\u3001-\uD7FF'
  + '\uF900-\uFDCF' + '\uFDF0-\uFFEF'
  + '\uD840\uDC00-\uD87F\uDFFD' + '\uD880\uDC00-\uD8BF\uDFFD' + '\uD8C0\uDC00-\uD8FF\uDFFD'
  + '\uD900\uDC00-\uD93F\uDFFD' + '\uD940\uDC00-\uD97F\uDFFD' + '\uD980\uDC00-\uD9BF\uDFFD'
  + '\uD9C0\uDC00-\uD9FF\uDFFD' + '\uDA00\uDC00-\uDA3F\uDFFD' + '\uDA40\uDC00-\uDA7F\uDFFD'
  + '\uDA80\uDC00-\uDABF\uDFFD' + '\uDAC0\uDC00-\uDAFF\uDFFD' + '\uDB00\uDC00-\uDB3F\uDFFD'
  + '\uDB44\uDC00-\uDB7F\uDFFD';

/** LinkifyPort.java:161-165 IPv4 (末段允许 0 开头的 [0-9], 其余段首字 [1-9]) */
const IP_ADDRESS_STRING: string =
  '((25[0-5]|2[0-4][0-9]|[0-1][0-9]{2}|[1-9][0-9]|[1-9])\\.(25[0-5]|2[0-4]'
  + '[0-9]|[0-1][0-9]{2}|[1-9][0-9]|[1-9]|0)\\.(25[0-5]|2[0-4][0-9]|[0-1]'
  + '[0-9]{2}|[1-9][0-9]|[1-9]|0)\\.(25[0-5]|2[0-4][0-9]|[0-1][0-9]{2}'
  + '|[1-9][0-9]|[0-9]))';

/** LinkifyPort.java:168 LABEL_CHAR (域名标签字符: ASCII 字母数字 + UCS; 类内容, 无外层括号) */
const LABEL_CHAR: string = 'a-zA-Z0-9' + UCS_CHAR_FIXED;

/** LinkifyPort.java:169 IRI_LABEL (单段标签, 中段允许 _ 与 -) */
const IRI_LABEL: string = '[' + LABEL_CHAR + '](?:[' + LABEL_CHAR + '_\\-]{0,61}[' + LABEL_CHAR + ']){0,1}';

/** LinkifyPort.java:170 STRICT_TLD (白名单 + 国际化域名) */
const STRICT_TLD: string = '(?:' + IANA_TOP_LEVEL_DOMAINS + '|' + PUNYCODE_TLD + ')';

/** LinkifyPort.java:171 STRICT_HOST_NAME */
const STRICT_HOST_NAME: string = '(?:(?:' + IRI_LABEL + '\\.)+' + STRICT_TLD + ')';

/** LinkifyPort.java:172 STRICT_DOMAIN_NAME */
const STRICT_DOMAIN_NAME: string = '(?:' + STRICT_HOST_NAME + '|' + IP_ADDRESS_STRING + ')';

/**
 * LinkifyPort.java:177 PROTOCOL — Java 源 (?i:http|https|ton|tg|tonsite)://
 * 内联标志组为 ES2025 提案 (鸿蒙运行时不可依赖), 展开为逐字符大小写类, 语义等价
 */
const PROTOCOL: string = '(?:[hH][tT][tT][pP](?:[sS])?|[tT][oO][nN](?:[sS][iI][tT][eE])?|[tT][gG])://';

/** LinkifyPort.java:178 WORD_BOUNDARY */
const WORD_BOUNDARY: string = '(?:\\b|$|^)';

/** LinkifyPort.java:179-181 USER_INFO (可选 user:pass@); JS 'u' 标志仅允许 SyntaxCharacter 类内转义,
 *  Java 的 \! \, \; \& \= \@ \% \: 等冗余恒等转义全部裸写 (类内语义不变) */
const USER_INFO: string = '(?:[a-zA-Z0-9\\$\\-_\\.\\+!\\*\'\\(' + '\\)'
  + ',;?&=]|(?:%[a-fA-F0-9]{2})){1,64}(?::(?:[a-zA-Z0-9\\$\\-_\\.\\+!\\*\'\\('
  + '\\)' + ',;?&=]|(?:%[a-fA-F0-9]{2})){1,25})?@';

/** LinkifyPort.java:182 PORT_NUMBER (类外 \: 恒等转义在 'u' 标志下非法, 裸写) */
const PORT_NUMBER: string = ':\\d{1,5}';

/** LinkifyPort.java:183 PATH_AND_QUERY (类内冗余恒等转义裸写, 同 USER_INFO) */
const PATH_AND_QUERY: string = '[/\\?](?:(?:[' + LABEL_CHAR + ';/\\?:@&=#~'
  + '\\-\\.\\+!\\*\'\\(' + '\\)_,\\$])|(?:%[a-fA-F0-9]{2}))*';

/**
 * LinkifyPort.java:184 RELAXED_DOMAIN_NAME (仅带协议路径使用, 允许单标签内网主机)
 * Java (?=\S) 的 \S 为 [^ \t\n\x0B\f\r] 补集, 显式写类与 Java 逐字节一致
 * (JS \S 额外排除 NBSP/U+2028 等, 需显式对齐)
 */
const RELAXED_DOMAIN_NAME: string = '(?:(?:'
  + IRI_LABEL + '(?:\\.(?=[^ \\t\\n\\u000B\\f\\r]))' + ')*'
  + '(?:' + IRI_LABEL + '(?:\\.(?=[^ \\t\\n\\u000B\\f\\r]))' + '?)'
  + '|' + IP_ADDRESS_STRING + ')';

/**
 * LinkifyPort.java:197-206 WEB_URL_WITH_PROTOCOL (不带 Java 后顾断言:
 * (?<!:\/\/) 仅属于无协议分支, 见 WEB_URL_WITHOUT_PROTOCOL_SRC 的置后 '//' 检查)
 */
const WEB_URL_WITH_PROTOCOL_SRC: string = '('
  + WORD_BOUNDARY
  + '(?:'
  + '(?:' + PROTOCOL + '(?:' + USER_INFO + ')?' + ')'
  + '(?:' + RELAXED_DOMAIN_NAME + ')?'
  + '(?:' + PORT_NUMBER + ')?'
  + ')'
  + '(?:' + PATH_AND_QUERY + ')?'
  + WORD_BOUNDARY
  + ')';

/**
 * LinkifyPort.java:186-195 WEB_URL_WITHOUT_PROTOCOL
 * Java 的 (?<!:\/\/) 后顾断言 (防 http:// 内重复匹配域名) 在 collectUrls 中以
 * 「匹配起点前两字符为 // 则丢弃」的置后检查等价实现
 */
const WEB_URL_WITHOUT_PROTOCOL_SRC: string = '('
  + WORD_BOUNDARY
  + '('
  + '(?:' + STRICT_DOMAIN_NAME + ')'
  + '(?:' + PORT_NUMBER + ')?'
  + ')'
  + '(?:' + PATH_AND_QUERY + ')?'
  + WORD_BOUNDARY
  + ')';

/**
 * MessageObject.java:7657 urlPattern (patternType=0, 消息文本路径)
 * Java 源: (^|\s)/[a-zA-Z@\d_]{1,255}|(^|\s|\()@[a-zA-Z\d_]{1,32}|(^|\s|\()#[^0-9][\w.]+(@[^0-9][\w.]+)?
 *          |(^|\s|\()\$[^0-9][\w.]+(@[^0-9][\w.]+)?|(^|\s)\$[A-Z]{3,8}([ ,.]|$)
 * Java \s = [ \t\n\x0B\f\r] 显式展开 (JS \s 含 NBSP 等, 需对齐 Java)
 */
const URL_PATTERN_SRC: string = '(^|[ \\t\\n\\u000B\\f\\r])/[a-zA-Z@\\d_]{1,255}'
  + '|(^|[ \\t\\n\\u000B\\f\\r]|\\()@[a-zA-Z\\d_]{1,32}'
  + '|(^|[ \\t\\n\\u000B\\f\\r]|\\()#[^0-9][\\w.]+(@[^0-9][\\w.]+)?'
  + '|(^|[ \\t\\n\\u000B\\f\\r]|\\()\\$[^0-9][\\w.]+(@[^0-9][\\w.]+)?'
  + '|(^|[ \\t\\n\\u000B\\f\\r])\\$[A-Z]{3,8}([ ,.]|$)';

const WEB_URL_WITH_PROTOCOL_RE: RegExp = new RegExp(WEB_URL_WITH_PROTOCOL_SRC, 'gu');
const WEB_URL_WITHOUT_PROTOCOL_RE: RegExp = new RegExp(WEB_URL_WITHOUT_PROTOCOL_SRC, 'gu');
const URL_PATTERN_RE: RegExp = new RegExp(URL_PATTERN_SRC, 'gu');

// ---------------------------------------------------------------------------
// 链接目标构造与去重 (AndroidUtilities.java)

/** makeUrl (AndroidUtilities.java:1245-1259): 前缀大小写归一, 无前缀补 http:// */
function makeUrl(matched: string): string {
  const PREFIXES: string[] = ['http://', 'https://', 'tg://', 'tonsite://'];
  for (let i = 0; i < PREFIXES.length; i++) {
    const p: string = PREFIXES[i];
    if (matched.length >= p.length && matched.substring(0, p.length).toLowerCase() === p) {
      return matched.substring(0, p.length) === p ? matched : p + matched.substring(p.length);
    }
  }
  return 'http://' + matched;
}

/** pruneOverlaps (AndroidUtilities.java:1407-1450): 按 (起点升, 终点降) 排序,
 *  重叠时删被包含者/较短者; 循环上界用实时长度 (Java 固定原长, 等价的非崩溃形式) */
function pruneOverlaps(ents: Entity[]): void {
  ents.sort((a: Entity, b: Entity): number => {
    if (a.offset < b.offset) return -1;
    if (a.offset > b.offset) return 1;
    if (a.offset + a.length < b.offset + b.length) return 1;
    if (a.offset + a.length > b.offset + b.length) return -1;
    return 0;
  });
  let i = 0;
  while (i < ents.length - 1) {
    const a: Entity = ents[i];
    const b: Entity = ents[i + 1];
    const aEnd: number = a.offset + a.length;
    const bEnd: number = b.offset + b.length;
    let remove = -1;
    if (a.offset <= b.offset && aEnd > b.offset) {
      if (bEnd <= aEnd) {
        remove = i + 1;
      } else if (a.length > b.length) {
        remove = i + 1;
      } else if (a.length < b.length) {
        remove = i;
      }
    }
    if (remove !== -1) {
      ents.splice(remove, 1);
    } else {
      i++;
    }
  }
}

/** 收集 URL 实体: 带协议 + 无协议两遍 (Java 单正则两分支, 同位置互斥故等价),
 *  前置 '@' 拒绝 (sUrlMatchFilter, AndroidUtilities.java:1292-1300),
 *  无协议分支 '//' 前缀拒绝 (Java (?<!:\/\/) 等价), 两遍合并后统一 pruneOverlaps
 *  (Android 全部 WEB_URL 匹配同列表去重) */
function collectUrls(text: string, out: Entity[]): void {
  const urls: Entity[] = [];
  let m = WEB_URL_WITH_PROTOCOL_RE.exec(text);
  while (m !== null) {
    addUrlEntity(text, urls, m[0], m.index);
    m = WEB_URL_WITH_PROTOCOL_RE.exec(text);
  }
  WEB_URL_WITH_PROTOCOL_RE.lastIndex = 0;
  let m2 = WEB_URL_WITHOUT_PROTOCOL_RE.exec(text);
  while (m2 !== null) {
    const start: number = m2.index;
    // Java (?<!:\/\/): 匹配起点前两字符为 '//' 则丢弃 (http:// 等内部不再重复匹配域名)
    if (!(start >= 2 && text.substring(start - 2, start) === '//')) {
      addUrlEntity(text, urls, m2[0], start);
    }
    m2 = WEB_URL_WITHOUT_PROTOCOL_RE.exec(text);
  }
  WEB_URL_WITHOUT_PROTOCOL_RE.lastIndex = 0;
  if (urls.length > 1) {
    pruneOverlaps(urls);
  }
  for (let i = 0; i < urls.length; i++) {
    out.push(urls[i]);
  }
}

function addUrlEntity(text: string, out: Entity[], matched: string, start: number): void {
  if (start > 0 && text.charAt(start - 1) === '@') {
    return; // sUrlMatchFilter: 前置 @ 拒绝 (邮箱 user@domain 不误链 domain)
  }
  out.push({ type: 'url', offset: start, length: matched.length, url: makeUrl(matched) });
}

/** 收集 @mention/#hashtag/$cashtag//bot_command (MessageObject.java:7639-7758 addUrlsByPattern,
 *  patternType=0 分支: 前置空白/左括号从跨度剔除, 跨度起于符号本身; 上限 100 个) */
function collectPatternEntities(text: string, out: Entity[]): void {
  let m = URL_PATTERN_RE.exec(text);
  let total = 0;
  while (m !== null && total < 100) {
    let start: number = m.index;
    const end: number = m.index + m[0].length;
    const ch: string = text.charAt(start);
    if (ch !== '@' && ch !== '#' && ch !== '/' && ch !== '$') {
      start++; // (^|\s|\() 或 (^|\s) 分支: 跳过前置空白/左括号 (MessageObject.java:7705-7718)
    }
    const sym: string = text.charAt(start);
    let type = '';
    if (sym === '/') {
      type = 'bot_command';
    } else if (sym === '@') {
      type = 'mention';
    } else if (sym === '#') {
      type = 'hashtag';
    } else if (sym === '$') {
      type = 'cashtag';
    }
    if (type.length > 0) {
      out.push({ type: type, offset: start, length: end - start, url: '' });
      total++;
    }
    m = URL_PATTERN_RE.exec(text);
  }
  URL_PATTERN_RE.lastIndex = 0;
}

/**
 * 无实体文本兜底检测 (对齐 Android 消息渲染链 addLinksSafe(WEB_URLS) + addUrlsByPattern):
 *   1. 完整 WEB_URL 正则 (LinkifyPort.java:7-215): http/https/ton/tg/tonsite 协议、可选 userinfo、
 *      IANA 顶级域名白名单/国际化域名/IPv4、可选端口、路径与查询; t.me 经白名单 'me' 命中
 *   2. @mention / #hashtag / $cashtag / /bot_command (MessageObject.java:7657)
 * 输出 offset/length 按 UTF-16 码元计 (与 TDLib textEntity 一致)。
 */
export function detectEntities(text: string): Entity[] {
  const out: Entity[] = [];
  if (text.length === 0) {
    return out;
  }
  collectUrls(text, out);
  collectPatternEntities(text, out);
  return out;
}
