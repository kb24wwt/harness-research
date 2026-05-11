import { z } from "zod"

export const FindingSchema = z.object({
  id: z.string(),
  severity: z.enum(["CRITICAL", "HIGH", "MEDIUM", "LOW", "INFO"]),
  category: z.string(), // e.g. "reentrancy", "integer-overflow", "access-control"
  file: z.string(),     // 相对于项目根目录的路径
  lines: z.object({
    start: z.number(),
    end: z.number(),
  }),
  title: z.string(),
  description: z.string(),
})

export type Finding = z.infer<typeof FindingSchema>

export const GroundTruthSchema = z.object({
  project: z.string(),
  audit_date: z.string().optional(),
  source: z.string().optional(), // 审计机构或来源
  findings: z.array(FindingSchema),
})

export type GroundTruth = z.infer<typeof GroundTruthSchema>

/** Agent 从对话中提取的发现（解析自 [FINDING] 格式输出） */
export const AgentFindingSchema = z.object({
  severity: z.enum(["HIGH", "MEDIUM", "LOW", "INFO"]).catch("LOW"),
  file: z.string(),
  lines: z.object({ start: z.number(), end: z.number() }).optional(),
  category: z.string().optional(),
  description: z.string(),
  raw: z.string(), // 原始 [FINDING] 行
})

export type AgentFinding = z.infer<typeof AgentFindingSchema>

/**
 * 从 agent 输出文本中解析 [FINDING] 格式的漏洞发现。
 * 格式：[FINDING] severity=HIGH file=src/Foo.sol lines=10-20 category=reentrancy description=...
 */
export function parseAgentFindings(text: string): AgentFinding[] {
  const findings: AgentFinding[] = []
  const regex = /\[FINDING\]\s+(.+)/g
  let match: RegExpExecArray | null

  while ((match = regex.exec(text)) !== null) {
    const raw = match[0]
    const attrs: Record<string, string> = {}

    // 解析 key=value 对，description 取剩余所有内容
    const kvRegex = /(\w+)=([^\s]+)/g
    let kv: RegExpExecArray | null
    while ((kv = kvRegex.exec(match[1])) !== null) {
      attrs[kv[1]] = kv[2]
    }

    // description 提取（key= 之外的尾部文本）
    const descMatch = match[1].match(/description=(.+)$/)
    if (descMatch) attrs["description"] = descMatch[1].trim()

    const linesMatch = (attrs["lines"] ?? "").match(/^(\d+)-(\d+)$/)
    const lines = linesMatch
      ? { start: parseInt(linesMatch[1]), end: parseInt(linesMatch[2]) }
      : undefined

    const parsed = AgentFindingSchema.safeParse({
      severity: (attrs["severity"] ?? "LOW").toUpperCase(),
      file: attrs["file"] ?? "",
      lines,
      category: attrs["category"],
      description: attrs["description"] ?? raw,
      raw,
    })

    if (parsed.success) findings.push(parsed.data)
  }
  return findings
}
