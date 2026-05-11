import type { CompactionStrategy, MessageSnapshot } from "./interface.ts"

/**
 * 策略A：OpenCode 原生（基线）
 *
 * 直接透传，不修改任何 hook 输出。
 * OpenCode 的原始行为：
 *   1. prune()：从末尾向后遍历，累计 token > 40k 的工具输出标记 compacted（仅 >20k 时持久化）
 *   2. compaction()：溢出后触发，以 compaction.txt 的7条规则生成自由文本摘要
 * 触发时机：token 完全溢出（~100% 上下文窗口）
 *
 * 源码参考：
 *   D:\opencode\packages\opencode\src\session\compaction.ts:32-33,90-136,181-216
 *   D:\opencode\packages\opencode\src\agent\prompt\compaction.txt
 */
export const OpenCodeNativeStrategy: CompactionStrategy = {
  name: "opencode-native",

  buildCompactionPrompt() {
    // 返回空字符串让 plugin hook 不设置 prompt，OpenCode 使用默认的 compaction.txt
    return ""
  },

  transformMessages(_messages: MessageSnapshot[]) {
    // null = 不做变换，OpenCode 原始 prune 逻辑生效
    return null
  },
}
