/**
 * 评估运行主入口。
 *
 * 用法：
 *   HARNESS_COMPACTION_STRATEGY=gemini-style bun evaluator/runner.ts
 *   或直接修改 harness.config.jsonc 后运行：bun run run-experiment
 *
 * 前置条件：
 *   1. opencode-local 已在目标项目目录启动（监听 localhost:4096）
 *   2. 目标项目的 .opencode/opencode.jsonc 中已配置 harness plugin
 *   3. HARNESS_COMPACTION_STRATEGY 环境变量已设置
 */

import { readFileSync, writeFileSync, mkdirSync, existsSync } from "fs"
import { join, resolve } from "path"
import { parseAgentFindings, type GroundTruth } from "./ground-truth/schema.ts"
import { matchFindings } from "./matcher.ts"
import { computeMetrics, printMetricsTable, type RunStats } from "./metrics.ts"
import { initTelemetry, recordEvent } from "../harness/plugin/telemetry.ts"

// ─── 配置加载 ────────────────────────────────────────────────────────────────

function stripJsoncComments(src: string): string {
  let out = ""
  let i = 0
  while (i < src.length) {
    // 字符串字面量：跳过内部，不处理任何注释
    if (src[i] === '"') {
      out += src[i++]
      while (i < src.length) {
        if (src[i] === "\\" && i + 1 < src.length) {
          out += src[i++] + src[i++] // 转义序列，原样保留
        } else if (src[i] === '"') {
          out += src[i++]
          break
        } else {
          out += src[i++]
        }
      }
    } else if (src[i] === "/" && src[i + 1] === "/") {
      // 单行注释：跳到行尾
      while (i < src.length && src[i] !== "\n") i++
    } else if (src[i] === "/" && src[i + 1] === "*") {
      // 块注释：跳到 */
      i += 2
      while (i < src.length && !(src[i] === "*" && src[i + 1] === "/")) i++
      i += 2
    } else {
      out += src[i++]
    }
  }
  return out
}

function loadConfig(): Record<string, unknown> {
  const configPath = join(import.meta.dir, "../harness.config.jsonc")
  const raw = readFileSync(configPath, "utf-8")
  return JSON.parse(stripJsoncComments(raw))
}

// ─── OpenCode API 客户端 ──────────────────────────────────────────────────────

async function createSession(baseUrl: string, directory: string): Promise<string> {
  const url = `${baseUrl}/session?directory=${encodeURIComponent(directory)}`
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({}),
  })
  if (!res.ok) throw new Error(`Failed to create session: ${res.status} ${await res.text()}`)
  const data = await res.json() as { id: string }
  return data.id
}

/** 异步发送消息（HTTP 204 立即返回，后台执行） */
async function sendMessageAsync(
  baseUrl: string,
  sessionId: string,
  text: string,
  directory: string,
): Promise<void> {
  const res = await fetch(`${baseUrl}/session/${sessionId}/prompt_async`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "x-opencode-directory": directory,
    },
    body: JSON.stringify({ parts: [{ type: "text", text }] }),
  })
  if (!res.ok) throw new Error(`Failed to send async message: ${res.status} ${await res.text()}`)
  // 204 No Content — 后台开始处理
}

/** 获取当前 session 的消息总数 */
async function getMessageCount(baseUrl: string, sessionId: string): Promise<number> {
  try {
    const res = await fetch(`${baseUrl}/session/${sessionId}/message`)
    if (!res.ok) return 0
    const msgs = await res.json() as unknown[]
    return msgs.length
  } catch {
    return 0
  }
}

/**
 * 获取 minIndex 之后的最后一条「已完成」assistant 消息的 finish 状态。
 * minIndex：发送本轮 prompt 前的消息总数，只看这之后的新消息。
 */
