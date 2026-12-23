"""可扩展按需加载技能引擎（On-Demand Agent Skills Engine）。

核心设计：
1. 三层热发现（无需重启后端，优先级：用户专属 > 全局自定义 > 系统内置）：
   - 系统内置：`<backend>/skills/<name>/SKILL.md`（如 docx / xlsx / pptx / pdf）
   - 全局扩展：`/var/lib/xuyu/skills/<name>/SKILL.md`（跨升级保留，所有用户共享）
   - 用户专属：`/var/lib/xuyu/users/<uid>/skills/<name>/SKILL.md`（严格隔离，可新增或覆盖内置技能）
2. 渐进式披露（Progressive Disclosure，零额度浪费）：
   - 常规对话的系统提示词仅注入一行极简索引（~60-90 tokens）；
   - 仅当任务匹配时调用 `load_skill(name)` 按需加载完整 `SKILL.md`；
   - 支持技能目录附带参考文档/模板/脚本，按需通过 `load_skill(name, file="...")` 读取。
3. 自由扩展：
   - 既可直接往技能目录放 `<name>/SKILL.md`，也可通过智能体 `manage_skill` 工具或 `/v2/skills` 接口随时增删改。
"""
from __future__ import annotations

import os
import re
import shutil
from dataclasses import dataclass

_DEFAULT_BUILTIN_DIR = os.path.normpath(
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "skills")
)
_DEFAULT_GLOBAL_DIR = os.path.normpath(
    os.getenv("XUYU_GLOBAL_SKILLS_DIR", "/var/lib/xuyu/skills")
)
_VENV_PYTHON = os.getenv("XUYU_VENV_PYTHON", "/opt/xuyu-backend/venv/bin/python")
_OFFICE_NODE_PATH = os.getenv("XUYU_OFFICE_NODE_PATH", "/opt/xuyu-backend/office-node/node_modules")

_SKILL_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,39}$")
_MAX_RESOURCE_BYTES = 80_000


@dataclass(frozen=True)
class SkillMeta:
    name: str
    description: str
    path: str
    dir_path: str
    source: str                    # builtin / global / user
    requires_full: bool = True
    enabled: bool = True
    aliases: tuple[str, ...] = ()
    resources: tuple[str, ...] = ()


def get_builtin_skills_dir() -> str:
    env_dir = (os.getenv("XUYU_SKILLS_DIR") or "").strip()
    return os.path.normpath(env_dir) if env_dir else _DEFAULT_BUILTIN_DIR


def get_global_skills_dir() -> str:
    env_dir = (os.getenv("XUYU_GLOBAL_SKILLS_DIR") or "").strip()
    return os.path.normpath(env_dir) if env_dir else _DEFAULT_GLOBAL_DIR


def _parse_frontmatter(raw: str) -> tuple[dict[str, str], str]:
    text = raw.lstrip("\ufeff")
    if not text.startswith("---"):
        return {}, text.strip()
    m = re.match(r"^---\s*\n([\s\S]*?)\n---\s*\n?([\s\S]*)$", text)
    if not m:
        return {}, text.strip()
    meta: dict[str, str] = {}
    for line in m.group(1).splitlines():
        s = line.strip()
        if not s or s.startswith("#") or ":" not in s:
            continue
        k, v = s.split(":", 1)
        meta[k.strip().lower()] = v.strip().strip('"').strip("'")
    return meta, m.group(2).strip()


def _list_bundled_resources(skill_dir: str) -> tuple[str, ...]:
    rels: list[str] = []
    for root, dirs, files in os.walk(skill_dir):
        dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d != "__pycache__")
        for fn in sorted(files):
            if fn.startswith(".") or fn == "SKILL.md":
                continue
            rel = os.path.relpath(os.path.join(root, fn), skill_dir).replace("\\", "/")
            rels.append(rel)
            if len(rels) >= 30:
                return tuple(rels)
    return tuple(rels)


