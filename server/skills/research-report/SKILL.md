---
name: research-report
description: 撰写结构化数据研报与深度分析报告（统一极简图表、多维指标与一键导出 Word/PDF）
aliases: report, 研报, 分析报告
requires_full: true
---

## 核心原则
做研报、复盘报告或课题分析时，绝不堆砌空泛形容词——用**结论先行、数据说话、克制图表、清晰动作**的咨询级结构交付。

## 一、标准研报骨架
1. **执行摘要（Executive Summary）**：用 3 条以内加粗结论讲透核心发现与建议，先给结论再展开。
2. **核心指标一览**：用精炼对比表或量化区间呈现关键指标（现状 / 基准 / 变化幅度 / 结论）。
3. **分维度深度拆解**：每个章节聚焦一个核心判断（标题即观点，如“二、延迟下降 30% 主要来自批处理队列优化”），配图表或三线表支撑。
4. **风险、边界与下一步行动**：明确前提假设、潜在风险与可落地的分阶段行动清单。

## 二、极简曜石风格 Matplotlib 图表规范（300 DPI + 零中文乱码）
生成插图时统一使用 `{{VENV_PYTHON}}` 与如下配色基线：
```python
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

plt.rcParams["font.sans-serif"] = ["Noto Sans CJK SC", "WenQuanYi Zen Hei"]
plt.rcParams["axes.unicode_minus"] = False

PALETTE = ["#18181B", "#2563EB", "#64748B", "#0F766E", "#D97706"]  # 石墨黑 / 深海蓝 / 石板灰 / 墨绿 / 琥珀
fig, ax = plt.subplots(figsize=(7.2, 4.0), dpi=300)
fig.patch.set_facecolor("white")
ax.set_facecolor("white")
for sp in ("top", "right"):
    ax.spines[sp].set_visible(False)
ax.spines["left"].set_color("#D4D4D8")
ax.spines["bottom"].set_color("#D4D4D8")
ax.grid(axis="y", linestyle="--", linewidth=0.6, color="#E4E4E7", alpha=0.9)
ax.set_axisbelow(True)
```
- 图表标题左对齐加粗，附带副标题或单位说明；
- 关键极值或转折点加简洁数据标注，避免图例遮挡曲线。

## 三、交付形式选择
- **草稿/需反复打磨的报告**：优先调用 `emit_doc` 交付「絮语活文档」，方便用户在手机上按段留批注改稿，满意后在 App 内一键导出正式 Word/PDF。
- **直接要求正式 Word/PDF 成品（含高清 matplotlib 图表）**：
  1. 用 `python-docx` 或 `pandoc --reference-doc="{{SKILLS_DIR}}/docx/templates/reference.docx"` 生成 `.docx`（若需 PDF 再用 `{{OFFICE_TOOL}} to-pdf` 转换）；
  2. 必须运行 `{{OFFICE_TOOL}} render "<outbox>/report.docx" "<scratch>/verify" --grid --dpi 140` 视觉检查无中文乱码与排版截断；
  3. 调用 `emit_artifact` 交付最终文件。
