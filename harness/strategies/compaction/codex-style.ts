import type { CompactionStrategy, MessageSnapshot } from "./interface.ts"

/**
 * 策略B：Codex CLI 风格
 *
 * 关键差异：
 *   - 触发阈值：~83.5% 上下文窗口
 *   - 工具输出截断：超过 256行/10KiB → Head(前128行) + Tail(后128行)
 *   - 摘要格式：HANDOFF 风格（为接续任务的另一个 LLM 生成交接摘要）
 *
 * 源码参考（Web调研，无本地源码）：
 *   openai/codex: codex-cli/src/utils/conversation-history.ts（推测路径）
 *   GitHub Issue: https://github.com/openai/codex/issues/6426
 */

const MAX_LINES = 256
const HEAD_LINES = 128
const TAIL_LINES = 128
const MAX_BYTES = 10 * 1024 // 10 KiB

function truncateToolOutput(output: string): string {
  const bytes = new TextEncoder().encode(output).length
  const lines = output.split("\n")

  if (lines.length <= MAX_LINES && bytes <= MAX_BYTES) return output

  const head = lines.slice(0, HEAD_LINES)
  const tail = lines.slice(-TAIL_LINES)
  const omitted = lines.length - HEAD_LINES - TAIL_LINES
  const omittedMsg = omitted > 0 ? `\n... (${omitted} lines omitted by codex-style truncation) ...\n` : "\n"
  return head.join("\n") + omittedMsg + tail.join("\n")
}

export const CodexStyleStrategy: CompactionStrategy = {
  name: "codex-style",

  buildCompactionPrompt(): string {
    return `You are performing a CONTEXT CHECKPOINT COMPACTION.

CRITICAL: Respond with TEXT ONLY. Do NOT call any tools.

Create a handoff summary for another LLM that will resume this task. The summary must enable seamless continuation without any context loss.

Include the following sections:

## State
[Current state of the task: what has been completed, what is in progress]

## Next Steps
[Specific, actionable next steps to take, in priority order]

## Key Learnings
[Important discoveries, constraints, and technical decisions made during this session]

## Files Modified
[List of files examined or modified, with brief description of changes]

## Technical Decisions
[Architectural or implementation decisions and the reasoning behind them. Do not discard entries from previous compactions if any.]

Wrap the entire summary in <summary></summary> tags.`
  },

  // Head+Tail 截断通过压缩 prompt 体现，不在每次 LLM 调用时直接改写消息体
  // 原因：transformMessages 在每次 LLM 调用前触发，修改 ToolPart 的 state 字段
  // 可能引发 toModelMessagesEffect 对 state.time 等字段的读取错误（500）
}