def _scan_dir(base: str, source: str) -> list[SkillMeta]:
    if not base or not os.path.isdir(base):
        return []
    out: list[SkillMeta] = []
    try:
        entries = sorted(os.listdir(base))
    except OSError:
        return []
    for entry in entries:
        if entry.startswith(".") or entry == "scripts":
            continue
        sdir = os.path.join(base, entry)
        skill_md = os.path.join(sdir, "SKILL.md")
        if not os.path.isfile(skill_md):
            continue
        try:
            raw = open(skill_md, encoding="utf-8").read()
        except OSError:
            continue
        meta, _ = _parse_frontmatter(raw)
        name = (meta.get("name") or entry).strip().lower()
        if not _SKILL_NAME_RE.match(name):
            continue
        desc = (meta.get("description") or f"{name} 专业工作流").strip()[:100]
        req_default = "true" if source == "builtin" else "false"
        req_full = (meta.get("requires_full") or req_default).strip().lower() not in ("false", "0", "no")
        enabled = (meta.get("enabled") or "true").strip().lower() not in ("false", "0", "no")
        raw_aliases = meta.get("aliases") or ""
        aliases = tuple(
            a.strip().lower() for a in re.split(r"[,，\s]+", raw_aliases) if a.strip()
        )
        out.append(SkillMeta(
            name=name,
            description=desc,
            path=skill_md,
            dir_path=sdir,
            source=source,
            requires_full=req_full,
            enabled=enabled,
            aliases=aliases,
            resources=_list_bundled_resources(sdir),
        ))
    return out


def discover_skills(
    *,
    tools_mode: str = "full",
    user_skills_dir: str = "",
    global_skills_dir: str | None = None,
    include_disabled: bool = False,
    disabled_skills: set[str] | frozenset[str] | None = None,
) -> list[SkillMeta]:
    """按优先级合并内置 / 全局 / 用户技能（同名以用户专属优先），支持用户级启停覆盖。"""
    is_full = (tools_mode == "full")
    g_dir = get_global_skills_dir() if global_skills_dir is None else global_skills_dir
    disabled_set = {s.strip().lower() for s in (disabled_skills or ()) if s and s.strip()}
    merged: dict[str, SkillMeta] = {}
    for base, src in (
        (get_builtin_skills_dir(), "builtin"),
        (g_dir, "global"),
        (user_skills_dir, "user"),
    ):
        for s in _scan_dir(base, src):
            merged[s.name] = s

    result: list[SkillMeta] = []
    for name in sorted(merged.keys()):
        s = merged[name]
        eff_enabled = s.enabled and (s.name not in disabled_set)
        if eff_enabled != s.enabled:
            s = SkillMeta(
                name=s.name,
                description=s.description,
                path=s.path,
                dir_path=s.dir_path,
                source=s.source,
                requires_full=s.requires_full,
                enabled=eff_enabled,
                aliases=s.aliases,
                resources=s.resources,
            )
        if not include_disabled and not s.enabled:
            continue
        if s.requires_full and not is_full:
            continue
        result.append(s)
    return result


def build_skills_catalog_line(
    *,
    tools_mode: str = "full",
    tool_prefix: str = "",
    user_skills_dir: str = "",
    allow_manage: bool = True,
    disabled_skills: set[str] | frozenset[str] | None = None,
) -> str:
    """生成单行超精简技能索引，常规对话几乎零 Token 消耗。"""
    skills = discover_skills(
        tools_mode=tools_mode,
        user_skills_dir=user_skills_dir,
        disabled_skills=disabled_skills,
    )
    manage_hint = (
        f"；若用户明确要求把某套流程沉淀为新技能或更新/删除自定义技能，调用 {tool_prefix}manage_skill"
        if allow_manage
        else ""
    )
    if not skills:
        if allow_manage:
            return f"按需技能引擎已就绪：若用户要求新建可复用工作流技能，可调用 {tool_prefix}manage_skill 保存。"
        return ""
    items = "；".join(f"`{s.name}`（{s.description}）" for s in skills)
    return (
        f"按需技能目录（仅当任务匹配时先调用 {tool_prefix}load_skill(name) 加载完整规范，日常闲聊切勿加载以省额度）："
        f"{items}{manage_hint}。"
    )


