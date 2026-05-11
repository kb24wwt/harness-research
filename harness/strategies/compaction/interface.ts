export interface MessageSnapshot {
  role: "user" | "assistant"
  parts: PartSnapshot[]
  tokens?: number
}

export interface PartSnapshot {
  type: string
  // text part
  text?: string
  // tool part
  tool?: string
  state?: {
    status: "completed" | "error" | "pending" | "running"
    output?: string
    input?: unknown
  }
}

export interface CompactionStrategy {
  name: string
  /**
   * 替换或追加到 OpenCode 的压缩 prompt。
   * 通过 experimental.session.compacting hook 的 output.prompt 字段注入。
   */
  buildCompactionPrompt(): string
  /**
   * 在消息发送给 LLM 前变换消息数组。
   * 通过 experimental.chat.messages.transform hook 注入。
   * 返回 null 表示不做变换（使用 OpenCode 原始行为）。
   */
  transformMessages?(messages: MessageSnapshot[]): MessageSnapshot[] | null
  /**
   * 触发溢出的比例阈值（0-1），覆盖 OpenCode 默认的溢出判断。
   * null 表示使用 OpenCode 默认行为（溢出时触发）。
   */
  overflowThresholdRatio?: number
}
