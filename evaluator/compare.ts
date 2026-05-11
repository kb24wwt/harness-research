/**
 * 跨实验结果对比工具。
 * 用法：bun evaluator/compare.ts exp-001 exp-002 exp-003 exp-004
 */

import { readFileSync, readdirSync, existsSync } from "fs"
import { join } from "path"
import { printMetricsTable, type ExperimentMetrics } from "./metrics.ts"

function loadMetrics(experimentId: string): ExperimentMetrics | null {
  const path = join(import.meta.dir, "../results", experimentId, "metrics.json")
  if (!existsSync(path)) {
    console.warn(`No metrics found for experiment: ${experimentId}`)
    return null
  }
  return JSON.parse(readFileSync(path, "utf-8")) as ExperimentMetrics
}

function listAllExperiments(): string[] {
  const resultsDir = join(import.meta.dir, "../results")
  if (!existsSync(resultsDir)) return []
  return readdirSync(resultsDir).filter((d) => existsSync(join(resultsDir, d, "metrics.json")))
}

const args = process.argv.slice(2)
const experimentIds = args.length > 0 ? args : listAllExperiments()

if (experimentIds.length === 0) {
  console.log("No experiments found. Run bun run run-experiment first.")
  process.exit(0)
}

const metrics = experimentIds.map(loadMetrics).filter((m): m is ExperimentMetrics => m !== null)
printMetricsTable(metrics)

// 找出最优策略
if (metrics.length > 1) {
  const best = metrics.reduce((a, b) => (a.f1 > b.f1 ? a : b))
  console.log(`Best by F1: ${best.strategy} (F1=${best.f1}, recall=${best.recall}, precision=${best.precision})`)
  const mostEfficient = metrics.reduce((a, b) => (a.token_efficiency > b.token_efficiency ? a : b))
  console.log(`Most token-efficient: ${mostEfficient.strategy} (efficiency=${mostEfficient.token_efficiency})`)
}
