import type { CompactionStrategy, MessageSnapshot } from "./interface.ts"

/**
 * 策略C：Gemini CLI 风格
 *
 * 关键差异：
 *   - 触发阈值：20%（最激进，早压缩保质量）
 *   - 摘要格式：XML 结构化状态快照（5字段）
 *   - transformMessages：保留最近 30% token 量的消息，其余交给 LLM 压缩
 *
 * 源码参考（Web调研，无本地源码）：
 *   google-gemini/gemini-cli: packages/core/src/core/chatCompressionService.ts
 *   触发阈值 PR：https://github.com/google-gemini/gemini-cli/pull/2898
 */

const TAIL_RATIO = 0.3 // 保留最近 30% 的消息不压缩

function estimateTokens(text: string): number {
  return Math.ceil(text.length / 4)
}

function messageTokens(msg: MessageSnapshot): number {
  let total = 0
  for (const part of msg.parts) {
    if (part.text) total += estimateTokens(part.text)
    if (part.state?.output) total += estimateTokens(String(part.state.output))
    if (part.state?.input) total += estimateTokens(JSON.stringify(part.state.input))
  }
  return total || 50 // 最小50 token
}

export const GeminiStyleStrategy: CompactionStrategy = {
  name: "gemini-style",

  buildCompactionPrompt(): string {
    return `You are acting as a state manager. Your task is to distill the conversation history into a structured XML snapshot that preserves all critical information for continuing the work.

CRITICAL: Output ONLY the XML snapshot below. Do NOT call any tools. Do NOT include any other text outside the XML tags.

<state_snapshot>
  <overall_goal>
    [The user's fundamental goal and all explicit requests made throughout the conversation]
  </overall_goal>
  <key_knowledge>
    [Critical technical findings, decisions, constraints, and information discovered during the conversation.
     Include: file paths examined, vulnerabilities found, tools run, test results, error messages and resolutions.]
  </key_knowledge>
  <file_system_state>
    [Current state of relevant files: which files were read, modified, created.
     Include file paths and brief description of their current state or content.]
  </file_system_state>
  <recent_actions>
    [The last 5-10 significant actions taken, in chronological order.
     Include tool calls, findings, and their results.]
  </recent_actions>
  <current_plan>
    [The immediate next steps to take, directly aligned with the most recent user request.
     Be specific about what needs to be done next.]
  </current_plan>
</state_snapshot>`
  },

  transformMessages(messages: MessageSnapshot[]): MessageSnapshot[] {
    if (messages.length === 0) return messages

    // 计算总 token
    const tokenCounts = messages.map(messageTokens)
    const total = tokenCounts.reduce((a, b) => a + b, 0)
    const tailBudget = Math.floor(total * TAIL_RATIO)

    // 从末尾收集消息直到 tailBudget 耗尽
    let accumulated = 0
    let splitIndex = messages.length
    for (let i = messages.length - 1; i >= 0; i--) {
      accumulated += tokenCounts[i]
      if (accumulated >= tailBudget) {
        splitIndex = i
        break
      }
    }

    // splitIndex 之前的消息（旧的）全部移除，由 LLM 摘要替代
    // splitIndex 之后的消息（最近 30%）保留
    return messages.slice(splitIndex)
  },

  // 20% 触发阈值（比 OpenCode 默认溢出触发激进得多）
  // 注意：此字段需要在 compaction-hook.ts 中通过 overflow 相关配置实现
  overflowThresholdRatio: 0.2,
}
