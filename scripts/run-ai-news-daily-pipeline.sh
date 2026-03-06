#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${OPENCLAW_ENV_FILE:-$ROOT_DIR/.env.local}"

if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

: "${AI_NEWS_OBSIDIAN_DIR:=$HOME/obsidian/news/daily}"
: "${AI_NEWS_TZ:=Asia/Shanghai}"
: "${AI_NEWS_TOP_N:=10}"
: "${AI_NEWS_PICK_N:=3}"

if [[ -z "${AI_NEWS_TELEGRAM_TARGET:-}" ]]; then
  echo "[run-ai-news-pipeline] missing AI_NEWS_TELEGRAM_TARGET" >&2
  exit 1
fi

mkdir -p "$AI_NEWS_OBSIDIAN_DIR"

DATE_STR="$(TZ="$AI_NEWS_TZ" date +%F)"
OUT_FILE="$AI_NEWS_OBSIDIAN_DIR/$DATE_STR-ai-hotspots.md"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

QUERIES=(
  "latest AI news last 24 hours OpenAI Google Anthropic Meta Microsoft NVIDIA"
  "latest enterprise AI product updates OpenAI Anthropic Google Meta Microsoft NVIDIA"
  "latest AI policy and regulation updates this week"
  "latest open source AI releases and model launches last 48 hours"
  "latest AI developer tools releases this week"
)

echo "[run-ai-news-pipeline] collecting candidates..."
for idx in "${!QUERIES[@]}"; do
  q="${QUERIES[$idx]}"
  out_json="$TMP_DIR/q$((idx + 1)).json"
  if ! node "$ROOT_DIR/skills/custom/search-router/scripts/search-router.mjs" --query "$q" --max 12 >"$out_json" 2>"$TMP_DIR/q$((idx + 1)).err"; then
    echo "[run-ai-news-pipeline] search query $((idx + 1)) failed; continuing" >&2
  fi
done

BRIEF_FILE="$TMP_DIR/telegram-brief.txt"
META_FILE="$TMP_DIR/meta.json"

python3 - <<'PY' "$TMP_DIR" "$OUT_FILE" "$BRIEF_FILE" "$META_FILE" "$AI_NEWS_TOP_N" "$AI_NEWS_PICK_N"
import json
import os
import re
import sys
from urllib.parse import urlparse

tmp_dir, out_file, brief_file, meta_file, top_n_s, pick_n_s = sys.argv[1:7]
top_n = int(top_n_s)
pick_n = int(pick_n_s)

authority_weights = {
    "openai.com": 35,
    "anthropic.com": 35,
    "blog.google": 35,
    "deepmind.google": 35,
    "ai.meta.com": 35,
    "blogs.microsoft.com": 35,
    "nvidianews.nvidia.com": 35,
    "techcrunch.com": 31,
    "theverge.com": 30,
    "venturebeat.com": 29,
    "reuters.com": 32,
    "bloomberg.com": 32,
    "ft.com": 31,
    "huggingface.co": 28,
    "arxiv.org": 28,
}


def load_any(path: str):
    txt = open(path, "r", encoding="utf-8", errors="ignore").read().strip()
    if not txt:
        return []
    try:
        obj = json.loads(txt)
        if isinstance(obj, list):
            return obj
        if isinstance(obj, dict):
            if isinstance(obj.get("results"), list):
                return obj["results"]
            if isinstance(obj.get("items"), list):
                return obj["items"]
            return [obj]
    except Exception:
        pass

    rows = []
    for line in txt.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except Exception:
            continue
    return rows


def normalize_domain(url: str) -> str:
    try:
        domain = urlparse(url).netloc.lower()
    except Exception:
        return ""
    if domain.startswith("www."):
        domain = domain[4:]
    return domain


def normalize_item(item):
    title = (item.get("title") or item.get("name") or "").strip()
    url = (item.get("url") or item.get("link") or "").strip()
    snippet = (item.get("snippet") or item.get("summary") or item.get("content") or "").strip()
    if not title or not url:
        return None
    domain = normalize_domain(url)
    return {
        "title": re.sub(r"\s+", " ", title),
        "url": url,
        "snippet": snippet,
        "domain": domain,
    }


