---
name: xlsx
description: 创建、分析、精修 Excel(.xlsx) 电子表格（强制动态公式、LibreOffice 重算与零错误校验）
aliases: excel, xls, spreadsheet
requires_full: true
---

## 环境与快捷工具
- Python 解释器：`{{VENV_PYTHON}}`（已预装 `openpyxl`、`markitdown`、`matplotlib`、`Pillow`）
- 统一验收与公式重算工具：`{{OFFICE_TOOL}}`
- 字体：统一使用 `Noto Sans CJK SC` 或 `Arial`，确保中文在 LibreOffice 与 Excel 中显示一致。

## 一、读取与分析现有 `.xlsx`
1. 快速查看结构与数据：
   ```bash
   {{OFFICE_TOOL}} extract "<input.xlsx>"
   ```
2. 复杂分析请写短脚本用 `openpyxl.load_workbook(path, data_only=True)` 读计算结果，配合 `data_only=False` 检查原始公式。

## 二、创建/编辑 `.xlsx` 核心规范
1. **公式优先铁律（严禁硬编码计算结果）**：
   - 凡是合计、均值、同比/环比、占比、汇总、条件统计、排名等衍生列/行，**必须写入标准 Excel 公式**（如 `=SUM(B2:B20)`、`=AVERAGE(...)`、`=IFERROR((C2-B2)/B2, 0)`、`=SUMIF(...)`、`=XLOOKUP` 避免兼容问题请优先用 `INDEX/MATCH` 或 `VLOOKUP`），绝不能在 Python 里算完直接填死数字！
   - 所有可能除以 0 或查不到值的公式必须包裹 `IFERROR(..., 0)` 或 `IFERROR(..., "-")`。
2. **清晰的视觉与数字规范**：
   - **数字格式**：金额 `#,##0.00` 或 `¥#,##0.00`、整数 `#,##0`、百分比 `0.0%`、日期 `yyyy-mm-dd`。
   - **配色克制**：表头深石板灰 `#1E293B` 白字加粗（或浅灰 `#F1F5F9` 深字加粗），合计行浅灰底 + 上细下双边框，斑马纹极淡 `#FAFAFA`，硬编码假设/输入参数单元格可用温和蓝色字体 `#1D4ED8` 区分，公式单元格保持深黑 `#111827`。
   - **列宽与行高**：必须按内容自动计算列宽，**中文字符按 2.1 个英文字符宽度折算**再额外加 4 字符留白，严禁出现 `###` 截断！首行表头设高 24–28pt、数据行 20–22pt、开启 `wrap_text=True`。
   - **冻结窗格与打印设置**：设置 `ws.freeze_panes = "A2"`（或对应数据首行），设置横向打印自适应一页宽（`fitToWidth = 1`, `fitToHeight = 0`, `pageSetUpPr.fitToPage = True`），避免导出 PDF 时表格被横切。
3. **图表**：可用 `openpyxl.chart`（`BarChart` / `LineChart` / `PieChart`）把原生可编辑图表放在数据区右侧或独立「图表汇总」Sheet，不遮挡数据单元格。

## 三、强制公式重算、零错误审计与视觉验收
1. 生成或修改完 `.xlsx` 后，**必须**执行 LibreOffice 公式重算并扫描错误（`--in-place` 会把 LibreOffice 计算出的缓存值回写进文件，确保手机 `QuickLook` 预览时直接显示正确数值而不是空白或 0）：
   ```bash
   {{OFFICE_TOOL}} recalc-xlsx "<outbox>/output.xlsx" --in-place
   ```
2. 检查返回的 JSON：必须满足 **`"ok": true` 且 `"error_count": 0`**。一旦发现任何 `#REF!`、`#DIV/0!`、`#VALUE!`、`#NAME?`、`#N/A`、`#NUM!` 或 `Err:`，必须定位修复公式并重新 `recalc-xlsx` 直到零错误。
3. 执行视觉渲染确认无 `###`、无列宽裁切、无图表遮挡：
   ```bash
   {{OFFICE_TOOL}} render "<outbox>/output.xlsx" "<scratch>/verify" --grid --dpi 140
   ```
   用读图工具检查 `<scratch>/verify/grid.png`。
4. 调用 `emit_artifact(file_path="<outbox>/output.xlsx", title="...")` 交付文件。
