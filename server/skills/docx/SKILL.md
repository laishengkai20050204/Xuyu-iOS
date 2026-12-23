---
name: docx
description: 创建、精修、审阅 Word(.docx) 文档（含中文排版、修订批注与视觉自检）
aliases: word, doc
requires_full: true
---

## 环境与快捷工具
- Python 解释器：`{{VENV_PYTHON}}`（已预装 `python-docx`、`lxml`、`markitdown`、`matplotlib`、`Pillow`）
- Node 库：`NODE_PATH={{OFFICE_NODE_PATH}} node`（已预装 `docx`）
- 系统命令行：`soffice`（LibreOffice 7.3）、`pandoc`、`pdftoppm`
- 统一验收工具：`{{OFFICE_TOOL}}`
- 中文字体（已安装，LibreOffice 可完美渲染）：优先 **`Noto Sans CJK SC`**（现代报告/方案）或 **`Noto Serif CJK SC`**（论文/正式公文），英文字体可搭配 `Calibri` / `Times New Roman` / `Noto Sans`。

## 一、读取或审阅现有 `.docx`
1. 提取文本与结构：
   ```bash
   {{OFFICE_TOOL}} extract "<input.docx>"
   ```
2. 需要查看排版、页眉页脚、图表或批注外观时，先渲染缩略图：
   ```bash
   {{OFFICE_TOOL}} render "<input.docx>" "<scratch>/preview" --grid --dpi 140
   ```
   再用读图工具检查 `<scratch>/preview/grid.png`。

## 二、从零创建高质量 `.docx`
- **极速高质量路线（推荐用于报告、方案、技术文档、论文草稿）**：先写好规范 Markdown，直接套用内置中文极简三线表母版一键生成：
  ```bash
  pandoc "<scratch>/draft.md" --reference-doc="{{SKILL_DIR}}/templates/reference.docx" -o "<outbox>/output.docx"
  ```
  母版已预置 A4 页边距、`Noto Sans CJK SC` 中文字体、H1 底线与防孤立标题、极简三线表样式、灰底引用/代码块与居中动态页码。
- **精细定制路线（复杂合并单元格、多栏、自定义封面或图表混排）**：使用 `{{VENV_PYTHON}}` + `python-docx`（或 Node `docx`）。
- **必须遵守的排版与中文规范**：
  1. **显式设置中文字体（East Asia Font）**：在 `python-docx` 中仅设 `font.name` 在中文环境下容易失效，必须同时设 `rFonts` 的 `w:eastAsia` 为 `Noto Sans CJK SC` 或 `Noto Serif CJK SC`：
     ```python
     from docx.oxml.ns import qn
     style = doc.styles["Normal"]
     style.font.name = "Noto Sans CJK SC"
     style._element.rPr.rFonts.set(qn("w:eastAsia"), "Noto Sans CJK SC")
     ```
  2. **页面与间距**：默认 A4（210×297 mm），上下左右边距 ≥ 2.0 cm；正文 10.5pt–11pt，1.25–1.4 倍行距，段后 6pt；标题启用 `paragraph_format.keep_with_next = True` 防止孤立标题落在页底。
  3. **克制高级的视觉层级**：主色统一用深石墨 `#18181B` / 静谧蓝灰 `#273449`，辅助文字 `#52525B`，表格表头浅灰 `#F4F4F5` 加粗、细灰边框 `#D4D4D8`、单元格设置上下左右内边距（避免文字贴线），长表设置 `w:tblHeader`（跨页重复表头）与 `w:cantSplit`（防止单行被拆断到两页）。
  4. **页眉页脚与页码**：正式报告/论文在页脚插入动态 `PAGE` / `NUMPAGES` 域代码，首页可按需设 `different_first_page_header_footer = True`。
  5. **数据图表**：用 `matplotlib` 生成 300 DPI 高清 PNG（设置 `rcParams['font.sans-serif'] = ['Noto Sans CJK SC']` 防中文方块）后再插入文档。

## 三、精修已有 `.docx`（修订模式 Track Changes / 批注）
当用户要求“审阅合同/论文并保留修改痕迹（红线修订）”或直接修改复杂模板时，不要用 `python-docx` 覆盖破坏原有格式，请走 OOXML 解包流程：
1. 解包并格式化 XML：
   ```bash
   {{OFFICE_TOOL}} unpack "<input.docx>" "<scratch>/unpacked"
   ```
2. 编辑 `<scratch>/unpacked/word/document.xml`：
   - 插入内容使用 `<w:ins w:id="..." w:author="Xuyu" w:date="YYYY-MM-DDTHH:MM:SSZ"><w:r>...</w:r></w:ins>`
   - 删除内容使用 `<w:del w:id="..." w:author="Xuyu" w:date="YYYY-MM-DDTHH:MM:SSZ"><w:r><w:delText>...</w:delText></w:r></w:del>`
   - 修改已有文本时保留原有 `<w:rPr>` 格式节点。
3. XML 校验并重新打包（内置 `lxml` 校验，XML 语法有误会立即报错）：
   ```bash
   {{OFFICE_TOOL}} pack "<scratch>/unpacked" "<outbox>/revised.docx"
   ```

## 四、强制视觉验收与交付
1. 交付前**必须**执行渲染检查：
   ```bash
   {{OFFICE_TOOL}} render "<outbox>/output.docx" "<scratch>/verify" --grid --dpi 140
   ```
2. 用读图能力查看 `<scratch>/verify/grid.png`（页数多时抽查关键单页 `page-1.png` 等），确认：无中文乱码方块、无表格撑爆/重叠、无孤立标题断页、页边距与层级美观。若发现问题，修复后重新渲染确认。
3. 调用 `emit_artifact(file_path="<outbox>/output.docx", title="...")` 交付最终 `.docx`（若用户需要同时看 PDF，可一并调用 `to-pdf` 交付）。
