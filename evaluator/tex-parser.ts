/**
 * 将审计报告 .tex 文件（BlockSec/Beosin 格式）解析为 GroundTruth JSON。
 *
 * 支持的格式：
 *   BVE-0XX.tex  — 有 Severity 字段的漏洞（High/Medium/Low）
 *   BVE-fXX.tex  — 无 Severity 字段，状态为 Fixed/Confirmed → INFO
 *   BVE-nXX.tex  — 无 Severity 字段，Notes → INFO
 */

import { readFileSync, readdirSync, writeFileSync } from "fs"
import { join, basename } from "path"
import type { Finding, GroundTruth } from "./ground-truth/schema.ts"

function stripLatex(s: string): string {
  return s
    .replace(/\\_/g, "_")           // 还原转义下划线
    .replace(/\\tcode\{([^}]+)\}/g, "$1")
    .replace(/\\code\{([^}]+)\}/g, "$1")
    .replace(/\\textbf\{([^}]+)\}/g, "$1")
    .replace(/\\textit\{([^}]+)\}/g, "$1")
    .replace(/\\emph\{([^}]+)\}/g, "$1")
    .replace(/\\\w+\{([^}]+)\}/g, "$1")
    .replace(/\\\w+/g, "")
    .replace(/[{}]/g, "")
    .trim()
}

function fixFilePath(raw: string): string {
  // 修正已知拼写错误：ontracts/ → contracts/
  if (raw.startsWith("ontracts/")) raw = "c" + raw
  // 确保 .sol 文件有 contracts/ 前缀
  if (!raw.includes("/") && raw.endsWith(".sol")) raw = "contracts/" + raw
  return raw
}

function inferCategory(id: string, title: string, desc: string): string {
  const text = (title + " " + desc).toLowerCase()
  if (text.includes("reentrancy")) return "reentrancy"
  if (text.includes("burn") || text.includes("burning")) return "token-management"
  if (text.includes("erc721") || text.includes("onERC721")) return "erc-compliance"
  if (text.includes("visibility") || text.includes("access control")) return "access-control"
  if (text.includes("admin_role") || text.includes("initialization") || text.includes("initializ")) return "initialization"
  if (text.includes("centralization") || text.includes("privilege")) return "centralization"
  if (text.includes("reward calculation") || text.includes("incorrect reward")) return "logic-error"
  if (text.includes("overflow") || text.includes("underflow")) return "integer-overflow"
  if (text.includes("array") || text.includes("length") || text.includes("gas")) return "dos-gas-limit"
  if (text.includes("conflict") || text.includes("expired")) return "logic-error"
  if (text.includes("revert") || text.includes("potential revert")) return "dos-revert"
  return "logic-error"
}

function parseSeverity(raw: string): Finding["severity"] {
  const s = raw.trim().toLowerCase()
  if (s.startsWith("high") || s.startsWith("critical")) return "HIGH"
  if (s.startsWith("medium")) return "MEDIUM"
  if (s.startsWith("low")) return "LOW"
  return "INFO"
}

function parseTexFile(filePath: string): Finding | null {
  const content = readFileSync(filePath, "utf-8")
  const id = basename(filePath, ".tex").toUpperCase()

  // 标题
  const titleMatch = content.match(/\\subsection\{(.+?)\}/)
  const title = titleMatch ? stripLatex(titleMatch[1]) : id

  // 严重程度
  const severityMatch = content.match(/\\textbf\{Severity\}\\tab\s+([^\n\\]+)/)
  const severity: Finding["severity"] = severityMatch ? parseSeverity(severityMatch[1]) : "INFO"

  // 从 lstlisting 提取文件名和起始行号
  // 支持：caption=contracts/Foo.sol 或 caption=Foo.sol
  const lstlistings = [...content.matchAll(/\\begin\{lstlisting\}\[.*?caption=([^,\]]+).*?firstnumber=(\d+)/gs)]

  let file = ""
  let lineStart = 0

  if (lstlistings.length > 0) {
    const firstListing = lstlistings[0]
    file = fixFilePath(firstListing[1].trim())
    lineStart = parseInt(firstListing[2])
  }

  // 如果没有 lstlisting，从描述中提取文件名
  if (!file) {
    const fileMatch = content.match(/\\code\{([^}]+\.sol)\}/)
    if (fileMatch) file = "contracts/" + fileMatch[1]
  }

  // 跳过没有代码引用的 note 类型（BVE-nXX 且无 lstlisting）
  if (!file && id.includes("N0")) {
    // 保留 note 但标记为 INFO
    file = "contracts/unknown"
    lineStart = 0
  }

  // 描述（第一个 \textbf{Description}\tab 之后的段落）
  const descMatch = content.match(/\\textbf\{Description\}\\tab\s*([\s\S]+?)(?=\\smallskip|\\begin\{lstlisting\}|$)/)
  const description = descMatch ? stripLatex(descMatch[1]).replace(/\s+/g, " ").trim().slice(0, 500) : title

  const category = inferCategory(id, title, description)

  // 计算行号范围：从 firstnumber 到 firstnumber + 代码块行数
  let lineEnd = lineStart
  if (lstlistings.length > 0) {
    const firstListing = lstlistings[0]
    // 找到对应的 \end{lstlisting} 并数代码行数
    const afterBegin = content.indexOf(firstListing[0]) + firstListing[0].length
    const endIdx = content.indexOf("\\end{lstlisting}", afterBegin)
    if (endIdx > 0) {
      const codeBlock = content.slice(afterBegin, endIdx)
      const codeLines = codeBlock.split("\n").length - 2 // 去掉首尾空行
      lineEnd = lineStart + Math.max(0, codeLines - 1)
    }
  }

  return {
    id,
    severity,
    category,
    file,
    lines: { start: lineStart || 1, end: lineEnd || 1 },
    title,
    description,
  }
}

export function parseTex(dirPath: string, projectName: string): GroundTruth {
  const files = readdirSync(dirPath)
    .filter((f) => f.endsWith(".tex"))
    .sort()

  const findings: Finding[] = []
  for (const f of files) {
    const finding = parseTexFile(join(dirPath, f))
    if (finding) findings.push(finding)
  }

  return { project: projectName, findings }
}

// CLI 入口：bun evaluator/tex-parser.ts <tex-dir> <project-name> <output-json>
if (process.argv[2]) {
  const [, , texDir, projectName, outputPath] = process.argv
  const gt = parseTex(texDir, projectName ?? "unknown")
  const out = outputPath ?? join(texDir, "../parsed.json")
  writeFileSync(out, JSON.stringify(gt, null, 2))
  console.log(`Parsed ${gt.findings.length} findings → ${out}`)
  for (const f of gt.findings) {
    console.log(`  [${f.severity.padEnd(6)}] ${f.id}: ${f.title.slice(0, 60)} (${f.file}:${f.lines.start})`)
  }
}
