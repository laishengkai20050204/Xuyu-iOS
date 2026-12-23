#!/opt/xuyu-backend/venv/bin/python
"""絮语统一 Office 文档处理与视觉验收工具（to-pdf / render / recalc-xlsx / extract / unpack / pack）。"""
from __future__ import annotations

import argparse
import glob
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile
import xml.dom.minidom as minidom
import zipfile
from pathlib import Path

EXCEL_ERRORS = ("#REF!", "#DIV/0!", "#VALUE!", "#NAME?", "#N/A", "#NUM!", "#NULL!", "Err:")


def _run_soffice(src: Path, out_dir: Path, convert_to: str, timeout: int = 120) -> Path:
    """使用独立临时 profile 运行无头 LibreOffice，避免并发锁冲突。"""
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="xuyu-lo-") as prof:
        cmd = [
            "soffice",
            "--headless",
            "--nologo",
            "--nodefault",
            "--norestore",
            "--nolockcheck",
            f"-env:UserInstallation=file://{prof}",
            "--convert-to",
            convert_to,
            "--outdir",
            str(out_dir),
            str(src),
        ]
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        if res.returncode != 0:
            raise RuntimeError(f"soffice 转换失败（rc={res.returncode}）：{res.stderr.strip() or res.stdout.strip()}")
    ext = convert_to.split(":", 1)[0]
    expected = out_dir / f"{src.stem}.{ext}"
    if not expected.is_file():
        cands = sorted(out_dir.glob(f"*.{ext}"), key=lambda p: p.stat().st_mtime, reverse=True)
        if not cands:
            raise RuntimeError(f"soffice 未生成预期输出文件（*.{ext}）")
        expected = cands[0]
    return expected


def cmd_to_pdf(args: argparse.Namespace) -> dict:
    src = Path(args.input).resolve()
    if not src.is_file():
        raise FileNotFoundError(f"输入文件不存在：{src}")
    out_dir = Path(args.out_dir).resolve()
    pdf_path = _run_soffice(src, out_dir, "pdf")
    return {"ok": True, "pdf": str(pdf_path), "size": pdf_path.stat().st_size}


def _build_contact_sheet(images: list[Path], dest: Path, cols: int = 2, thumb_w: int = 900) -> Path:
    from PIL import Image, ImageDraw

    opened = []
    for p in images:
        im = Image.open(p).convert("RGB")
        ratio = thumb_w / max(1, im.width)
        th = max(1, int(round(im.height * ratio)))
        opened.append((p.name, im.resize((thumb_w, th), Image.Resampling.LANCZOS)))

    cols = max(1, min(cols, len(opened)))
    rows = math.ceil(len(opened) / cols)
    pad = 24
    label_h = 32
    row_heights = []
    for r in range(rows):
        chunk = opened[r * cols : (r + 1) * cols]
        row_heights.append(max(im.height for _, im in chunk) + label_h)

    total_w = cols * thumb_w + (cols + 1) * pad
    total_h = sum(row_heights) + (rows + 1) * pad
    canvas = Image.new("RGB", (total_w, total_h), (242, 242, 244))
    draw = ImageDraw.Draw(canvas)

    y = pad
    for r in range(rows):
        chunk = opened[r * cols : (r + 1) * cols]
        for c, (name, im) in enumerate(chunk):
            x = pad + c * (thumb_w + pad)
            draw.rectangle([x - 1, y + label_h - 1, x + im.width, y + label_h + im.height], outline=(190, 190, 198), width=1)
            draw.text((x + 4, y + 6), f"Page {r * cols + c + 1} ({name})", fill=(40, 40, 45))
            canvas.paste(im, (x, y + label_h))
        y += row_heights[r] + pad

    canvas.save(dest, format="PNG", optimize=True)
    return dest


