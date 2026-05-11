import { appendFileSync } from "fs"
import { handleBusEvent } from "./telemetry.ts"
import { handleCompactingHook, handleMessagesTransformHook } from "./compaction-hook.ts"

const strategy = process.env.HARNESS_COMPACTION_STRATEGY ?? "opencode-native"

function pluginLog(msg: string) {
  const line = `${new Date().toISOString()} ${msg}\n`
  try {
    appendFileSync("D:/harness_research/plugin-debug.log", line)
  } catch {
    // ignore
  }
}

pluginLog(`plugin module evaluated, strategy=${strategy}`)

/**
 * OpenCode 插件入口。
 *
 * 正确格式：export default async function(input) -> Promise<Hooks>
 * 参考：D:\opencode\packages\opencode\src\plugin\codex.ts:359
 *
 * 在目标项目的 .opencode/opencode.jsonc 中引用：
 *   { "plugin": ["file://D:/harness_research/harness/plugin/index.ts"] }
 */
export default async function HarnessPlugin(_input: unknown): Promise<Record<string, unknown>> {
  pluginLog(`plugin function called, strategy=${strategy}`)

  return {
    event(type: string, properties: unknown) {
      try {
        handleBusEvent(type, properties)
      } catch (err) {
        pluginLog(`event hook error (type=${type}): ${err}`)
      }
    },

    async "experimental.session.compacting"(
      input: { sessionID: string },
      output: { context: string[]; prompt?: string },
    ): Promise<void> {
      try {
        handleCompactingHook(input, output)
        pluginLog(`compacting hook OK, prompt set=${!!output.prompt}`)
      } catch (err) {
        pluginLog(`compacting hook error: ${err}`)
      }
    },

    async "experimental.chat.messages.transform"(
      input: Record<string, never>,
      output: { messages: { info: unknown; parts: unknown[] }[] },
    ): Promise<void> {
      try {
        handleMessagesTransformHook(input, output)
      } catch (err) {
        pluginLog(`messages.transform hook error: ${err}, count=${output.messages?.length}`)
      }
    },
  }
}