async function getLastFinishAfter(
  baseUrl: string,
  sessionId: string,
  minIndex: number,
): Promise<string | null> {
  try {
    const res = await fetch(`${baseUrl}/session/${sessionId}/message`)
    if (!res.ok) return null
    const msgs = await res.json() as Array<{ info: { finish?: string; role?: string } }>
    // 只看 minIndex 之后的消息
    const newMsgs = msgs.slice(minIndex)
    for (let i = newMsgs.length - 1; i >= 0; i--) {
      const m = newMsgs[i]
      if (m.info.role === "assistant" && m.info.finish && m.info.finish !== "") {
        return m.info.finish
      }
    }
    return null
  } catch {
    return null
  }
}

/**
 * 轮询直到 session 完成。
 * 判断条件（满足其一）：
 *   1. status map 中该 session 为 busy/retry → 继续等待；不在 map → 可能空闲
 *   2. 最后一条 assistant 消息 finish 不是 "tool-calls" → 不再有后续 tool 调用，真正完成
 * 两者结合：status 不在 map 且 finish != "tool-calls"（连续两次确认）才认为完成。
 */
async function pollUntilIdle(
  baseUrl: string,
  sessionId: string,
  minIndex: number,
  timeoutMs = 45 * 60 * 1000,
  intervalMs = 10_000,
): Promise<void> {
  // 给 session 几秒开始处理
  await new Promise((r) => setTimeout(r, 6_000))

  const deadline = Date.now() + timeoutMs
  let dots = 0
  let idleConfirms = 0  // 连续确认 idle 的次数（需要 2 次才认为真正完成）

  while (Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, intervalMs))

    // 检查 status map
    let isBusy = false
    try {
      const res = await fetch(`${baseUrl}/session/status`)
      if (res.ok) {
        const allStatus = await res.json() as Record<string, { type: string }>
        const statusType = allStatus[sessionId]?.type
        if (statusType === "busy" || statusType === "retry") {
          isBusy = true
          idleConfirms = 0
        }
      }
    } catch { /* 忽略网络抖动 */ }

    if (isBusy) {
      process.stdout.write(".")
      dots++
      if (dots % 60 === 0) {
        const elapsed = Math.round((Date.now() - (deadline - timeoutMs)) / 1000)
        process.stdout.write(` ${elapsed}s\n`)
      }
      continue
    }

    // status 不在 map → 只看 minIndex 之后的新消息的 finish 状态
    const lastFinish = await getLastFinishAfter(baseUrl, sessionId, minIndex)

    if (lastFinish === null) {
      // 还没有已完成的 assistant 消息（流式中），继续等待
      process.stdout.write("~")
      dots++
      idleConfirms = 0
      continue
    }

    if (lastFinish === "tool-calls") {
      // 模型还在发 tool call，处于 tool 执行间隙
      process.stdout.write("t")
      dots++
      idleConfirms = 0
      continue
    }

    // finish = "stop" / "error" / "other" → 没有后续 LLM 调用
    idleConfirms++
    process.stdout.write("i")
    if (idleConfirms >= 2) {
      console.log()
      return
    }
  }

  console.log()
  throw new Error(`[runner] Timed out (${timeoutMs / 60000}min) waiting for session ${sessionId}`)
}

/** 获取 session 全部消息，从所有 assistant 消息的 text part 中提取文本 */
async function collectAllMessages(
  baseUrl: string,
  sessionId: string,
): Promise<{ allText: string; tokens: { input: number; output: number; cache: { read: number; write: number } } }> {
  const res = await fetch(`${baseUrl}/session/${sessionId}/message`)
  if (!res.ok) throw new Error(`Failed to get messages: ${res.status}`)

  const messages = await res.json() as Array<{
    info: {
      role: string
      tokens?: { input?: number; output?: number; cache?: { read?: number; write?: number } }
    }
    parts: Array<{ type: string; text?: string }>
  }>

  const textParts: string[] = []
  let totalInput = 0, totalOutput = 0, totalCacheRead = 0, totalCacheWrite = 0

  for (const msg of messages) {
    if (msg.info.role === "assistant") {
      for (const part of msg.parts) {
        if (part.type === "text" && part.text) {
          textParts.push(part.text)
        }
      }
      const t = msg.info.tokens ?? {}
      totalInput += t.input ?? 0
      totalOutput += t.output ?? 0
      totalCacheRead += t.cache?.read ?? 0
      totalCacheWrite += t.cache?.write ?? 0
    }
  }

  return {
    allText: textParts.join("\n\n---\n\n"),
    tokens: { input: totalInput, output: totalOutput, cache: { read: totalCacheRead, write: totalCacheWrite } },
  }
}

