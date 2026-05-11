# 研究框架使用说明

## 目录结构

```
D:\harness_research\
├── harness/
│   ├── plugin/            # OpenCode 插件（index.ts 为入口）
│   ├── strategies/        # 四种压缩策略实现
│   │   └── compaction/
│   │       ├── opencode-native.ts   # 策略A：OpenCode原生（基线）
│   │       ├── claude-code-style.ts # 策略D：9章节结构化摘要
│   │       ├── gemini-style.ts      # 策略C：XML快照+保留30%
│   │       └── codex-style.ts       # 策略B：HANDOFF+Head/Tail截断
│   ├── agents/
│   │   └── solidity-auditor.md      # 智能合约审计 Agent 定义
│   └── tools/             # 可放置 Slither/Foundry 工具
├── evaluator/             # 评估流水线
├── data/                  # 合约源码 + 审计报告
└── results/               # 实验结果
```

## 快速开始

### 第一步：配置目标项目

将 web3 项目源码放入 `data/contracts/<project-name>/`，
将对应审计报告（JSON 格式，参考 `data/ground-truth/example.json`）放入 `data/ground-truth/<project-name>.json`。

更新 `harness.config.jsonc`：
```jsonc
{
  "evaluation": {
    "target_project": "data/contracts/<project-name>",
    "ground_truth": "data/ground-truth/<project-name>.json"
  }
}
```

### 第二步：在目标项目中配置 OpenCode 插件

在 `data/contracts/<project-name>/.opencode/opencode.jsonc` 中添加：
```jsonc
{
  "plugin": ["file://D:/harness_research/harness/plugin/index.ts"]
}
```

将 `harness/agents/solidity-auditor.md` 复制到（或软链接到）：
`data/contracts/<project-name>/.opencode/agents/solidity-auditor.md`

### 第三步：运行实验

```bash
# 切换到目标项目目录并启动 opencode-local
cd D:\harness_research\data\contracts\<project-name>
# 在另一个终端启动 opencode-local（监听 localhost:4096）
opencode-local

# 运行策略A（基线）
HARNESS_COMPACTION_STRATEGY=opencode-native bun evaluator/runner.ts

# 运行策略B（Codex 风格）
HARNESS_COMPACTION_STRATEGY=codex-style bun evaluator/runner.ts

# 运行策略C（Gemini 风格）
HARNESS_COMPACTION_STRATEGY=gemini-style bun evaluator/runner.ts

# 运行策略D（Claude Code 风格）
HARNESS_COMPACTION_STRATEGY=claude-code-style bun evaluator/runner.ts
```

### 第四步：对比结果

```bash
bun evaluator/compare.ts
```

## 策略切换原理

所有策略通过同一套 OpenCode 插件 hook 注入：

| Hook | 用途 |
|------|------|
| `experimental.session.compacting` | 替换压缩摘要 prompt |
| `experimental.chat.messages.transform` | 变换消息数组（截断/过滤） |
| `event` | 订阅所有事件写入 events.jsonl |

切换策略：设置环境变量 `HARNESS_COMPACTION_STRATEGY` 即可，无需重启 OpenCode。

## 评估指标

| 指标 | 计算方式 |
|------|---------|
| recall | 加权命中数 / ground truth 总数 |
| precision | 加权命中数 / agent 报告总数 |
| F1 | 2 * recall * precision / (recall + precision) |
| token_efficiency | 加权命中数 / 总token消耗（千） |

匹配规则（三级）：
- **精确**（1.0分）：文件路径匹配 + 行号偏差 ≤5行
- **范围**（0.7分）：文件路径匹配 + 行号有重叠（容差50行）
- **仅文件**（0.3分）：文件路径匹配，行号不重叠
- **未命中**（0.0分）：无匹配
