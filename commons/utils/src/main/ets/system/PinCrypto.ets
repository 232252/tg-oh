import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { Logger } from '@tgoh/core';

const L: Logger = Logger.module('PinCrypto');

/** PIN 校验结果 */
export interface PinVerifyResult {
  ok: boolean;
  /** 命中的是旧格式哈希 (3 段 pbkdf2 或无盐 SHA-256; 校验成功后应升级存储为新格式) */
  legacy: boolean;
}

/**
 * PIN 哈希安全加固模块
 * 旧方案为无盐 SHA-256 (4 位数字仅 1 万组合, 离线可秒破);
 * 新方案 PBKDF2-HMAC-SHA256 (随机 16 字节盐 + 600000 迭代, OWASP 2023+ 建议 ≥600K),
 * 存储格式 'pbkdf2$<iterations>$<saltB64>$<hashB64>'。
 * 兼容存量: 旧 3 段格式 'pbkdf2$<saltB64>$<hashB64>' (10000 迭代, R53 前无迭代数字段)
 * 与无盐 SHA-256 均可校验, 解锁成功后由调用方按 res.legacy 升级为新格式。
 */
export class PinCrypto {
  private static readonly ITERATIONS: number = 600000; // OWASP 2023+ 建议 PBKDF2-HMAC-SHA256 ≥600K (R53 P2)
  private static readonly LEGACY_ITERATIONS: number = 10000; // 旧 3 段格式 (R53 前无迭代数字段) 的迭代数
  private static readonly ITER_MIN: number = 10000; // 解析格式中迭代数下限
  private static readonly ITER_MAX: number = 2000000; // 上限 (防资产库值被篡改时超长迭代卡死解锁)
  private static readonly PREFIX: string = 'pbkdf2$';

  /** 生成新格式存储哈希 (随机盐) */
  static async makeStoredHash(pin: string): Promise<string> {
    try {
      const rand = cryptoFramework.createRandom();
      const saltBlob = await rand.generateRandom(16);
      const saltB64 = new util.Base64Helper().encodeToStringSync(saltBlob.data);
      const hashB64 = await PinCrypto.derive(pin, saltBlob.data, PinCrypto.ITERATIONS);
      return PinCrypto.PREFIX + PinCrypto.ITERATIONS + '$' + saltB64 + '$' + hashB64;
    } catch (e) {
      // 加密框架异常 → 退回旧算法 (可用性优先), 记录告警 (存量格式安全降级)
      L.warn('PinCrypto PBKDF2 不可用, 降级无盐 SHA-256: %{public}s', JSON.stringify(e)); // 日志串: 工具豁免, 不资源化 (R25 归类)
      return PinCrypto.legacySha256(pin);
    }
  }

  /** 校验 PIN (自动识别新旧格式) */
  static async verify(pin: string, stored: string): Promise<PinVerifyResult> {
    if (stored.length === 0) {
      return { ok: false, legacy: false };
    }
    if (stored.startsWith(PinCrypto.PREFIX)) {
      const parts = stored.split('$');
      // 3 段 = 旧格式 (10000 迭代, R53 前无迭代数字段); 4 段 = 新格式 (首字段为迭代数)
      let iterations: number = PinCrypto.LEGACY_ITERATIONS;
      let legacy: boolean = true; // 旧 3 段格式 → 解锁成功后由调用方升级链重哈希为高迭代
      if (parts.length === 4) {
        iterations = parseInt(parts[1], 10);
        if (isNaN(iterations) || iterations < PinCrypto.ITER_MIN || iterations > PinCrypto.ITER_MAX) {
          return { ok: false, legacy: false };
        }
        legacy = false;
      } else if (parts.length !== 3) {
        return { ok: false, legacy: false };
      }
      try {
        const salt = new util.Base64Helper().decodeSync(parts[parts.length - 2]);
        const hashB64 = await PinCrypto.derive(pin, salt, iterations);
        return { ok: PinCrypto.constantTimeEquals(hashB64, parts[parts.length - 1]), legacy: legacy };
      } catch (e) {
        return { ok: false, legacy: false };
      }
    }
    // 旧格式: SHA-256 无盐
    const legacy = await PinCrypto.legacySha256(pin);
    return { ok: PinCrypto.constantTimeEquals(legacy, stored), legacy: true };
  }

  /** PBKDF2-HMAC-SHA256 派生 (cryptoFramework.createKdf, API 11+; iterations 正整数无上限, js-apis-cryptoFramework.md:760) */
  private static async derive(pin: string, salt: Uint8Array, iterations: number): Promise<string> {
    const spec: cryptoFramework.PBKDF2Spec = {
      algName: 'PBKDF2',
      password: pin,
      salt: salt,
      iterations: iterations,
      keySize: 32,
    };
    const kdf = cryptoFramework.createKdf('PBKDF2|SHA256');
    const secret = await kdf.generateSecret(spec);
    return new util.Base64Helper().encodeToStringSync(secret.data);
  }

  /** 恒定时间字符串比较 (逐字节 XOR 累计; 防时序侧信道泄露哈希, R53 P3) */
  private static constantTimeEquals(a: string, b: string): boolean {
    if (a.length !== b.length) {
      return false; // 长度差提前退出仅泄露长度, 与逐字节比较同等可接受
    }
    let diff: number = 0;
    for (let i = 0; i < a.length; i++) {
      diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
    }
    return diff === 0;
  }

  /** 旧算法 (兼容存量哈希): SHA-256 无盐 */
  static async legacySha256(pin: string): Promise<string> {
    try {
      const md = cryptoFramework.createMd('SHA256');
      // 鸿蒙特有单参签名 encodeInto(input): Uint8Array (API 9+, js-apis-util.md:1495);
      // 与标准 Web encodeInto(input, dest) 语义迥异 — 双参标准版在鸿蒙 API 9 起弃用
      // (js-apis-util.md:1580-1582, 替代为 encodeIntoUint8Array), 勿按 Web 习惯改回双参
      const bytes: Uint8Array = new util.TextEncoder().encodeInto(pin);
      md.updateSync({ data: bytes });
      const result = await md.digest();
      return new util.Base64Helper().encodeToStringSync(result.data);
    } catch (e) {
      // 极端兜底 (与旧 fallbackHash 一致, 保证存量用户可解锁)
      let h: number = 0;
      for (let i = 0; i < pin.length; i++) {
        h = (h * 31 + pin.charCodeAt(i)) & 0xFFFFFFFF;
      }
      return String(h);
    }
  }
}
