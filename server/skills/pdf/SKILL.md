---
name: pdf
description: 提取、合并、拆分、填表与高质量生成 PDF 文档（含中文渲染与逐页视觉验收）
aliases: portable-document
requires_full: true
---

## 环境与快捷工具
- Python 解释器：`{{VENV_PYTHON}}`（已预装 `pypdf`、`pdfplumber`、`reportlab`、`Pillow`、`matplotlib`）
- 系统命令行：`pdftotext`、`pdfinfo`、`pdftoppm`、`soffice`、`pandoc`
- 统一处理与验收工具：`{{OFFICE_TOOL}}`

## 一、读取、提取与分析 PDF
1. **提取文字与基础结构**：
   ```bash
   {{OFFICE_TOOL}} extract "<input.pdf>"
   ```
2. **提取复杂表格**：用 `{{VENV_PYTHON}}` 配合 `pdfplumber` 的 `page.extract_tables()` 精准提取行列数据。
3. **扫描件 / 图表 / 公式密集 PDF**：如果提取文字为空或含大量图表/排版公式，直接转成页面图片后用多模态视觉阅读：
   ```bash
   {{OFFICE_TOOL}} render "<input.pdf>" "<scratch>/pages" --dpi 150 --max-pages 12
   ```

## 二、合并、拆分、旋转、水印与填表（`pypdf`）
- 使用 `pypdf.PdfReader` / `PdfWriter` 完成页面合并、范围提取、旋转、合并水印页。
- 填写 AcroForm 表单：先用 `reader.get_fields()` 列出所有字段名与类型，再通过 `writer.update_page_form_field_values(page, {...})` 填入，并渲染页面图片检查字段是否正常显示、未被遮挡。

## 三、生成高质量中文 PDF（两条最稳路线）
1. **推荐路线 A（复杂排版/报告/简历/带图表文档）**：先用 HTML+CSS 或 `python-docx` 排版（显式指定 `Noto Sans CJK SC` / `Noto Serif CJK SC` 字体与 `@page { size: A4; margin: 18mm; }`），再通过 LibreOffice 无头转换：
   ```bash
   {{OFFICE_TOOL}} to-pdf "<scratch>/doc.docx" "<outbox>"
   ```
2. **推荐路线 B（编程精确绘图/凭证/表格单据，使用 `reportlab`）**：
   - 注意：Linux 上 `NotoSansCJK-*.ttc` 是 OpenType CFF 格式，ReportLab `TTFont` 不支持，**在 ReportLab 中请注册 TrueType 中文字体 `/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc`（`subfontIndex=0`）**：
     ```python
     from reportlab.pdfbase import pdfmetrics
     from reportlab.pdfbase.ttfonts import TTFont
     pdfmetrics.registerFont(TTFont("CJK", "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc", subfontIndex=0))
     ```

## 四、强制视觉验收与交付
1. 生成或修改完 PDF 后，**必须**渲染检查：
   ```bash
   {{OFFICE_TOOL}} render "<outbox>/output.pdf" "<scratch>/verify" --grid --dpi 140
   ```
2. 用读图能力查看 `<scratch>/verify/grid.png`，确认中文无方块乱码、表格和图表无截断、分页自然合理。
3. 调用 `emit_artifact(file_path="<outbox>/output.pdf", title="...")` 交付文件。
