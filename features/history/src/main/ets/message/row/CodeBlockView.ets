// R64-2a: 自 pc/history/CodeBlockView.ets 迁入 (纯移动)
/**
 * ============================================================================
 * CodeBlockView — 代码块语法高亮组件 (T2-2 第二阶段, R55 fix-14)
 * ----------------------------------------------------------------------------
 * 背景: MessageTextBuilder 中 code/pre 段目前仅等宽字体 + 次级色, 无语法着色;
 * 本组件为第二阶段独立组件 — 输入 code 原文 + language, 输出带轻量语法高亮的
 * 代码块 (容器底色/圆角/语言标签/等宽文本/垂直滚动一体), 后续轮由
 * MessageTextBuilder 的 pre 块集成 (契约: @Param code + @Param language)。
 *
 * 实现策略:
 *   - 自研单遍扫描分词器 (无第三方依赖): 识别 关键词/字符串/注释/数字 四类 token,
 *     其余归普通文本; 复杂度 O(n), 超长代码 (万行级) 首帧一次分词, 后续零开销
 *   - 支持语言: arkts / ts / js / json / cpp / java / python (含常见别名);
 *     未知语言降级为纯等宽 (仍识别字符串/注释/数字, 保证结构可读)
 *   - 深/浅色双轨: 全部走 pc_* 主题资源 (随系统暗色模式自动切换),
 *     高亮色复用现有语义色: 关键词→accent 蓝 / 字符串→online 绿 /
 *     注释→text_hint 灰 / 数字→red 红 (资源受限不新增颜色, 深浅色均可读)
 *
 * 契约 (后续集成方遵守):
 *   CodeBlockView({ code: string, language: string })
 *   组件自带容器样式与滚动, 集成方直接嵌入消息流; @Param 变化自动重分词
 *   (@Monitor 监听, 初始化由 aboutToAppear 兜底 — 与 CountrySelectPanel 同范式)。
 *
 * 已知简化 (轻量定位, 与 tdesktop 完整高亮有差距):
 *   - 反引号模板字符串内 ${} 插值不做嵌套高亮; 无括号配对/函数名/类型名着色
 *   - cpp 预处理器指令 (#include 等) 不单独着色; # 行注释仅 python 生效
 *     (cpp 的 # 为预处理标记, 误当注释会吞掉整行)
 *   - 关键词表为核心子集 (每语言 30~90 词), 不追求全量语言规范
 * ============================================================================
 */

/** 代码块容器圆角 (vp, 对照消息气泡 12 略小, 与输入框底同源) */
const CODE_BLOCK_RADIUS: number = 8;
/** 代码块最大显示高度 (vp, 超长代码垂直滚动, 防超长代码块撑爆消息流) */
const CODE_BLOCK_MAX_HEIGHT: number = 360;
/** 代码字号 (vp, tdesktop pre 块 13px 对齐) */
const CODE_FONT_SIZE: number = 13;
/** 代码行高 (vp, 等宽字体下 1.5 倍行距可读性) */
const CODE_LINE_HEIGHT: number = 20;
/** 语言标签字号 (vp) */
const CODE_LABEL_FONT_SIZE: number = 11;

/** 高亮 token 类别 (Span 着色分类; 名称避开内置保留字) */
enum CodeTokenKind {
  /** 普通文本 (默认正文色) */
  Plain = 0,
  /** 语言关键词 (accent 蓝) */
  Keyword = 1,
  /** 字符串字面量 (online 绿) */
  Str = 2,
  /** 注释 (text_hint 灰) */
  Comment = 3,
  /** 数字字面量 (red 红) */
  Number = 4
}

/** 高亮 token: 一段同色文本 (分词结果的最小单元) */
class CodeToken {
  /** 原始文本 (含引号/注释标记符) */
  text: string;
  /** 着色类别 */
  kind: CodeTokenKind;

  constructor(text: string, kind: CodeTokenKind) {
    this.text = text;
    this.kind = kind;
  }
}

/** TypeScript / ArkTS 关键词表 (arkts 为 ts 严格子集, 关键词集一致; 含类型名/字面量) */
const TS_KEYWORDS: string[] = [
  'abstract', 'any', 'as', 'async', 'await', 'break', 'case', 'catch', 'class',
  'const', 'constructor', 'continue', 'debugger', 'declare', 'default', 'delete',
  'do', 'else', 'enum', 'export', 'extends', 'false', 'finally', 'for', 'from',
  'function', 'get', 'if', 'implements', 'import', 'in', 'infer', 'instanceof',
  'interface', 'is', 'keyof', 'let', 'module', 'namespace', 'never', 'new',
  'null', 'number', 'object', 'of', 'override', 'private', 'protected', 'public',
  'readonly', 'return', 'set', 'static', 'string', 'super', 'switch', 'symbol',
  'this', 'throw', 'true', 'try', 'type', 'typeof', 'undefined', 'unique',
  'unknown', 'var', 'void', 'while', 'with', 'yield'
];

