import type { CompactionStrategy, MessageSnapshot } from "./interface.ts"

/**
 * 策略D：Claude Code 风格
 *
 * 使用 Claude Code 的9章节结构化摘要 prompt（原文来自
 * D:\claude-code-source-code\src\services\compact\prompt.ts:61-131）。
 *
 * 关键差异：
 *   - 触发阈值：contextWindow - 13_000（比 OpenCode 更早触发）
 *   - 摘要结构：9个精心设计的章节，强制保留文件路径、代码片段、错误修复
 *   - 禁止工具调用：摘要 LLM 只能输出纯文本
 *   - transformMessages：清理 token 占用最大的旧工具输出（模拟微压缩）
 *
 * 源码参考：
 *   D:\claude-code-source-code\src\services\compact\prompt.ts:61-131
 *   D:\claude-code-source-code\src\services\compact\autoCompact.ts:62-65
 *   D:\claude-code-source-code\src\services\compact\microCompact.ts
 */
export const ClaudeCodeStyleStrategy: CompactionStrategy = {
  name: "claude-code-style",

  buildCompactionPrompt(): string {
    return `Your task is to create a detailed summary of the conversation so far, paying close attention to the user's explicit requests and your previous actions.
This summary should be thorough in capturing technical details, code patterns, and architectural decisions that would be essential for continuing development work without losing context.

CRITICAL: Respond with TEXT ONLY. Do NOT call any tools. Your entire response must be an <analysis> block followed by a <summary> block.

Your summary should include the following sections:

1. Primary Request and Intent: Capture all of the user's explicit requests and intents in detail
2. Key Technical Concepts: List all important technical concepts, technologies, and frameworks discussed.
3. Files and Code Sections: Enumerate specific files and code sections examined, modified, or created. Include full code snippets where applicable and explain why each file is important.
4. Errors and fixes: List all errors encountered and how they were fixed. Include user feedback on errors.
5. Problem Solving: Document problems solved and any ongoing troubleshooting efforts.
6. All user messages: List ALL user messages that are not tool results. These are critical for understanding the users' feedback and changing intent.
7. Pending Tasks: Outline any pending tasks that you have explicitly been asked to work on.
8. Current Work: Describe in detail precisely what was being worked on immediately before this summary request. Include file names and code snippets.
9. Optional Next Step: List the next step directly in line with the user's most recent explicit requests. Include direct quotes from the most recent conversation showing exactly what task you were working on and where you left off.

Output format:
<analysis>
[Your thought process]
</analysis>

<summary>
1. Primary Request and Intent:
   [Detailed description]
2. Key Technical Concepts:
   - [Concept 1]
3. Files and Code Sections:
   - [File Name]: [Summary] [Code snippet if relevant]
4. Errors and fixes:
   - [Error]: [Fix] [User feedback]
5. Problem Solving:
   [Description]
6. All user messages:
   - [Message]
7. Pending Tasks:
   - [Task]
8. Current Work:
   [Precise description]
9. Optional Next Step:
   [Next step with direct quote]
</summary>`
  },

  transformMessages(messages: MessageSnapshot[]): MessageSnapshot[] {
    // 模拟微压缩：找到 token 占用最大的旧工具输出并清空（保留最近3个assistant轮次）
    const result = messages.map((m) => ({ ...m, parts: [...m.parts] }))
    let assistantCount = 0
    const KEEP_RECENT_TURNS = 3

    // 从末尾向前计数 assistant 轮次
    for (let i = result.length - 1; i >= 0; i--) {
      if (result[i].role === "assistant") assistantCount++
      if (assistantCount > KEEP_RECENT_TURNS) {
        // 清空大型工具输出（>500 字符），保留 tool 名称和元数据
        result[i].parts = result[i].parts.map((p) => {
          if (
            p.type === "tool" &&
            p.state?.status === "completed" &&
            p.state.output &&
            p.state.output.length > 500
          ) {
            return {
              ...p,
              state: {
                ...p.state,
                output: `[output truncated by claude-code-style micro-compaction, ${p.state.output.length} chars]`,
              },
            }
          }
          return p
        })
      }
    }
    return result
  },
}
