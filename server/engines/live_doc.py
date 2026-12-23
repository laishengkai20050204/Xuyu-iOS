"""絮语活文档（Xuyu Docs）解析、构建与一键导出（Word / PDF / Markdown）引擎。

让智能体通过 `emit_doc` 交付原生可交互活文档：
- 自动将 Markdown 拆分为带稳定 ID 的段落/章节块（heading / paragraph / list / quote / code / table / divider）；
- 支持用户在 iOS 端按段留批注（annotations）与轻编辑（edits），并一键唤醒 AI 原地升级（content_rev 递增）；
- 支持服务端一键导出套用精美中文母版（reference.docx）的正式 `.docx`、`.pdf` 或 `.md` 文件。
"""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import uuid
from pathlib import Path
from typing import Any

from .skills import get_builtin_skills_dir

MAX_DOC_CHARS = 120_000
MAX_DOC_BLOCKS = 320

_HEADING_RE = re.compile(r"^(#{1,4})\s+(.+?)\s*#*\s*$")
_FENCE_RE = re.compile(r"^```([A-Za-z0-9_+-]*)\s*$")
_DIVIDER_RE = re.compile(r"^\s*(?:---+|\*\*\*+|___+)\s*$")
_LIST_RE = re.compile(r"^\s*(?:[-*+]|\d+[.)])\s+")


def parse_markdown_blocks(markdown: str) -> list[dict[str, Any]]:
    """将 Markdown 文本解析为结构化段落块，供移动端按段阅读、批注与轻编辑。"""
    lines = (markdown or "").replace("\r\n", "\n").replace("\r", "\n").split("\n")
    blocks: list[dict[str, Any]] = []
    n = len(lines)
    i = 0

    def push(kind: str, text: str, raw: str, **extra: Any) -> None:
        if len(blocks) >= MAX_DOC_BLOCKS:
            return
        item: dict[str, Any] = {
            "id": f"b_{len(blocks) + 1}",
            "kind": kind,
            "text": text,
            "raw": raw,
        }
        item.update(extra)
        blocks.append(item)

    while i < n and len(blocks) < MAX_DOC_BLOCKS:
        line = lines[i]
        stripped = line.strip()
        if not stripped:
            i += 1
            continue

        # 1. 代码块
        fm = _FENCE_RE.match(stripped)
        if fm:
            lang = fm.group(1).strip()
            code_lines: list[str] = []
            raw_lines = [line]
            i += 1
            while i < n:
                raw_lines.append(lines[i])
                if lines[i].strip().startswith("```"):
                    i += 1
                    break
                code_lines.append(lines[i])
                i += 1
            push("code", "\n".join(code_lines), "\n".join(raw_lines), lang=lang)
            continue

        # 2. 标题 H1-H4
        hm = _HEADING_RE.match(stripped)
        if hm:
            lvl = len(hm.group(1))
            txt = hm.group(2).strip()
            push("heading", txt, stripped, level=lvl)
            i += 1
            continue

        # 3. 分割线
        if _DIVIDER_RE.match(stripped):
            push("divider", "", "---")
            i += 1
            continue

        # 4. 表格（含至少两行 `|` 且第二行为分隔线）
        if "|" in stripped and i + 1 < n and "|" in lines[i + 1] and re.search(r"---", lines[i + 1]):
            t_lines = [lines[i]]
            i += 1
            while i < n and lines[i].strip() and "|" in lines[i]:
                t_lines.append(lines[i])
                i += 1
            raw_tbl = "\n".join(t_lines)
            push("table", raw_tbl, raw_tbl)
            continue

        # 5. 引用块
        if stripped.startswith(">"):
            q_raw: list[str] = []
            q_clean: list[str] = []
            while i < n and lines[i].strip().startswith(">"):
                q_raw.append(lines[i])
                q_clean.append(re.sub(r"^\s*>\s?", "", lines[i]))
                i += 1
            push("quote", "\n".join(q_clean).strip(), "\n".join(q_raw))
            continue

        # 6. 列表块
        if _LIST_RE.match(line):
            l_lines = [line]
            i += 1
            while i < n:
                cur = lines[i]
                if not cur.strip():
                    break
                if _LIST_RE.match(cur) or cur.startswith("  ") or cur.startswith("\t"):
                    l_lines.append(cur)
                    i += 1
                else:
                    break
            raw_list = "\n".join(l_lines)
            push("list", raw_list, raw_list)
            continue

        # 7. 普通段落（合并连续非空普通行）
        p_lines = [line]
        i += 1
        while i < n:
            nxt = lines[i]
            ns = nxt.strip()
            if (
                not ns
                or _FENCE_RE.match(ns)
                or _HEADING_RE.match(ns)
                or _DIVIDER_RE.match(ns)
                or ns.startswith(">")
                or _LIST_RE.match(nxt)
                or ("|" in ns and i + 1 < n and "|" in lines[i + 1] and "---" in lines[i + 1])
            ):
                break
            p_lines.append(nxt)
            i += 1
        raw_p = "\n".join(p_lines).strip()
        push("paragraph", raw_p, raw_p)

    return blocks