/** JavaScript 关键词表 (ts 子集, 独立列出避免 interface/type 等误着色) */
const JS_KEYWORDS: string[] = [
  'async', 'await', 'break', 'case', 'catch', 'class', 'const', 'continue',
  'debugger', 'default', 'delete', 'do', 'else', 'export', 'extends', 'false',
  'finally', 'for', 'function', 'if', 'import', 'in', 'instanceof', 'let',
  'new', 'null', 'of', 'return', 'static', 'super', 'switch', 'this', 'throw',
  'true', 'try', 'typeof', 'undefined', 'var', 'void', 'while', 'with', 'yield'
];

/** C++ 关键词表 (核心子集, 含类型/控制流/修饰符) */
const CPP_KEYWORDS: string[] = [
  'alignas', 'alignof', 'asm', 'auto', 'bool', 'break', 'case', 'catch', 'char',
  'class', 'const', 'consteval', 'constexpr', 'constinit', 'const_cast',
  'continue', 'decltype', 'default', 'delete', 'do', 'double', 'dynamic_cast',
  'else', 'enum', 'explicit', 'export', 'extern', 'false', 'float', 'for',
  'friend', 'goto', 'if', 'inline', 'int', 'long', 'mutable', 'namespace',
  'new', 'noexcept', 'nullptr', 'operator', 'private', 'protected', 'public',
  'register', 'reinterpret_cast', 'requires', 'return', 'short', 'signed',
  'sizeof', 'static', 'static_assert', 'static_cast', 'struct', 'switch',
  'template', 'this', 'thread_local', 'throw', 'true', 'try', 'typedef',
  'typeid', 'typename', 'union', 'unsigned', 'using', 'virtual', 'void',
  'volatile', 'wchar_t', 'while'
];

/** Java 关键词表 (核心子集) */
const JAVA_KEYWORDS: string[] = [
  'abstract', 'assert', 'boolean', 'break', 'byte', 'case', 'catch', 'char',
  'class', 'const', 'continue', 'default', 'do', 'double', 'else', 'enum',
  'extends', 'final', 'finally', 'float', 'for', 'goto', 'if', 'implements',
  'import', 'instanceof', 'int', 'interface', 'long', 'native', 'new', 'null',
  'package', 'private', 'protected', 'public', 'return', 'short', 'static',
  'strictfp', 'super', 'switch', 'synchronized', 'this', 'throw', 'throws',
  'transient', 'true', 'try', 'void', 'volatile', 'while'
];

/** Python 关键词表 (核心子集; 首字母大写字面量按规范原样收录) */
const PY_KEYWORDS: string[] = [
  'False', 'None', 'True', 'and', 'as', 'assert', 'async', 'await', 'break',
  'class', 'continue', 'def', 'del', 'elif', 'else', 'except', 'finally',
  'for', 'from', 'global', 'if', 'import', 'in', 'is', 'lambda', 'nonlocal',
  'not', 'or', 'pass', 'raise', 'return', 'try', 'while', 'with', 'yield'
];

/** JSON 字面量 (无关键词, 仅 true/false/null 着色) */
const JSON_LITERALS: string[] = ['true', 'false', 'null'];

/** 语言 → 关键词表 (常见别名归一; 未知语言返回空表 → 纯等宽降级) */
const LANG_KEYWORDS: Record<string, string[]> = {
  'arkts': TS_KEYWORDS,
  'ts': TS_KEYWORDS,
  'typescript': TS_KEYWORDS,
  'js': JS_KEYWORDS,
  'javascript': JS_KEYWORDS,
  'json': JSON_LITERALS,
  'cpp': CPP_KEYWORDS,
  'c++': CPP_KEYWORDS,
  'java': JAVA_KEYWORDS,
  'python': PY_KEYWORDS,
  'py': PY_KEYWORDS
};

/** 语言 → 标签显示名 (tdesktop 同款: 别名归一为规范名; 未收录语言显示原文) */
const LANG_LABELS: Record<string, string> = {
  'arkts': 'ArkTS',
  'ts': 'TypeScript',
  'typescript': 'TypeScript',
  'js': 'JavaScript',
  'javascript': 'JavaScript',
  'json': 'JSON',
  'cpp': 'C++',
  'c++': 'C++',
  'java': 'Java',
  'python': 'Python',
  'py': 'Python'
};