def cmd_render(args: argparse.Namespace) -> dict:
    src = Path(args.input).resolve()
    if not src.is_file():
        raise FileNotFoundError(f"输入文件不存在：{src}")
    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    if src.suffix.lower() == ".pdf":
        pdf_path = src
    else:
        pdf_path = _run_soffice(src, out_dir, "pdf")

    # 清理旧页图
    for old in glob.glob(str(out_dir / "page-*.png")):
        try:
            os.remove(old)
        except OSError:
            pass

    prefix = out_dir / "page"
    cmd = ["pdftoppm", "-png", "-r", str(args.dpi), "-f", "1", "-l", str(args.max_pages), str(pdf_path), str(prefix)]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    if res.returncode != 0:
        raise RuntimeError(f"pdftoppm 渲染失败：{res.stderr.strip()}")

    pages = sorted(out_dir.glob("page-*.png"))
    total_pages = len(pages)
    try:
        info = subprocess.check_output(["pdfinfo", str(pdf_path)], text=True, timeout=15)
        for line in info.splitlines():
            if line.lower().startswith("pages:"):
                total_pages = int(line.split(":", 1)[1].strip())
                break
    except Exception:
        pass

    result = {
        "ok": True,
        "pdf": str(pdf_path),
        "total_pages": total_pages,
        "rendered_pages": [str(p) for p in pages],
    }
    if args.grid and pages:
        grid_path = _build_contact_sheet(pages, out_dir / "grid.png", cols=args.cols)
        result["grid"] = str(grid_path)
    return result


def cmd_recalc_xlsx(args: argparse.Namespace) -> dict:
    import openpyxl

    src = Path(args.input).resolve()
    if not src.is_file():
        raise FileNotFoundError(f"输入表格不存在：{src}")

    with tempfile.TemporaryDirectory(prefix="xuyu-xlsx-") as td:
        recalced = _run_soffice(src, Path(td), "xlsx")
        if args.in_place:
            shutil.copy2(recalced, src)
            target = src
        else:
            target = recalced

        wb_val = openpyxl.load_workbook(target, data_only=True)
        wb_frm = openpyxl.load_workbook(target, data_only=False)

        errors = []
        sheets_summary = []
        total_formulas = 0
        for sname in wb_val.sheetnames:
            ws_v = wb_val[sname]
            ws_f = wb_frm[sname]
            f_cnt = 0
            for row in ws_f.iter_rows():
                for cell in row:
                    fv = cell.value
                    if isinstance(fv, str) and fv.startswith("="):
                        f_cnt += 1
                    vv = ws_v[cell.coordinate].value
                    if isinstance(vv, str):
                        sval = vv.strip()
                        if any(sval.startswith(err) or err in sval for err in EXCEL_ERRORS):
                            errors.append({
                                "sheet": sname,
                                "cell": cell.coordinate,
                                "value": sval,
                                "formula": fv if isinstance(fv, str) and fv.startswith("=") else None,
                            })
            total_formulas += f_cnt
            sheets_summary.append({
                "sheet": sname,
                "rows": ws_v.max_row,
                "cols": ws_v.max_column,
                "formulas": f_cnt,
            })

    return {
        "ok": len(errors) == 0,
        "file": str(src),
        "recalculated_in_place": bool(args.in_place),
        "total_formulas": total_formulas,
        "error_count": len(errors),
        "errors": errors[:50],
        "sheets": sheets_summary,
    }


def cmd_extract(args: argparse.Namespace) -> dict:
    src = Path(args.input).resolve()
    if not src.is_file():
        raise FileNotFoundError(f"输入文件不存在：{src}")
    ext = src.suffix.lower()
    text = ""

    if ext == ".pdf":
        import pdfplumber

        chunks = []
        with pdfplumber.open(src) as pdf:
            for i, page in enumerate(pdf.pages, 1):
                t = (page.extract_text() or "").strip()
                chunks.append(f"## Page {i}\n{t}")
        text = "\n\n".join(chunks)
    else:
        try:
            from markitdown import MarkItDown

            md = MarkItDown()
            res = md.convert(str(src))
            text = (res.text_content or "").strip()
        except Exception:
            if ext == ".docx":
                import docx

                d = docx.Document(str(src))
                text = "\n".join(p.text for p in d.paragraphs if p.text.strip())
            elif ext == ".pptx":
                from pptx import Presentation

                prs = Presentation(str(src))
                parts = []
                for idx, slide in enumerate(prs.slides, 1):
                    lines = [f"## Slide {idx}"]
                    for sh in slide.shapes:
                        if sh.has_text_frame and sh.text_frame.text.strip():
                            lines.append(sh.text_frame.text.strip())
                    parts.append("\n".join(lines))
                text = "\n\n".join(parts)
            elif ext == ".xlsx":
                import openpyxl

                wb = openpyxl.load_workbook(src, data_only=True)
                parts = []
                for name in wb.sheetnames:
                    ws = wb[name]
                    lines = [f"## Sheet: {name}"]
                    for r in ws.iter_rows(values_only=True):
                        if any(v is not None for v in r):
                            lines.append("\t".join("" if v is None else str(v) for v in r))
                    parts.append("\n".join(lines))
                text = "\n\n".join(parts)
            else:
                raise

    truncated = False
    if len(text) > args.max_chars:
        text = text[: args.max_chars] + "\n…（内容已截断）"
        truncated = True
    return {"ok": True, "file": str(src), "chars": len(text), "truncated": truncated, "text": text}