def _doc_metrics(markdown: str, blocks: list[dict[str, Any]]) -> tuple[int, int]:
    """统计中文/英文混合字数与章节数。"""
    plain = re.sub(r"```[\s\S]*?```", " ", markdown or "")
    plain = re.sub(r"[#*_`>\[\]\(\)|~-]+", " ", plain)
    cjk = len(re.findall(r"[\u4e00-\u9fff]", plain))
    words = len(re.findall(r"[A-Za-z0-9]+", plain))
    sections = sum(1 for b in blocks if b.get("kind") == "heading")
    return cjk + words, sections


def build_live_doc_card(
    *,
    title: str = "未命名文档",
    markdown: str = "",
    description: str = "",
    scope: str = "session",
    artifact_id: str = "",
) -> tuple[dict | None, str]:
    """校验并构造絮语活文档卡片（type='doc', mode='synced'）。"""
    clean_title = (title or "未命名文档").strip()[:80] or "未命名文档"
    desc = (description or "").strip()[:240]
    md = (markdown or "").strip()
    if not md:
        return None, "创建活文档失败：markdown 正文不能为空。"
    if len(md) > MAX_DOC_CHARS:
        md = md[:MAX_DOC_CHARS] + "\n\n…（超出单篇上限已截断）"

    c_scope = (scope or "session").strip().lower()
    target_aid = (artifact_id or "").strip()
    if c_scope not in ("session", "account"):
        c_scope = "session"

    blocks = parse_markdown_blocks(md)
    if not blocks:
        return None, "创建活文档失败：未解析到有效文档内容。"

    word_count, section_count = _doc_metrics(md, blocks)
    doc_payload = {
        "markdown": md,
        "blocks": blocks,
        "word_count": word_count,
        "section_count": section_count,
        "version": 1,
    }
    card = {
        "id": target_aid or ("d_" + uuid.uuid4().hex[:10]),
        "type": "doc",
        "mode": "synced",
        "scope": c_scope,
        "status": "open",
        "title": clean_title,
        "description": desc or None,
        "items": [],
        "doc": doc_payload,
        "state": {"edits": {}, "annotations": []},
        "state_rev": 1,
        "content_rev": 1,
    }
    note = (
        "已原地修订活文档"
        if target_aid
        else ("已发布到账号工作台活文档" if c_scope == "account" else "已生成絮语活文档")
    )
    return card, f"{note}「{clean_title}」（id={card['id']}，约 {word_count} 字，{len(blocks)} 个段落块）。"


