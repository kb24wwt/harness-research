import { appendFileSync, mkdirSync } from "fs"
import { join } from "path"

export interface TelemetryEvent {
  ts: number
  type: string
  data: unknown
}

let logPath: string | null = null

export function initTelemetry(experimentId: string, sessionId: string) {
  const dir = join(import.meta.dir, "../../results", experimentId, "runs", sessionId)
  mkdirSync(dir, { recursive: true })
  logPath = join(dir, "events.jsonl")
}

export function recordEvent(type: string, data: unknown) {
  if (!logPath) return
  const event: TelemetryEvent = { ts: Date.now(), type, data }
  appendFileSync(logPath, JSON.stringify(event) + "\n")
}

/**
 * 订阅 OpenCode Bus 事件并写入 JSONL 日志。
 * 在 plugin/index.ts 的 event hook 中调用此函数。
 */
export function handleBusEvent(type: string, properties: unknown) {
  recordEvent(type, properties)

  // 特殊处理：从 finish-step 提取 token 统计
  if (type === "session.assistant" && properties && typeof properties === "object") {
    const p = properties as Record<string, unknown>
    if (p.tokens) {
      recordEvent("tokens.snapshot", {
        sessionID: p.sessionID,
        messageID: p.messageID,
        tokens: p.tokens,
      })
    }
  }
}
