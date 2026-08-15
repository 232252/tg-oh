/**
 * 文件系统工具 (R37 FIX-21: 合并 AccountManager/TDLibService 同款实现)。
 * 递归删除目录: SDK fileIo 无 recursive rm, 手动遍历删除。
 * 先删文件/子目录再删空目录; 目录不存在时静默通过 (容忍与 clearAccountData 并发清盘)。
 * 官方语义: statSync 判型 → listFileSync 遍历 → unlinkSync/rmdirSync 逐层删; rmdirSync 仅空目录 */
import { fileIo as fs } from '@kit.CoreFileKit';

/** 递归删除目录 (目录不存在时静默通过) */
export async function removeDirRecursive(dir: string): Promise<void> {
  let st: fs.Stat | undefined;
  try {
    st = fs.statSync(dir);
  } catch (e) {
    return; // 目录不存在, 无需删除
  }
  if (!st.isDirectory()) {
    fs.unlinkSync(dir);
    return;
  }
  const names = fs.listFileSync(dir);
  for (const name of names) {
    await removeDirRecursive(dir + '/' + name);
  }
  fs.rmdirSync(dir);
}
