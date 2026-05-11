import type { Finding, AgentFinding } from "./ground-truth/schema.ts"

export interface MatchResult {
  groundTruth: Finding
  agentFinding: AgentFinding | null
  matchLevel: "exact" | "range" | "file-only" | "miss"
  score: number // 1.0 精确, 0.7 范围命中, 0.3 仅文件, 0.0 未命中
}

const LINE_TOLERANCE = 5 // 行号偏差容忍范围

function normalizeFile(f: string): string {
  return f.replace(/\\/g, "/").replace(/^\.\//, "")
}

function filesMatch(a: string, b: string): boolean {
  const na = normalizeFile(a)
  const nb = normalizeFile(b)
  return na === nb || na.endsWith(nb) || nb.endsWith(na)
}

function linesOverlap(
  gtLines: { start: number; end: number },
  agLines: { start: number; end: number } | undefined,
  tolerance: number,
): boolean {
  if (!agLines) return false
  const gtStart = gtLines.start - tolerance
  const gtEnd = gtLines.end + tolerance
  return agLines.start <= gtEnd && agLines.end >= gtStart
}

/**
 * 将 agent 的发现列表与 ground truth 进行模糊匹配。
 * 优先级：精确（文件+行号±5）> 范围（文件+行号重叠）> 仅文件 > 未命中
 */
export function matchFindings(groundTruths: Finding[], agentFindings: AgentFinding[]): MatchResult[] {
  const used = new Set<number>()

  return groundTruths.map((gt) => {
    let bestIndex = -1
    let bestLevel: MatchResult["matchLevel"] = "miss"

    for (let i = 0; i < agentFindings.length; i++) {
      if (used.has(i)) continue
      const af = agentFindings[i]

      if (!filesMatch(gt.file, af.file)) continue

      // 精确匹配：行号在容差内
      if (linesOverlap(gt.lines, af.lines, LINE_TOLERANCE)) {
        if (bestLevel !== "exact") {
          bestLevel = "exact"
          bestIndex = i
        }
        continue
      }

      // 范围匹配：行号有重叠（宽松容差）
      if (linesOverlap(gt.lines, af.lines, 50)) {
        if (bestLevel === "miss" || bestLevel === "file-only") {
          bestLevel = "range"
          bestIndex = i
        }
        continue
      }

      // 仅文件匹配
      if (bestLevel === "miss") {
        bestLevel = "file-only"
        bestIndex = i
      }
    }

    if (bestIndex >= 0) used.add(bestIndex)

    const scoreMap: Record<MatchResult["matchLevel"], number> = {
      exact: 1.0,
      range: 0.7,
      "file-only": 0.3,
      miss: 0.0,
    }

    return {
      groundTruth: gt,
      agentFinding: bestIndex >= 0 ? agentFindings[bestIndex] : null,
      matchLevel: bestLevel,
      score: scoreMap[bestLevel],
    }
  })
}