def cmd_unpack(args: argparse.Namespace) -> dict:
    src = Path(args.input).resolve()
    dst = Path(args.out_dir).resolve()
    if dst.exists():
        shutil.rmtree(dst)
    dst.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(src, "r") as zf:
        zf.extractall(dst)
    xml_count = 0
    for p in dst.rglob("*"):
        if p.is_file() and p.suffix.lower() in (".xml", ".rels"):
            try:
                raw = p.read_bytes()
                dom = minidom.parseString(raw)
                pretty = dom.toprettyxml(indent="  ", encoding="utf-8")
                # 去掉多余空白行
                lines = [ln for ln in pretty.decode("utf-8").splitlines() if ln.strip()]
                p.write_text("\n".join(lines) + "\n", encoding="utf-8")
                xml_count += 1
            except Exception:
                pass
    return {"ok": True, "unpacked_dir": str(dst), "pretty_xml_files": xml_count}


def cmd_pack(args: argparse.Namespace) -> dict:
    from lxml import etree

    src_dir = Path(args.src_dir).resolve()
    out_file = Path(args.output).resolve()
    if not src_dir.is_dir():
        raise FileNotFoundError(f"解包目录不存在：{src_dir}")

    # 打包前强制校验所有 XML 合法性
    xml_checked = 0
    for p in src_dir.rglob("*"):
        if p.is_file() and p.suffix.lower() in (".xml", ".rels"):
            try:
                etree.parse(str(p))
                xml_checked += 1
            except Exception as e:
                raise ValueError(f"XML 语法错误（{p.relative_to(src_dir)}）：{e}") from e

    out_file.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(out_file, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for p in sorted(src_dir.rglob("*")):
            if p.is_file():
                rel = p.relative_to(src_dir).as_posix()
                zf.write(p, arcname=rel)
    return {"ok": True, "output": str(out_file), "xml_validated": xml_checked, "size": out_file.stat().st_size}


def main() -> None:
    parser = argparse.ArgumentParser(description="絮语统一 Office 处理与视觉验收工具")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_pdf = sub.add_parser("to-pdf", help="将 docx/pptx/xlsx 转为 PDF")
    p_pdf.add_argument("input")
    p_pdf.add_argument("out_dir")
    p_pdf.set_defaults(func=cmd_to_pdf)

    p_ren = sub.add_parser("render", help="将 Office 或 PDF 渲染为逐页 PNG（可选缩略图拼图）")
    p_ren.add_argument("input")
    p_ren.add_argument("out_dir")
    p_ren.add_argument("--dpi", type=int, default=150)
    p_ren.add_argument("--max-pages", type=int, default=12)
    p_ren.add_argument("--grid", action="store_true")
    p_ren.add_argument("--cols", type=int, default=2)
    p_ren.set_defaults(func=cmd_render)

    p_xls = sub.add_parser("recalc-xlsx", help="用 LibreOffice 重算 Excel 公式并扫描公式错误")
    p_xls.add_argument("input")
    p_xls.add_argument("--in-place", action="store_true", help="将重算后的缓存值回写到原文件")
    p_xls.set_defaults(func=cmd_recalc_xlsx)

    p_ext = sub.add_parser("extract", help="提取 docx/xlsx/pptx/pdf 文本与表格")
    p_ext.add_argument("input")
    p_ext.add_argument("--max-chars", type=int, default=30000)
    p_ext.set_defaults(func=cmd_extract)

    p_unp = sub.add_parser("unpack", help="解包 OOXML 并格式化 XML（用于修订模式/批注/底层精修）")
    p_unp.add_argument("input")
    p_unp.add_argument("out_dir")
    p_unp.set_defaults(func=cmd_unpack)

    p_pak = sub.add_parser("pack", help="校验所有 XML 后重新打包 OOXML")
    p_pak.add_argument("src_dir")
    p_pak.add_argument("output")
    p_pak.set_defaults(func=cmd_pack)

    args = parser.parse_args()
    try:
        res = args.func(args)
        print(json.dumps(res, ensure_ascii=False, indent=2))
    except Exception as e:
        print(json.dumps({"ok": False, "error": f"{type(e).__name__}: {e}"}, ensure_ascii=False), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