def _render_placeholders(body: str, skill: SkillMeta) -> str:
    builtin_dir = get_builtin_skills_dir()
    office_tool = os.path.join(builtin_dir, "scripts", "office_tool.py")
    return (
        body.replace("{{SKILLS_DIR}}", builtin_dir)
        .replace("{{SKILL_DIR}}", skill.dir_path)
        .replace("{{OFFICE_TOOL}}", office_tool)
        .replace("{{VENV_PYTHON}}", _VENV_PYTHON)
        .replace("{{OFFICE_NODE_PATH}}", _OFFICE_NODE_PATH)
    )


def load_skill_text(
    name: str,
    *,
    file: str = "",
    tools_mode: str = "full",
    user_skills_dir: str = "",
    global_skills_dir: str | None = None,
    disabled_skills: set[str] | frozenset[str] | None = None,
) -> tuple[str, bool]:
    """按名称或别名按需加载单个技能的 SKILL.md 或其附带资源文件。"""
    skills = discover_skills(
        tools_mode=tools_mode,
        user_skills_dir=user_skills_dir,
        global_skills_dir=global_skills_dir,
        disabled_skills=disabled_skills,
    )
    req = (name or "").strip().lower()
    if not req or req in ("list", "all", "?"):
        if not skills:
            return "当前没有可用的按需技能。", True
        lines = [
            f"- {s.name} [{s.source}]: {s.description}"
            + (f"（附带文件：{', '.join(s.resources[:6])}）" if s.resources else "")
            for s in skills
        ]
        return "当前可用按需技能：\n" + "\n".join(lines), True

    if not skills:
        return "当前账号权限模式下没有可用的按需技能。", False

    target: SkillMeta | None = None
    for s in skills:
        if req == s.name or req in s.aliases:
            target = s
            break
    if target is None:
        names = "、".join(s.name for s in skills)
        return f"未找到名为「{req}」的技能。可用技能：{names}。", False

    rel_file = (file or "").strip().lstrip("/")
    if rel_file:
        base_real = os.path.realpath(target.dir_path)
        cand_real = os.path.realpath(os.path.join(base_real, rel_file))
        if not (cand_real == base_real or cand_real.startswith(base_real + os.sep)):
            return "拒绝读取：文件路径超出技能目录范围。", False
        if not os.path.isfile(cand_real):
            avail = "、".join(target.resources) if target.resources else "无"
            return f"技能「{target.name}」中不存在文件「{rel_file}」（可用资源：{avail}）。", False
        try:
            with open(cand_real, "rb") as f:
                raw_bytes = f.read(_MAX_RESOURCE_BYTES + 1)
            truncated = len(raw_bytes) > _MAX_RESOURCE_BYTES
            text = raw_bytes[:_MAX_RESOURCE_BYTES].decode("utf-8", errors="replace")
            if truncated:
                text += "\n…（文件内容已截断）"
            return f"# Skill Resource: {target.name}/{rel_file}\n\n{text}", True
        except OSError as e:
            return f"读取技能资源失败：{e}", False

    try:
        raw = open(target.path, encoding="utf-8").read()
    except OSError as e:
        return f"读取技能「{target.name}」失败：{e}", False

    _, body = _parse_frontmatter(raw)
    rendered = _render_placeholders(body, target)
    footer = ""
    if target.resources:
        footer = (
            "\n\n---\n附带资源文件（按需调用 `load_skill(name=\""
            + target.name
            + "\", file=\"相对路径\")` 读取）："
            + "、".join(target.resources)
        )
    return f"# Skill: {target.name} ({target.source})\n\n{rendered}{footer}", True