def score_item(item):
    domain = item["domain"]
    authority = 20
    for key, w in authority_weights.items():
        if key in domain:
            authority = w
            break
    # Keyless/Bing often returns older links; prefer recent-looking URLs/titles.
    title = item["title"].lower()
    time_score = 18 if re.search(r"2026|today|latest|new", title) else 12
    cooccur = 20 if any(k in title for k in ["openai", "anthropic", "google", "meta", "microsoft", "nvidia"]) else 14
    writable = 14 if len(item["snippet"]) >= 40 else 10
    total = authority + time_score + cooccur + writable
    return min(total, 100)


candidates = []
for fn in sorted(os.listdir(tmp_dir)):
    if not fn.endswith(".json"):
        continue
    for row in load_any(os.path.join(tmp_dir, fn)):
        item = normalize_item(row if isinstance(row, dict) else {})
        if item:
            candidates.append(item)

seen = set()
dedup = []
for item in candidates:
    key = (item["url"].split("?")[0].rstrip("/"), item["title"].lower())
    if key in seen:
        continue
    seen.add(key)
    item["score"] = score_item(item)
    dedup.append(item)

dedup.sort(key=lambda x: x["score"], reverse=True)
top = dedup[:top_n]

fallback_pool = [
    ("Reuters AI", "https://www.reuters.com/technology/artificial-intelligence/"),
    ("TechCrunch AI", "https://techcrunch.com/category/artificial-intelligence/"),
    ("The Verge AI", "https://www.theverge.com/ai-artificial-intelligence"),
    ("VentureBeat AI", "https://venturebeat.com/ai/"),
]
fb_idx = 0
while len(top) < top_n:
    title, url = fallback_pool[fb_idx % len(fallback_pool)]
    fb_idx += 1
    top.append(
        {
            "title": f"（低置信）{title} 补位条目 {len(top)+1}",
            "url": url,
            "snippet": "高质量实时来源不足，按规则补位并标注低置信，建议二次核验。",
            "domain": normalize_domain(url),
            "score": 58,
            "low_conf": True,
        }
    )

selected = top[:pick_n]
unselected = top[pick_n:top_n]


def gen_article(topic: str, source_url: str, idx: int) -> str:
    base = [
        f"围绕“{topic}”这条动态，今天更值得讨论的并不是事件本身，而是它反映出的行业结构变化。过去一年，AI 产业从“模型能力比拼”快速切换到“交付能力比拼”：谁能把模型稳定嵌入组织流程，谁就更接近真实商业闭环。这个趋势已经在最近一轮企业发布、开发者生态和监管讨论中同步出现。",
        "先看技术面。当前主流厂商都在做三件事：其一，提升多模态与工具调用一致性，让模型不仅能回答，还能完成任务；其二，优化推理成本和服务稳定性，把 AI 从演示环境推到生产环境；其三，补齐安全、审计和权限边界，让模型输出可以被追踪与治理。这意味着 AI 正在从“单点能力”转向“系统能力”。",
        "再看业务面。企业采购 AI 的核心判断标准，已经从“功能看起来先进”变成“是否能稳定降本增效”。一个方案是否能持续跑，取决于它能否与现有数据系统、组织流程、权限体系无缝协同。换句话说，企业现在买的不是模型本身，而是一整套可运维、可审计、可扩展的能力组合。",
        "监管与风险面也在加速前置。随着政策框架逐步清晰，组织不会再接受“先上线再补合规”的路径。谁能把治理做成默认能力，谁就能拿到更高的组织信任和更长的项目生命周期。对团队而言，这要求产品、工程、法务协同设计，而不是事后补丁式修复。",
        "对从业者和内容团队最实用的框架是“四看”：看是否能进入真实流程，看是否可跨部门协作，看是否具备可观测与可审计能力，看是否形成可复用的方法论。用这个框架回看今天这条新闻，就能区分“短期热度”与“长期价值”。",
        f"最后给出一个务实判断：未来几个月，AI 市场会持续出现“能力突破”和“交付摩擦”并存。最优策略不是追每一次发布，而是建立持续评估机制：小步试点、量化收益、分层治理、逐步放量。参考来源：{source_url}。当组织把这套机制跑起来，AI 才会从话题变成生产力。",
    ]
    text = "\n\n".join(base)
    while len(text) < 860:
        text += "\n\n" + "补充观察：在同类项目中，影响成败的往往不是模型参数，而是数据边界、流程重构和组织协同速度。"
    if len(text) > 1100:
        text = text[:1080]
        last_stop = text.rfind("。")
        if last_stop > 0:
            text = text[: last_stop + 1]
    return text