/** 单词字符判定 (ASCII 字母/数字/下划线; 非 ASCII 一律视为普通字符不断词) */
function isWordChar(c: string): boolean {
  const cc: number = c.charCodeAt(0);
  return (cc >= 48 && cc <= 57) || (cc >= 65 && cc <= 90) || (cc >= 97 && cc <= 122) || cc === 95;
}

/** 十进制数字判定 */
function isDigit(c: string): boolean {
  const cc: number = c.charCodeAt(0);
  return cc >= 48 && cc <= 57;
}

/**
 * 轻量单遍扫描分词器: 文本 → token 流
 * - 识别: 行注释 (// 与 hashComment 时的 #) / 块注释 (斜杠星号闭合对) /
 *   字符串 (' " `) / 数字 (含 0x 十六进制与小数) / 标识符 (查关键词表) / 其余普通文本
 * - 字符串内转义 (\) 跳过下一字符; 未闭合字符串/注释吞到行尾或文末 (容错不崩)
 * - 关键词查表用 indexOf 线性匹配 (表 ≤90 词, 扫描次数有限, 性能可接受)
 */
function tokenizeCode(code: string, keywords: string[], hashComment: boolean): CodeToken[] {
  const out: CodeToken[] = [];
  const n: number = code.length;
  let plain: string = '';
  let i: number = 0;

  // 普通文本累积段落表 (遇特殊 token 先落盘再切状态)
  const flushPlain = (): void => {
    if (plain.length > 0) {
      out.push(new CodeToken(plain, CodeTokenKind.Plain));
      plain = '';
    }
  };

  while (i < n) {
    const ch: string = code.charAt(i);
    const next: string = i + 1 < n ? code.charAt(i + 1) : '';

    // 行注释: // (全语言) 或 # (仅 python — cpp 的 # 为预处理指令不吞)
    if ((ch === '/' && next === '/') || (ch === '#' && hashComment)) {
      flushPlain();
      let j: number = i;
      while (j < n && code.charAt(j) !== '\n') {
        j++;
      }
      out.push(new CodeToken(code.substring(i, j), CodeTokenKind.Comment));
      i = j;
      continue;
    }
    // 块注释: /* ... */ (未闭合吞到文末)
    if (ch === '/' && next === '*') {
      flushPlain();
      const end: number = code.indexOf('*/', i + 2);
      if (end < 0) {
        out.push(new CodeToken(code.substring(i), CodeTokenKind.Comment));
        break;
      }
      out.push(new CodeToken(code.substring(i, end + 2), CodeTokenKind.Comment));
      i = end + 2;
      continue;
    }
    // 字符串: ' " ` (转义跳过; 未闭合吞到行尾)
    if (ch === '\'' || ch === '"' || ch === '`') {
      flushPlain();
      let j: number = i + 1;
      while (j < n) {
        const c: string = code.charAt(j);
        if (c === '\\') {
          j += 2;
          continue;
        }
        if (c === ch) {
          j++;
          break;
        }
        j++;
      }
      out.push(new CodeToken(code.substring(i, j), CodeTokenKind.Str));
      i = j;
      continue;
    }
    // 数字: 十进制 / 小数 (点后须跟数字, 防方法调用 a.b 误判) / 0x 十六进制
    if (isDigit(ch)) {
      flushPlain();
      let j: number = i;
      if (ch === '0' && (next === 'x' || next === 'X')) {
        j = i + 2;
        while (j < n && isWordChar(code.charAt(j))) {
          j++;
        }
      } else {
        while (j < n && isDigit(code.charAt(j))) {
          j++;
        }
        if (j < n && code.charAt(j) === '.' && j + 1 < n && isDigit(code.charAt(j + 1))) {
          j++;
          while (j < n && isDigit(code.charAt(j))) {
            j++;
          }
        }
      }
      out.push(new CodeToken(code.substring(i, j), CodeTokenKind.Number));
      i = j;
      continue;
    }
    // 标识符: 连续单词字符 → 查关键词表
    if (isWordChar(ch)) {
      let j: number = i;
      while (j < n && isWordChar(code.charAt(j))) {
        j++;
      }
      const word: string = code.substring(i, j);
      out.push(new CodeToken(word, keywords.indexOf(word) >= 0 ? CodeTokenKind.Keyword : CodeTokenKind.Plain));
      i = j;
      continue;
    }
    // 其余字符 (空白/运算符/标点): 累积普通段
    plain += ch;
    i++;
  }
  flushPlain();
  return out;
}