def save_user_skill(
    user_skills_dir: str,
    *,
    name: str,
    description: str,
    content: str,
    aliases: str = "",
    requires_full: bool = False,
    enabled: bool = True,
) -> tuple[bool, str, dict | None]:
    """保存或更新用户专属自定义技能（热生效，无需重启）。"""
    if not user_skills_dir:
        return False, "未配置用户技能目录。", None
    slug = (name or "").strip().lower()
    if not _SKILL_NAME_RE.match(slug):
        return False, "技能名称格式无效：仅支持小写字母、数字、连字符或下划线（1-40字符，如 paper-polish）。", None
    desc = " ".join((description or "").split()).strip()[:100]
    if not desc:
        return False, "技能简短描述（description）不能为空。", None
    body = (content or "").strip()
    if not body:
        return False, "技能正文规范（content）不能为空。", None
    if len(body) > 40_000:
        return False, "技能正文过长（上限 40,000 字符），请精简或拆分到附带参考文件。", None

    clean_aliases = ", ".join(
        a.strip().lower() for a in re.split(r"[,，\s]+", aliases or "") if a.strip()
    )[:120]
    fm_lines = [
        "---",
        f"name: {slug}",
        f"description: {desc}",
    ]
    if clean_aliases:
        fm_lines.append(f"aliases: {clean_aliases}")
    fm_lines.append(f"requires_full: {'true' if requires_full else 'false'}")
    fm_lines.append(f"enabled: {'true' if enabled else 'false'}")
    fm_lines.append("---")
    full_text = "\n".join(fm_lines) + "\n\n" + body + "\n"

    sdir = os.path.join(user_skills_dir, slug)
    os.makedirs(sdir, exist_ok=True)
    skill_md = os.path.join(sdir, "SKILL.md")
    with open(skill_md, "w", encoding="utf-8") as f:
        f.write(full_text)

    dto = {
        "name": slug,
        "description": desc,
        "aliases": [a.strip() for a in clean_aliases.split(",") if a.strip()],
        "source": "user",
        "requires_full": bool(requires_full),
        "enabled": bool(enabled),
        "editable": True,
        "resources": list(_list_bundled_resources(sdir)),
    }
    return True, f"已保存自定义技能「{slug}」（{desc}），下轮对话自动按需生效。", dto


def delete_user_skill(user_skills_dir: str, name: str) -> tuple[bool, str]:
    """删除用户专属自定义技能（系统内置技能不可删除）。"""
    if not user_skills_dir:
        return False, "未配置用户技能目录。"
    slug = (name or "").strip().lower()
    if not _SKILL_NAME_RE.match(slug):
        return False, "技能名称格式无效。"
    sdir = os.path.join(user_skills_dir, slug)
    if not os.path.isdir(sdir):
        return False, f"用户自定义技能中不存在「{slug}」（系统内置技能不可直接删除）。"
    shutil.rmtree(sdir, ignore_errors=True)
    return True, f"已删除自定义技能「{slug}」。"


def list_skills_dto(
    *,
    tools_mode: str = "full",
    user_skills_dir: str = "",
    include_disabled: bool = True,
    disabled_skills: set[str] | frozenset[str] | None = None,
) -> list[dict]:
    """供 /v2/skills HTTP 接口返回结构化技能列表。"""
    skills = discover_skills(
        tools_mode=tools_mode,
        user_skills_dir=user_skills_dir,
        include_disabled=include_disabled,
        disabled_skills=disabled_skills,
    )
    return [
        {
            "name": s.name,
            "description": s.description,
            "aliases": list(s.aliases),
            "source": s.source,
            "requires_full": s.requires_full,
            "enabled": s.enabled,
            "editable": s.source == "user",
            "resources": list(s.resources),
        }
        for s in skills
    ]


def get_skill_detail_dto(
    name: str,
    *,
    tools_mode: str = "full",
    user_skills_dir: str = "",
    disabled_skills: set[str] | frozenset[str] | None = None,
) -> dict | None:
    slug = (name or "").strip().lower()
    for s in discover_skills(
        tools_mode=tools_mode,
        user_skills_dir=user_skills_dir,
        include_disabled=True,
        disabled_skills=disabled_skills,
    ):
        if s.name == slug:
            try:
                raw = open(s.path, encoding="utf-8").read()
            except OSError:
                return None
            _, body = _parse_frontmatter(raw)
            return {
                "name": s.name,
                "description": s.description,
                "aliases": list(s.aliases),
                "source": s.source,
                "requires_full": s.requires_full,
                "enabled": s.enabled,
                "editable": s.source == "user",
                "resources": list(s.resources),
                "content": body,
            }
    return None
