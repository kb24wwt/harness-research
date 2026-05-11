import { OpenCodeNativeStrategy } from "../strategies/compaction/opencode-native.ts"
import { ClaudeCodeStyleStrategy } from "../strategies/compaction/claude-code-style.ts"
import { GeminiStyleStrategy } from "../strategies/compaction/gemini-style.ts"
import { CodexStyleStrategy } from "../strategies/compaction/codex-style.ts"
import type { CompactionStrategy, MessageSnapshot } from "../strategies/compaction/interface.ts"
import { recordEvent } from "./telemetry.ts"

const STRATEGIES: Record<string, CompactionStrategy> = {
  "opencode-native": OpenCodeNativeStrategy,
  "claude-code-style": ClaudeCodeStyleStrategy,
  "gemini-style": GeminiStyleStrategy,
  "codex-style": CodexStyleStrategy,
}

function getStrategy(): CompactionStrategy {
  const name = (process.env.HARNESS_COMPACTION_STRATEGY ?? "opencode-native").trim()
  const strategy = STRATEGIES[name]
  if (!strategy) {
    console.warn(`[harness] Unknown compaction strategy "${name}", falling back to opencode-native`)
    return OpenCodeNativeStrategy
  }
  return strategy
}

/**
 * 处理 experimental.session.compacting hook。
 * 根据 HARNESS_COMPACTION_STRATEGY 环境变量选择策略，替换压缩 prompt。
 */
export function handleCompactingHook(
  _input: { sessionID: string },
  output: { context: string[]; prompt?: string },
): void {
  const strategy = getStrategy()
  const prompt = strategy.buildCompactionPrompt()

  recordEvent("compaction.hook.triggered", {
    strategy: strategy.name,
    hasCustomPrompt: prompt.length > 0,
  })

  if (prompt.length > 0) {
    output.prompt = prompt
  }
  // 如果 prompt 为空（opencode-native），不设置 output.prompt，使用 OpenCode 默认行为
}

/**
 * 处理 experimental.chat.messages.transform hook。
 * 根据策略的 transformMessages 方法变换消息数组。
 */
export function handleMessagesTransformHook(
  _input: Record<string, never>,
  output: { messages: { info: unknown; parts: unknown[] }[] },
): void {
  const strategy = getStrategy()
  if (!strategy.transformMessages) return

  // 将 OpenCode 内部消息格式转换为 MessageSnapshot（仅用于读取）
  const snapshots: MessageSnapshot[] = output.messages.map((m) => {
    const info = m.info as { role?: string }
    return {
      role: (info.role === "user" || info.role === "assistant" ? info.role : "user") as "user" | "assistant",
      parts: m.parts.map((p) => {
        const part = p as Record<string, unknown>
        return {
          type: String(part.type ?? ""),
          text: typeof part.text === "string" ? part.text : undefined,
          tool: typeof part.tool === "string" ? part.tool : undefined,
          state: part.state as MessageSnapshot["parts"][0]["state"],
        }
      }),
    }
  })

  const transformed = strategy.transformMessages(snapshots)
  if (transformed === null) return

  let truncations = 0

  // 关键：只做外科式原地修改，不替换整个 parts 数组
  // 这样可以保留 OpenCode 内部 Part 的所有字段（toolCallId 等），避免 LLM API 请求格式损坏
  for (let i = 0; i < output.messages.length; i++) {
    const snap = transformed[i]
    if (!snap) {
      // gemini-style 的 30% 过滤：清空 parts（标记为已裁剪）
      output.messages[i].parts = []
      continue
    }
    // 对每个 part，只更新 state.output（如被截断）
    for (let j = 0; j < output.messages[i].parts.length && j < snap.parts.length; j++) {
      const origPart = output.messages[i].parts[j] as Record<string, unknown>
      const snapPart = snap.parts[j]
      // 只有 tool part 且 state.output 被策略修改时才更新
      if (
        snapPart.type === "tool" &&
        snapPart.state?.output !== undefined &&
        (origPart.state as Record<string, unknown> | undefined)?.output !== snapPart.state.output
      ) {
        const origState = origPart.state as Record<string, unknown>
        origPart.state = { ...origState, output: snapPart.state.output }
        truncations++
      }
    }
  }

  if (truncations > 0) {
    recordEvent("messages.transform", {
      strategy: strategy.name,
      truncations,
      messageCount: output.messages.length,
    })
  }
}