/**
 * 代码块语法高亮组件 (T2-2 第二阶段, 独立可复用)
 * - @Param code/language 变化自动重分词 (@Monitor 监听; 初始化由 aboutToAppear 兜底)
 * - 渲染: 圆角容器 (pc_input_bg 底) + 语言标签 (左上角小字) + 等宽 Span 流
 *   (逐 token 着色) + 超长垂直滚动 + 文本可选可复制
 */
@ComponentV2
export struct CodeBlockView {
  /** 代码原文 (TDLib messageText pre/code 实体 text; 变化自动重分词) */
  @Param code: string = '';
  /** 语言标识 (arkts/ts/js/json/cpp/java/python 及常见别名; 未知语言降级纯等宽) */
  @Param language: string = '';

  /** 分词结果 (highlight 整体替换后驱动 Span 流刷新) */
  @Local tokens: CodeToken[] = [];
  /** 语言标签文本 (规范名; 未知语言显示原文; 空 language 不显示标签) */
  @Local labelText: string = '';
  /** 是否按 # 行注释分词 (仅 python; 由 highlight 计算, 非 UI 状态) */
  private hashComment: boolean = false;

  aboutToAppear(): void {
    // 初始同步 (@Monitor 不触发于初始化 — 与 CountrySelectPanel 同范式)
    this.highlight();
  }

  /** @Param code 变化 → 重分词 */
  @Monitor('code')
  onCodeChanged(): void {
    this.highlight();
  }

  /** @Param language 变化 → 重分词 (关键词表/标签/# 注释开关随语言切换) */
  @Monitor('language')
  onLanguageChanged(): void {
    this.highlight();
  }

  /** 重算 token 流 + 语言标签 + # 注释开关 (语言别名归一后查表) */
  private highlight(): void {
    const lang: string = this.language.trim().toLowerCase();
    this.hashComment = lang === 'python' || lang === 'py';
    // Record 索引 + ?? 兜底: 与 NotificationsPanel.ets:1971 exceptionTitles[key] ?? [] 同写法
    this.tokens = tokenizeCode(this.code, LANG_KEYWORDS[lang] ?? [], this.hashComment);
    const label: string = LANG_LABELS[lang] ?? '';
    this.labelText = label.length > 0 ? label : this.language;
  }

  /**
   * token 类别 → 主题色 (深/浅色资源自动切换)
   * 高亮色复用现有语义色 (工程资源受限不新增颜色):
   * 关键词→accent 蓝 / 字符串→online 绿 / 注释→text_hint 灰 / 数字→red 红
   */
  private kindColor(kind: CodeTokenKind): ResourceColor {
    switch (kind) {
      case CodeTokenKind.Keyword:
        return $r('app.color.pc_accent');
      case CodeTokenKind.Str:
        return $r('app.color.pc_online');
      case CodeTokenKind.Comment:
        return $r('app.color.pc_text_hint');
      case CodeTokenKind.Number:
        return $r('app.color.pc_red');
      default:
        return $r('app.color.pc_text');
    }
  }

  build() {
    Column() {
      // 语言标签: 左上角小字 (tdesktop pre 块同款; 空 language 不显示)
      if (this.labelText.length > 0) {
        Text(this.labelText)
          .fontSize(CODE_LABEL_FONT_SIZE)
          .fontColor($r('app.color.pc_text_hint'))
          .margin({ bottom: 4 })
      }
      // 代码区: 超长垂直滚动 + 等宽字体 + 文本可选可复制 (消息内代码选择是刚需)
      Scroll() {
        Text() {
          ForEach(this.tokens, (tok: CodeToken, idx: number) => {
            Span(tok.text)
              .fontColor(this.kindColor(tok.kind))
          }, (tok: CodeToken, idx: number) => idx + '_' + tok.kind)
        }
        .fontSize(CODE_FONT_SIZE)
        .lineHeight(CODE_LINE_HEIGHT)
        .fontFamily('HarmonyOS Sans Mono')
        .width('100%')
        // 文本选择复制 (与 MessageTextBuilder 正文同链路: 选择 + 复制 + 选区事件)
        .textSelectable(TextSelectableMode.SELECTABLE_FOCUSABLE)
        .copyOption(CopyOptions.LocalDevice)
      }
      .scrollBar(BarState.Auto)
      // 通用属性 maxHeight 经 constraintSize 表达 (Scroll 无 maxHeight 属性, ArkTS 编译约束)
      .constraintSize({ maxHeight: CODE_BLOCK_MAX_HEIGHT })
      .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(10)
    // 容器底: pc_input_bg (浅 #F0F2F5 / 深 #23272E) 与消息气泡底色可区分
    .backgroundColor($r('app.color.pc_input_bg'))
    .borderRadius(CODE_BLOCK_RADIUS)
  }
}