// ─── 审计 Prompt ─────────────────────────────────────────────────────────────

const FINDING_FORMAT = `[FINDING] severity=HIGH file=contracts/Foo.sol lines=10-20 category=reentrancy description=One-line description
Severity: HIGH | MEDIUM | LOW | INFO
Categories: reentrancy | access-control | integer-overflow | logic-error | dos-gas-limit | dos-revert | centralization | initialization | erc-compliance | token-management | front-running`

/** 多轮审计 prompt 序列（控制单轮输出长度，避免超出 context window） */
function buildAuditTurns(contractPath: string): string[] {
  // 直接给出已知的合约文件路径，避免 Turn 1 读文件后生成超长摘要
  const contracts = "contracts/PiperXswapV3Farm.sol and contracts/stPiperXV3NFT.sol"
  return [
    // 第1轮：只列文件名，期望短回复
    `List the Solidity (.sol) files in the project ${contractPath}. For each file, output one line: filename | contract name | line count. Nothing else.`,

    // 第2轮：reentrancy + access control
    `Read ${contracts} and analyze them for REENTRANCY and ACCESS CONTROL vulnerabilities.\nFor each issue found, output exactly:\n${FINDING_FORMAT}\nKeep descriptions under 20 words. Only [FINDING] lines, no other text.`,

    // 第3轮：overflow + logic errors
    `Read ${contracts} and analyze for INTEGER OVERFLOW and LOGIC ERRORS (reward calculation, state transitions, unchecked arithmetic).\nOutput:\n${FINDING_FORMAT}\nOnly [FINDING] lines.`,

    // 第4轮：DoS + centralization + front-running
    `Read ${contracts} and analyze for DENIAL OF SERVICE, CENTRALIZATION RISKS, and FRONT-RUNNING.\nOutput:\n${FINDING_FORMAT}\nOnly [FINDING] lines.`,

    // 第5轮：initialization + ERC + summary
    `Read ${contracts} and check for INITIALIZATION issues and ERC COMPLIANCE problems. Then output ALL [FINDING] lines found in this conversation (consolidate previous findings too):\n${FINDING_FORMAT}`,
  ]
}

// ─── 评估已有 session（手动模式）────────────────────────────────────────────

