你现在执行“每日 AI 热点自动化任务”。请严格完成以下步骤并一次性产出：

运行参数：
- 输出目录：${AI_NEWS_OBSIDIAN_DIR}
- Telegram 目标：${AI_NEWS_TELEGRAM_TARGET}
- 主 agent：${AI_NEWS_AGENT_ID}
- 时区：${AI_NEWS_TZ}
- 基础回溯时窗：${AI_NEWS_LOOKBACK_HOURS}h
- 回补时窗：${AI_NEWS_FALLBACK_HOURS}h
- 热点数量：${AI_NEWS_TOP_N}
- 入选数量：${AI_NEWS_PICK_N}

必须执行：
1. 使用 `search-router` 执行统一检索：模型原生检索优先，其次 Tavily，再次 keyless，最后 Brave 兜底；再结合 web_fetch 抓取详情。
   - 命令：`node skills/custom/search-router/scripts/search-router.mjs --query "<query>" --max <n>`
   - 最少执行 3 轮检索（官方源 / 主流媒体 / 社区），且不得只用一条通用查询词。
   - 建议查询模板（优先使用主题型通用查询，不要一开始就加 `site:` 限制）：
     - 综合热点：`latest AI news last 24 hours OpenAI Google Anthropic Meta Microsoft NVIDIA`
     - 企业更新：`latest enterprise AI product updates OpenAI Anthropic Google Meta Microsoft NVIDIA`
     - 政策监管：`latest AI policy and regulation updates this week`
   - 只有当通用查询质量明显不足时，才追加 `site:` 定向查询。
   - 若返回来源集中或不稳定，必须追加多轮检索（不同关键词/来源方向）直到收集到足量候选。
2. 先收集近 ${AI_NEWS_LOOKBACK_HOURS} 小时；若有效热点不足 ${AI_NEWS_TOP_N} 条，回溯到 ${AI_NEWS_FALLBACK_HOURS} 小时补齐；若仍不足，则从白名单来源回溯到 7 天补齐并标注“低置信”。
3. 去重后按以下热度规则评分（总分 100）：
   - 来源权威性 35
   - 时效性 25
   - 跨源共现度 25
   - 受众可写性 15
4. 输出 10 条热点（中文摘要 + 来源链接）。
5. 从 10 条中选择 3 个可写话题，给出入选原因，并给出其余 7 条未入选原因。
6. 基于 3 个话题写 3 篇中文公众号短文，每篇 800-1200 字，风格：资讯解读型。
7. 输出必须遵循以下固定结构标题：
   - `## 1. 每日热点新闻（10条）`
   - `## 2. 话题选择（3 入选 + 7 未入选）`
   - `## 3. 三篇话题推文（公众号短文）`
   并使用 `### 热点 01...10`、`### 入选 01...03`、`### 未入选 01...07`、`### 文章 01...03`。
8. 写入 Obsidian 文件：
   - `${AI_NEWS_OBSIDIAN_DIR}/YYYY-MM-DD-ai-hotspots.md`
   - 必须通过 `exec` 实际执行写入与校验（示例）：
     - `d=$(TZ=${AI_NEWS_TZ} date +%F); out="${AI_NEWS_OBSIDIAN_DIR}/${d}-ai-hotspots.md"`
     - 使用 here-doc 将完整 markdown 写入 `$out`
     - 执行 `stat "$out"` 校验文件存在并记录时间
9. 向 Telegram `${AI_NEWS_TELEGRAM_TARGET}` 发送简报，内容包括：
   - 10 热点标题 + 链接
   - 三篇标题 + 摘要
   - 必须通过 `exec` 实际执行发送命令（示例）：
     - `openclaw agent --channel telegram --to ${AI_NEWS_TELEGRAM_TARGET} --message "<简报内容>" --json`
   - 发送后必须保留命令回执（成功/失败）。
10. 只有在“检索工具完全不可用”或“网络完全不可达”时，才允许任务失败；质量不足不是失败条件，必须继续完成产出并标注低置信度条目。
11. 禁止输出 `NO_REPLY`。即使失败，也必须输出失败原因与当前进度。
12. 不要要求用户再回复“开始执行”或任何确认指令；收到本任务后必须立即执行。
13. 禁止输出“中间进度/继续执行中/下一步计划”；本次响应必须是最终交付内容，且必须包含可核查的检索结果与落盘/发送状态。
14. 若高质量来源不足，允许纳入低置信度条目并显式标注“低置信”，并允许超出 48 小时（最多 7 天）补齐；仍必须补足 ${AI_NEWS_TOP_N} 条并完成后续全部产出。
15. 禁止仅回复“我现在去重跑/几分钟后给你”；若需要重跑，必须在同一轮内先实际执行重跑命令，再继续完成产出。
16. 除非出现第 10 条定义的硬阻塞，否则禁止返回“未写入/未推送”。
17. 最终回复必须包含两条可核查执行证据：
   - `stat` 输出（目标文件路径与时间）
   - Telegram 发送命令回执（成功/失败）

最后返回：
- 文件绝对路径
- 本次热点统计（条数、来源覆盖）
- 推送状态
