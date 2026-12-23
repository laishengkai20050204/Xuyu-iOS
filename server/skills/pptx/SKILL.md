---
name: pptx
description: 设计制作与模板修改 PowerPoint(.pptx) 演示文稿（极简高质感排版与逐页视觉验收）
aliases: ppt, slides, deck
requires_full: true
---

## 环境与快捷工具
- **从零新建首选 Node `pptxgenjs`**：
  ```bash
  NODE_PATH={{OFFICE_NODE_PATH}} node "<scratch>/build_deck.js"
  ```
- **修改已有 `.pptx` 模板首选 Python `python-pptx`**：`{{VENV_PYTHON}}`（已预装 `python-pptx`、`matplotlib`、`Pillow`、`markitdown`）
- 统一视觉验收工具：`{{OFFICE_TOOL}}`
- 推荐字体：统一使用 **`Noto Sans CJK SC`**（与英文字体搭配清晰现代，LibreOffice 渲染零错位）。

## 一、审阅或基于现有模板修改 `.pptx`
1. 提取文本与现有页面布局：
   ```bash
   {{OFFICE_TOOL}} extract "<input.pptx>"
   {{OFFICE_TOOL}} render "<input.pptx>" "<scratch>/tpl_preview" --grid --dpi 130
   ```
2. 用读图工具看 `<scratch>/tpl_preview/grid.png`，确认每页占位符位置后再用 `python-pptx` 修改文本/表格/图片（保留原母版与样式，尽量不要删除整个文本框重写）。

## 二、从零设计高质感 16:9 演示文稿（`pptxgenjs`）
画布固定宽屏 16:9（`pres.layout = 'LAYOUT_16x9'`，即 `10" × 5.625"`），严格执行**去文字墙、高留白、强层级**原则：
1. **克制色板（每套 PPT 最多 1 主色 + 1 强调色 + 中性黑白灰）**：
   - 默认推荐「极简曜石/暖白商务风」：深色封面 `#111214` 配白字 `#F8FAFC`，内容页浅底 `#FAF9F7` / `#FFFFFF`、主文字 `#18181B`、副文字 `#64748B`、卡片浅底 `#F4F4F5` + 极细边框 `#E4E4E7`，点缀色克制选用单色（如深海蓝 `#1D4ED8` 或墨绿 `#0F766E`）。
2. **版式多样性（禁止每页都是纯列表）**：
   - 封面页（大标题 + 副标题 + 日期/汇报人 + 极简几何装饰线）
   - 结论/KPI 指标页（3–4 个大号等宽数字卡片 + 简短解读）
   - 左右双栏对比页（痛点 vs 方案、现状 vs 目标）
   - 图表洞察页（左侧 `matplotlib` 300 DPI 透明/浅底高清图表，右侧 3 条精炼结论）
   - 流程/路线图页（3–4 步横向阶段卡片）
   - 结尾总结页（核心 3 点行动项）
3. **防溢出与防重叠硬规矩**：
   - 四周安全边距 ≥ `0.55"`；页眉标题区 `y: 0.35"–1.05"`，内容区 `y: 1.25"–5.05"`，页脚页码 `y: 5.20"`。
   - 字号层级明确：封面主标题 36–40pt、单页标题 22–26pt 加粗、卡片小标题 14–16pt 加粗、正文 12–14pt、注释/页码 9–10pt；**单页文字严格精炼，绝不塞满整段散文**。
   - 文本框务必设置 `valign: 'top'`、`breakLine: true` 与合理 `margin`，留出 15–20% 高度余量防中文换行撑出边框。

## 三、强制逐页视觉验收与交付
1. 生成 `.pptx` 后**必须**渲染缩略图总览（超过 8 页可适当调 `--max-pages`）：
   ```bash
   {{OFFICE_TOOL}} render "<outbox>/deck.pptx" "<scratch>/verify" --grid --cols 2 --dpi 140 --max-pages 20
   ```
2. 用读图能力仔细检查 `<scratch>/verify/grid.png`（疑似拥挤的页面单独打开对应 `page-N.png` 放大看），重点排查：
   - 文字是否溢出卡片/贴边/互相重叠；
   - 中文是否正常显示无乱码方块；
   - 视觉留白是否舒适、对齐是否工整。
   发现任何瑕疵必须调整坐标/字号后重新生成并再次验收。
3. 调用 `emit_artifact(file_path="<outbox>/deck.pptx", title="...")` 交付可编辑 `.pptx`（如用户需要分享阅读，可附带导出 `.pdf`）。