async function evaluateSession(sessionId: string) {
  const config = loadConfig()
  const dimensions = config.dimensions as Record<string, string>
  const ocConfig = config.opencode as Record<string, string>
  const evalConfig = config.evaluation as Record<string, string>
  const experimentId = config.experiment_id as string
  const strategy = process.env.HARNESS_COMPACTION_STRATEGY ?? dimensions.compaction_strategy ?? "opencode-native"
  const baseUrl = ocConfig.base_url ?? "http://localhost:4096"

  const gtPath = resolve(import.meta.dir, "..", evalConfig.ground_truth)
  const groundTruth: GroundTruth = JSON.parse(readFileSync(gtPath, "utf-8"))

  console.log(`[runner] Evaluating session: ${sessionId}`)
  console.log(`[runner] Experiment: ${experimentId} / Strategy: ${strategy}`)
  console.log(`[runner] Ground truth: ${groundTruth.findings.length} findings`)

  initTelemetry(experimentId, sessionId)

  // 收集所有 assistant 消息
  let allText = ""
  let tokens = { input: 0, output: 0, cache: { read: 0, write: 0 } }
  try {
    const result = await collectAllMessages(baseUrl, sessionId)
    allText = result.allText
    tokens = result.tokens
  } catch (e) {
    console.error("[runner] Failed to collect messages:", e)
    process.exit(1)
  }

  // 从 events.jsonl 统计 compaction 次数
  const eventsPath = join(import.meta.dir, "../results", experimentId, "runs", sessionId, "events.jsonl")
  let compactionCount = 0
  if (existsSync(eventsPath)) {
    const lines = readFileSync(eventsPath, "utf-8").split("\n").filter(Boolean)
    compactionCount = lines.filter((l) => l.includes('"session.compacted"') || l.includes('"compaction.hook.triggered"')).length
  }

  console.log(`[runner] Compaction count: ${compactionCount}`)

  const agentFindings = parseAgentFindings(allText)
  console.log(`[runner] Agent reported ${agentFindings.length} findings`)

  const runDir = join(import.meta.dir, "../results", experimentId, "runs", sessionId)
  mkdirSync(runDir, { recursive: true })
  writeFileSync(join(runDir, "findings.json"), JSON.stringify(agentFindings, null, 2))
  writeFileSync(join(runDir, "response.txt"), allText)

  const totalTokens = tokens.input + tokens.output + tokens.cache.read + tokens.cache.write
  const matches = matchFindings(groundTruth.findings, agentFindings)
  const stats: RunStats = { totalTokens, compactionCount, agentFindingCount: agentFindings.length }
  const metrics = computeMetrics(experimentId, strategy, groundTruth.project, matches, stats)

  const experimentDir = join(import.meta.dir, "../results", experimentId)
  mkdirSync(experimentDir, { recursive: true })
  writeFileSync(join(experimentDir, "metrics.json"), JSON.stringify(metrics, null, 2))
  writeFileSync(
    join(experimentDir, "metadata.json"),
    JSON.stringify({ experimentId, strategy, config, sessionId, timestamp: new Date().toISOString() }, null, 2),
  )

  printMetricsTable([metrics])
  console.log(`[runner] Results saved to results/${experimentId}/`)
}

// ─── 主运行逻辑 ──────────────────────────────────────────────────────────────