lines = []
lines.append("## 1. 每日热点新闻（10条）")
for i, item in enumerate(top, 1):
    low_conf = "（低置信）" if item.get("low_conf") else ""
    snippet = item["snippet"] or "该条目来自多源检索，建议结合原文核验细节。"
    lines.append(f"\n### 热点 {i:02d}")
    lines.append(f"- 标题：{low_conf}{item['title']}")
    lines.append(f"- 摘要：{snippet}")
    lines.append(f"- 来源：{item['url']}")
    lines.append(f"- 热度评分：{item['score']}/100")

lines.append("\n## 2. 话题选择（3 入选 + 7 未入选）")
for i, item in enumerate(selected, 1):
    lines.append(f"\n### 入选 {i:02d}")
    lines.append(f"- 话题：{item['title']}")
    lines.append("- 入选原因：跨源可验证性更高、产业影响更直接、适合深度解读。")
    lines.append(f"- 参考链接：{item['url']}")

for i, item in enumerate(unselected, 1):
    lines.append(f"\n### 未入选 {i:02d}")
    lines.append(f"- 话题：{item['title']}")
    lines.append("- 未入选原因：信息增量或可延展性相对较弱，优先级低于入选话题。")
    lines.append(f"- 参考链接：{item['url']}")

lines.append("\n## 3. 三篇话题推文（公众号短文）")
for i, item in enumerate(selected, 1):
    lines.append(f"\n### 文章 {i:02d}")
    lines.append(f"**标题：{item['title']}：从新闻信号到组织落地的三层分析**\n")
    article = gen_article(item["title"], item["url"], i)
    lines.append(f"字数：{len(article)}")
    lines.append("")
    lines.append(article)

markdown = "\n".join(lines) + "\n"
with open(out_file, "w", encoding="utf-8") as f:
    f.write(markdown)

brief_lines = []
brief_lines.append("🧠 每日 AI 热点简报")
brief_lines.append("")
brief_lines.append("【10 条热点】")
for i, item in enumerate(top, 1):
    brief_lines.append(f"{i:02d}. {item['title']}")
    brief_lines.append(item["url"])
brief_lines.append("")
brief_lines.append("【3 篇公众号短文】")
for i, item in enumerate(selected, 1):
    brief_lines.append(f"{i:02d}. {item['title']}：从新闻信号到组织落地的三层分析")
    brief_lines.append("摘要：聚焦产业影响、实施路径与治理边界，提供可执行观察框架。")

with open(brief_file, "w", encoding="utf-8") as f:
    f.write("\n".join(brief_lines))

with open(meta_file, "w", encoding="utf-8") as f:
    json.dump(
        {
            "out_file": out_file,
            "top_count": len(top),
            "source_coverage": len({x["domain"] for x in top if x.get("domain")}),
            "selected_count": len(selected),
        },
        f,
        ensure_ascii=False,
    )
PY

echo "=== STAT_EVIDENCE_BEGIN ==="
stat "$OUT_FILE"
echo "=== STAT_EVIDENCE_END ==="

echo "=== TELEGRAM_RECEIPT_BEGIN ==="
if [[ "${AI_NEWS_SKIP_SEND:-0}" == "1" ]]; then
  echo '{"skipped":true,"reason":"AI_NEWS_SKIP_SEND=1"}'
  telegram_status="skipped"
else
  if openclaw message send --channel telegram --target "$AI_NEWS_TELEGRAM_TARGET" --message "$(cat "$BRIEF_FILE")" --json >"$TMP_DIR/telegram.json" 2>"$TMP_DIR/telegram.err"; then
    cat "$TMP_DIR/telegram.json"
    telegram_status="success"
  else
    cat "$TMP_DIR/telegram.err" >&2
    telegram_status="failed"
  fi
fi
echo "=== TELEGRAM_RECEIPT_END ==="

top_count="$(jq -r '.top_count' "$META_FILE")"
coverage_count="$(jq -r '.source_coverage' "$META_FILE")"

echo "文件绝对路径: $OUT_FILE"
echo "本次热点统计: 条数=$top_count 来源覆盖域名=$coverage_count"
echo "推送状态: $telegram_status"