def compose_effective_markdown(spec: dict[str, Any], state: dict[str, Any], title: str = "") -> str:
    """将活文档原始段落块与用户在端侧的手动编辑合并为最新 Markdown。"""
    doc_obj = spec.get("doc") if isinstance(spec.get("doc"), dict) else spec
    blocks = doc_obj.get("blocks") if isinstance(doc_obj, dict) else None
    edits = state.get("edits") if isinstance(state, dict) and isinstance(state.get("edits"), dict) else {}

    if isinstance(blocks, list) and blocks:
        parts: list[str] = []
        for b in blocks:
            if not isinstance(b, dict):
                continue
            bid = str(b.get("id") or "")
            raw = str(b.get("raw") or b.get("text") or "")
            if bid and bid in edits and isinstance(edits[bid], str):
                edited = edits[bid].strip()
                if b.get("kind") == "heading" and not edited.startswith("#"):
                    lvl = max(1, min(int(b.get("level") or 2), 4))
                    raw = ("#" * lvl) + " " + edited
                elif b.get("kind") == "quote" and not edited.startswith(">"):
                    raw = "\n".join("> " + ln for ln in edited.splitlines())
                else:
                    raw = edited
            if raw.strip():
                parts.append(raw.strip())
        md = "\n\n".join(parts)
    else:
        md = str((doc_obj or {}).get("markdown") or "").strip()

    clean_title = (title or "").strip()
    if clean_title and not re.match(r"^\s*#\s+", md):
        md = f"# {clean_title}\n\n{md}"
    return md


def _safe_export_stem(title: str) -> str:
    stem = re.sub(r"[\\/:*?\"<>|\r\n]+", "_", (title or "xuyu_doc").strip()).strip("._ ")
    return (stem or "xuyu_doc")[:64]


def export_live_doc(title: str, markdown: str, fmt: str = "docx") -> tuple[bytes, str, str]:
    """将活文档 Markdown 一键导出为精美中文 Word(.docx) / PDF(.pdf) / Markdown(.md)。"""
    fmt_clean = (fmt or "docx").strip().lower()
    stem = _safe_export_stem(title)
    if fmt_clean in ("md", "markdown"):
        return (markdown + "\n").encode("utf-8"), "text/markdown; charset=utf-8", f"{stem}.md"

    if fmt_clean not in ("docx", "pdf"):
        raise ValueError("不支持的导出格式（仅支持 docx、pdf、md）。")

    ref_docx = Path(get_builtin_skills_dir()) / "docx" / "templates" / "reference.docx"

    with tempfile.TemporaryDirectory(prefix="xuyu-export-") as td:
        td_path = Path(td)
        md_file = td_path / "doc.md"
        docx_file = td_path / "doc.docx"
        md_file.write_text(markdown, encoding="utf-8")

        pandoc_cmd = ["pandoc", str(md_file), "-f", "markdown+pipe_tables+strikeout+task_lists", "-o", str(docx_file)]
        if ref_docx.is_file():
            pandoc_cmd.insert(2, f"--reference-doc={ref_docx}")
        res = subprocess.run(pandoc_cmd, capture_output=True, text=True, timeout=60)
        if res.returncode != 0 or not docx_file.is_file():
            raise RuntimeError(f"Pandoc 导出 Word 失败：{res.stderr.strip() or res.stdout.strip()}")

        if fmt_clean == "docx":
            return (
                docx_file.read_bytes(),
                "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                f"{stem}.docx",
            )

        # PDF：借助独立临时 profile 的无头 LibreOffice 将精美 Word 渲染为 PDF
        prof_dir = td_path / "lo_prof"
        prof_dir.mkdir(exist_ok=True)
        lo_cmd = [
            "soffice",
            "--headless",
            "--nologo",
            "--nodefault",
            "--norestore",
            "--nolockcheck",
            f"-env:UserInstallation=file://{prof_dir}",
            "--convert-to",
            "pdf",
            "--outdir",
            str(td_path),
            str(docx_file),
        ]
        res_pdf = subprocess.run(lo_cmd, capture_output=True, text=True, timeout=120)
        pdf_file = td_path / "doc.pdf"
        if res_pdf.returncode != 0 or not pdf_file.is_file():
            raise RuntimeError(f"LibreOffice 导出 PDF 失败：{res_pdf.stderr.strip() or res_pdf.stdout.strip()}")
        return pdf_file.read_bytes(), "application/pdf", f"{stem}.pdf"
