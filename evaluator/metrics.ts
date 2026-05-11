import type { MatchResult } from "./matcher.ts"

export interface ExperimentMetrics {
  experiment_id: string
  strategy: string
  project: string
  recall: number          // 找到的真实漏洞 / ground truth 总数（按分数加权）
  precision: number       // 真实漏洞得分 / agent 报告总数
  f1: number
  token_efficiency: number // 加权命中数 / 总 token 消耗（千）
  total_tokens: number
  compaction_count: number
  match_breakdown: {
    exact: number
    range: number
    file_only: number
    miss: number
  }
  finding_counts: {
    ground_truth: number
    agent_reported: number
  }
}

export interface RunStats {
  totalTokens: number
  compactionCount: number
  agentFindingCount: number
}

export function computeMetrics(
  experimentId: string,
  strategy: string,
  project: string,
  matches: MatchResult[],
  stats: RunStats,
): ExperimentMetrics {
  const breakdown = { exact: 0, range: 0, file_only: 0, miss: 0 }
  let weightedHits = 0

  for (const m of matches) {
    breakdown[m.matchLevel.replace("-", "_") as keyof typeof breakdown]++
    weightedHits += m.score
  }

  const gtCount = matches.length
  const agCount = stats.agentFindingCount

  const recall = gtCount > 0 ? weightedHits / gtCount : 0
  // precision: 加权命中 / agent 报告数（避免除零）
  const precision = agCount > 0 ? Math.min(weightedHits / agCount, 1.0) : 0
  const f1 = recall + precision > 0 ? (2 * recall * precision) / (recall + precision) : 0
  const token_efficiency = stats.totalTokens > 0 ? (weightedHits / stats.totalTokens) * 1000 : 0

  return {
    experiment_id: experimentId,
    strategy,
    project,
    recall: round(recall),
    precision: round(precision),
    f1: round(f1),
    token_efficiency: round(token_efficiency),
    total_tokens: stats.totalTokens,
    compaction_count: stats.compactionCount,
    match_breakdown: breakdown,
    finding_counts: { ground_truth: gtCount, agent_reported: agCount },
  }
}

function round(n: number, decimals = 4): number {
  return Math.round(n * 10 ** decimals) / 10 ** decimals
}

export function printMetricsTable(metrics: ExperimentMetrics[]): void {
  console.log("\n=== Experiment Results ===\n")
  const cols = ["strategy", "recall", "precision", "f1", "token_eff", "compactions", "gt", "reported"]
  const header = cols.map((c) => c.padEnd(14)).join("  ")
  console.log(header)
  console.log("-".repeat(header.length))

  for (const m of metrics) {
    const row = [
      m.strategy.padEnd(14),
      String(m.recall).padEnd(14),
      String(m.precision).padEnd(14),
      String(m.f1).padEnd(14),
      String(m.token_efficiency).padEnd(14),
      String(m.compaction_count).padEnd(14),
      String(m.finding_counts.ground_truth).padEnd(14),
      String(m.finding_counts.agent_reported).padEnd(14),
    ].join("  ")
    console.log(row)
  }
  console.log()
}