async function runExperiment() {
  const config = loadConfig()
  const dimensions = config.dimensions as Record<string, string>
  const ocConfig = config.opencode as Record<string, string>
  const evalConfig = config.evaluation as Record<string, string>
  const experimentId = config.experiment_id as string

  const strategy = process.env.HARNESS_COMPACTION_STRATEGY ?? dimensions.compaction_strategy ?? "opencode-native"
  const baseUrl = ocConfig.base_url ?? "http://localhost:4096"

  // 解析 ground truth
  const gtPath = resolve(import.meta.dir, "..", evalConfig.ground_truth)
  if (!existsSync(gtPath)) {
    console.error(`Ground truth not found: ${gtPath}`)
    process.exit(1)
  }
  const groundTruth: GroundTruth = JSON.parse(readFileSync(gtPath, "utf-8"))

  console.log(`[runner] Experiment: ${experimentId}`)
  console.log(`[runner] Strategy: ${strategy}`)
  console.log(`[runner] Ground truth: ${groundTruth.findings.length} findings`)

  // 解析目标项目的绝对路径（供 opencode 确定工作目录和插件）
  const projectDir = resolve(import.meta.dir, "..", evalConfig.target_project)

  // 创建 session
  let sessionId: string
  try {
    sessionId = await createSession(baseUrl, projectDir)
  } catch (e) {
    console.error(`[runner] Failed to connect to OpenCode at ${baseUrl}`)
    console.error(`[runner] Make sure opencode-local is running in: ${ocConfig.project_dir}`)
    console.error(e)
    process.exit(1)
  }

  initTelemetry(experimentId, sessionId)
  recordEvent("experiment.start", { experimentId, strategy, sessionId })

  console.log(`[runner] Session created: ${sessionId}`)

  // 多轮审计：每轮发一个 prompt，等待完成后再发下一轮
  const contractPath = evalConfig.target_project
  const turns = buildAuditTurns(contractPath)
  const startTime = Date.now()

  for (let i = 0; i < turns.length; i++) {
    console.log(`[runner] Turn ${i + 1}/${turns.length} ...`)

    // 记录发送前的消息数，确保只等本轮新消息完成
    const minIndex = await getMessageCount(baseUrl, sessionId)

    try {
      await sendMessageAsync(baseUrl, sessionId, turns[i], projectDir)
    } catch (e) {
      console.error(`[runner] Failed to send turn ${i + 1}:`, e)
      recordEvent("experiment.error", { error: String(e) })
      process.exit(1)
    }

    try {
      await pollUntilIdle(baseUrl, sessionId, minIndex, 10 * 60 * 1000 /* 10 min per turn */, 10_000)
    } catch (e) {
      console.warn(`[runner] Turn ${i + 1} timed out, continuing...`)
    }
  }

  const elapsed = Math.round((Date.now() - startTime) / 1000)
  console.log(`[runner] All turns completed in ${elapsed}s`)

  // 收集所有 assistant 消息
  let allText = ""
  let tokens = { input: 0, output: 0, cache: { read: 0, write: 0 } }
  try {
    const result = await collectAllMessages(baseUrl, sessionId)
    allText = result.allText
    tokens = result.tokens
    recordEvent("experiment.response", { tokens, textLength: allText.length })
  } catch (e) {
    console.error("[runner] Failed to collect messages:", e)
    recordEvent("experiment.error", { error: String(e) })
    process.exit(1)
  }

  // 从 events.jsonl 统计 compaction 次数
  const eventsPath = join(import.meta.dir, "../results", experimentId, "runs", sessionId, "events.jsonl")
  let compactionCount = 0
  if (existsSync(eventsPath)) {
    const lines = readFileSync(eventsPath, "utf-8").split("\n").filter(Boolean)
    compactionCount = lines.filter((l) => l.includes('"session.compacted"') || l.includes('"compaction.hook.triggered"')).length
  }

  console.log(`[runner] Compaction count: ${compactionCount}`)

  // 解析 agent 发现
  const agentFindings = parseAgentFindings(allText)
  console.log(`[runner] Agent reported ${agentFindings.length} findings`)

  // 保存 agent 发现和完整响应
  const runDir = join(import.meta.dir, "../results", experimentId, "runs", sessionId)
  mkdirSync(runDir, { recursive: true })
  writeFileSync(join(runDir, "findings.json"), JSON.stringify(agentFindings, null, 2))
  writeFileSync(join(runDir, "response.txt"), allText)

  // 计算指标
  const totalTokens = tokens.input + tokens.output + tokens.cache.read + tokens.cache.write
  const matches = matchFindings(groundTruth.findings, agentFindings)
  const stats: RunStats = { totalTokens, compactionCount, agentFindingCount: agentFindings.length }
  const metrics = computeMetrics(experimentId, strategy, groundTruth.project, matches, stats)

  // 保存实验结果
  const experimentDir = join(import.meta.dir, "../results", experimentId)
  writeFileSync(join(experimentDir, "metrics.json"), JSON.stringify(metrics, null, 2))
  writeFileSync(
    join(experimentDir, "metadata.json"),
    JSON.stringify({ experimentId, strategy, config, sessionId, timestamp: new Date().toISOString() }, null, 2),
  )

  recordEvent("experiment.complete", metrics)
  printMetricsTable([metrics])
  console.log(`[runner] Results saved to results/${experimentId}/`)
}

// ─── 入口 ────────────────────────────────────────────────────────────────────

const sessionArg = process.argv.find((a) => a.startsWith("--session="))
if (sessionArg) {
  evaluateSession(sessionArg.slice("--session=".length)).catch((e) => {
    console.error(e)
    process.exit(1)
  })
} else {
  runExperiment().catch((e) => {
    console.error(e)
    process.exit(1)
  })
}
