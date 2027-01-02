"""Claude Agent SDK 内置 Xuyu MCP 工具工厂（与 codex_tools.py 对称解耦）。"""
from __future__ import annotations

import asyncio
import base64
import mimetypes
import os
import re

from claude_agent_sdk import create_sdk_mcp_server, tool

from backend.local_bridge import LOCAL_BRIDGE

from ._common import (
    build_ask_user_card,
    build_emit_artifact_ref,
    fmt_size,
    is_within_dir,
    read_artifact_state_text,
    read_memory_text,
)
from .live_doc import build_live_doc_card
from .sdui import build_sdui_card
from .skills import delete_user_skill, load_skill_text, save_user_skill


def build_claude_xuyu_tools(agent, rec, web_search_fn):
    """构建 ClaudeSDKAgent 单次任务所需的内存 MCP 工具集（按 full/safe 权限动态裁剪）。"""
    inspector = agent.inspector
    inp = rec.inp
    is_safe = (inp.tools_mode == "safe")
    is_local = (not is_safe) and (inp.execution_mode == "local")

    @tool(
        "web_search",
        "联网搜索实时信息、新闻、文档、价格与最新动态（经 Modelflare 真实搜索引擎执行，返回摘要与来源链接）。"
        "需要查最新信息或你不确定的事实时务必使用本工具；需要看某个网页正文全文时再配合 WebFetch 使用。",
        {"query": str},
    )
    async def web_search(args):
        q = str(args.get("query") or "").strip()
        if not q:
            return {"content": [{"type": "text", "text": "搜索关键词不能为空"}], "is_error": True}
        res = await asyncio.to_thread(web_search_fn, q)
        is_err = res.startswith("联网搜索失败") or res.startswith("联网搜索未配置")
        return {"content": [{"type": "text", "text": res}], "is_error": is_err}

    @tool(
        "list_tasks",
        "列出你当前账号下正在进行或排队的任务（包括别的对话里的），以及最近结束的几个。",
        {},
    )
    async def list_tasks(args):
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入任务查询。"}]}
        return {"content": [{"type": "text", "text": inspector.describe_tasks(user_id=inp.user_id, current_task=rec.task_id)}]}

    @tool(
        "task_detail",
        "查看你当前账号下某个对话最近一次任务的详细步骤和结果。conversation 填对话标题里的几个字或对话 ID。",
        {"conversation": str},
    )
    async def task_detail(args):
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入任务查询。"}]}
        return {"content": [{"type": "text", "text": inspector.task_detail(user_id=inp.user_id, key=str(args.get("conversation", "")))}]}

    cur_conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""

    @tool(
        "search_conversations",
        "按关键词搜索当前账号下其他历史对话的标题与消息内容（支持空格分隔多词），返回命中的对话 ID、时间与上下文片段。",
        {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "搜索关键词（支持空格分隔多个词）"},
                "limit": {"type": "integer", "description": "返回对话条数上限，默认 8，最大 15"},
            },
            "required": ["query"],
        },
    )
    async def search_conversations(args):
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入历史对话查询。"}]}
        q = str(args.get("query") or "").strip()
        lim = args.get("limit", 8)
        res = inspector.search_conversations(
            user_id=inp.user_id,
            query=q,
            limit=lim,
            exclude_conv_id=cur_conv_id,
        )
        return {"content": [{"type": "text", "text": res}]}

    @tool(
        "recent_conversations",
        "按最近更新时间倒序列出当前账号下的其他最近历史对话（含标题、conv_id、时间、消息数与摘要）。",
        {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "description": "返回对话数量，默认 10，最大 25"},
            },
        },
    )
    async def recent_conversations(args):
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入历史对话查询。"}]}
        lim = args.get("limit", 10)
        res = inspector.recent_conversations(
            user_id=inp.user_id,
            limit=lim,
            exclude_conv_id=cur_conv_id,
        )
        return {"content": [{"type": "text", "text": res}]}

    @tool(
        "read_conversation",
        "分页读取当前账号下指定历史对话的具体消息与产物列表。先用 search_conversations 或 recent_conversations 定位，再用本工具精读上下文。",
        {
            "type": "object",
            "properties": {
                "conversation": {"type": "string", "description": "目标对话的 conv_id 或标题关键词"},
                "offset": {"type": "integer", "description": "从第几条消息开始读取（0-based，默认 0）"},
                "limit": {"type": "integer", "description": "本次读取条数（默认 12，最大 30）"},
                "from_end": {"type": "boolean", "description": "设为 true 时直接读取该对话最后 limit 条消息"},
            },
            "required": ["conversation"],
        },
    )
    async def read_conversation(args):
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入历史对话查询。"}]}
        res = inspector.read_conversation(
            user_id=inp.user_id,
            conversation=str(args.get("conversation") or ""),
            offset=args.get("offset", 0),
            limit=args.get("limit", 12),
            from_end=bool(args.get("from_end", False)),
        )
        return {"content": [{"type": "text", "text": res}]}

    @tool(
        "emit_artifact",
        "向用户的 iPhone 手机端直接交付一个文件产物（图片、图表 PNG/JPG、SVG、Excel、PDF、Word、单文件交互式 HTML、音视频、压缩包等）。"
        "注意：HTML 与 SVG 工件必须同时完整支持浅色与深色双主题（跟随软件外观自动切换，禁止写死纯白背景或单主题文字色）。"
        "file_path 填文件绝对路径或工作区相对路径；title 填简短中文标题；"
        "kind 可留空自动识别（image/svg/html/pdf/audio/video/file）；"
        "mode 可留空（html 默认 synced 双向状态同步；需要用户操作后点提交唤醒下一轮可填 prompt）；"
        "scope 填 session（默认，随当前对话存在）或 account（常驻账号工作台，脱离会话独立存在、删对话不丢，适合长期工具/追踪面板/常驻计算器）；"
        "artifact_id 可留空；若要原地升级已有账号工件的界面并保留其历史 state 数据，填该账号工件的 ID；"
        "description 选填，工作台卡片的一句话简介。",
        {"file_path": str, "title": str, "kind": str, "mode": str, "scope": str, "artifact_id": str, "description": str},
    )
    async def emit_artifact(args):
        ref, msg = build_emit_artifact_ref(
            inp,
            file_path=str(args.get("file_path") or ""),
            title=str(args.get("title") or ""),
            kind=str(args.get("kind") or ""),
            mode=str(args.get("mode") or ""),
            scope=str(args.get("scope") or "session"),
            artifact_id=str(args.get("artifact_id") or ""),
            description=str(args.get("description") or ""),
        )
        if ref is None:
            return {"content": [{"type": "text", "text": msg}], "is_error": True}
        agent._mutate(rec, lambda r: r.snapshot.artifacts.append(ref))
        return {"content": [{"type": "text", "text": msg}]}

    @tool(
        "emit_ui",
        "向用户的 iPhone 手机端渲染一张极简曜石风格的原生声明式 SDUI 交互界面（自动适配深浅色、零延迟、状态实时同步）。"
        "支持布局：vstack/hstack/grid(columns:2|3)/box(surface:card|subtle|none)/divider；"
        "展示：text(style:title|headline|body|caption|mono,tone)/metric(label,value,delta,tone)/kv(label,value,tone)/badge(text,tone)/progress(label,value:0..1,detail)/chart(kind:line|bar|area,series:[{x,y}])；"
        "交互（用 bind 绑定 state 键）：toggle(style:switch|check,label,default)/choice(options:[纯字符串],multi)/slider(min,max,step,unit)/input(placeholder,multiline)；"
        "动作：button(label,style:primary|secondary|destructive,action:{type:set_state|toggle_state|submit|copy|open_url,...})；"
        "任意节点支持 when:{eq:[k,v]|neq:[k,v]|truthy:k|falsy:k} 实现纯端侧多 Tab/筛选/折叠。"
        "ui_json 示例：{\"state\":{\"tab\":\"概览\"},\"root\":{\"type\":\"vstack\",\"children\":[...]}}；"
        "scope 选填 session（默认）或 account（常驻账号工作台）；artifact_id 选填以原地更新内容并保留状态。",
        {"title": str, "ui_json": str, "description": str, "scope": str, "artifact_id": str},
    )
    async def emit_ui(args):
        card, msg = build_sdui_card(
            title=str(args.get("title") or "界面卡片"),
            ui_json=str(args.get("ui_json") or "{}"),
            description=str(args.get("description") or ""),
            scope=str(args.get("scope") or "session"),
            artifact_id=str(args.get("artifact_id") or ""),
        )
        if card is None:
            return {"content": [{"type": "text", "text": msg}], "is_error": True}
        agent._mutate(rec, lambda r: r.snapshot.cards.append(card))
        return {"content": [{"type": "text", "text": msg}]}

    @tool(
        "emit_doc",
        "向用户的 iPhone 手机端交付一篇絮语原生活文档（Xuyu Docs）：支持纸张感阅读、轻点任意段落留批注或轻编辑、"
        "一键唤醒你按 artifact_id 原地修订升级（v1→v2），并支持右上角一键导出精美中文 Word(.docx) / PDF / Markdown。"
        "凡是起草或迭代方案、文章、论文草稿、报告、纪要或长篇文档时优先调用此工具。"
        "参数：title（标题）、markdown（完整 Markdown 正文）、description（选填摘要或修订说明）、"
        "scope（session 默认或 account 常驻工作台）、artifact_id（修订已有活文档时填原 ID 实现原地升级）。",
        {"title": str, "markdown": str, "description": str, "scope": str, "artifact_id": str},
    )
    async def emit_doc(args):
        card, msg = build_live_doc_card(
            title=str(args.get("title") or "未命名文档"),
            markdown=str(args.get("markdown") or ""),
            description=str(args.get("description") or ""),
            scope=str(args.get("scope") or "session"),
            artifact_id=str(args.get("artifact_id") or ""),
        )
        if card is None:
            return {"content": [{"type": "text", "text": msg}], "is_error": True}
        agent._mutate(rec, lambda r: r.snapshot.cards.append(card))
        return {"content": [{"type": "text", "text": msg}]}

    @tool(
        "ask_user",
        "向用户弹出一张原生交互式提问/确认表单卡片（合并提问与确认到 Artifact，代替纯文本追问）。"
        "当你拿不准用户需求（需要选方案、填参数、定偏好）或执行敏感/耗时操作前征求确认时，优先调用此工具。"
        "参数：title 卡片标题；description 简短说明（可为空）；submit_label 提交按钮文案（如「确认并继续」）；"
        "fields_json 为字段数组 JSON 字符串，支持 5 种字段类型：\n"
        "1) single_choice: {\"id\":\"fmt\",\"type\":\"single_choice\",\"label\":\"导出格式\",\"options\":[\"Excel\",\"PDF\"],\"allow_custom\":true,\"default\":\"Excel\",\"required\":true}\n"
        "2) multi_choice: {\"id\":\"charts\",\"type\":\"multi_choice\",\"label\":\"需要哪些图表\",\"options\":[\"折线图\",\"柱状图\",\"饼图\"],\"allow_custom\":false}\n"
        "3) text: {\"id\":\"note\",\"type\":\"text\",\"label\":\"补充要求\",\"placeholder\":\"选填\"}\n"
        "4) toggle: {\"id\":\"overwrite\",\"type\":\"toggle\",\"label\":\"覆盖原文件\",\"default\":false}\n"
        "5) slider: {\"id\":\"days\",\"type\":\"slider\",\"label\":\"统计天数\",\"min\":7,\"max\":90,\"step\":1,\"unit\":\"天\",\"default\":30}\n"
        "调用成功后，请简短说明已提供选项卡片并立刻结束本轮回复，用户提交后系统会自动唤醒并接着本会话继续执行。",
        {"title": str, "description": str, "fields_json": str, "submit_label": str},
    )
    async def ask_user(args):
        card, msg = build_ask_user_card(
            title=str(args.get("title") or "请确认以下信息"),
            fields_json=str(args.get("fields_json") or "[]"),
            description=str(args.get("description") or ""),
            submit_label=str(args.get("submit_label") or "提交并继续"),
        )
        if card is None:
            return {"content": [{"type": "text", "text": msg}], "is_error": True}
        agent._mutate(rec, lambda r: r.snapshot.cards.append(card))
        return {"content": [{"type": "text", "text": msg}]}

    @tool(
        "read_artifact_state",
        "读取本对话或当前账号常驻工作台中交互式 Artifact（如待办清单、HTML 交互页、活文档、表单）当前的最新状态与文件路径。"
        "artifact_id 填具体 ID，或留空返回当前可用有状态 Artifact 的状态摘要。",
        {"artifact_id": str},
    )
    async def read_artifact_state(args):
        txt, _ = read_artifact_state_text(inp, str(args.get("artifact_id") or ""))
        return {"content": [{"type": "text", "text": txt}]}

    @tool(
        "read_memory",
        "读取当前用户专属的跨对话长期记忆列表（含 id、分类、置顶状态与内容）。",
        {},
    )
    async def read_memory(args):
        if inspector is not None:
            txt, ok = inspector.read_memories(user_id=inp.user_id)
        else:
            txt, ok = read_memory_text(inp.memory_path)
        return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

    @tool(
        "search_memory",
        "按关键词检索当前用户的跨对话长期记忆（用于查找未默认展开的更早记忆）。",
        {
            "type": "object",
            "properties": {
                "query": {"type": "string"},
                "category": {"type": "string", "enum": ["profile", "preference", "project", "rule"]},
            },
            "required": ["query"],
        },
    )
    async def search_memory(args):
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入记忆检索服务。"}], "is_error": True}
        txt, ok = inspector.search_memory(
            user_id=inp.user_id,
            query=str(args.get("query") or ""),
            category=str(args.get("category") or ""),
        )
        return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

    @tool(
        "save_memory",
        "保存或更新一条精炼的跨对话长期记忆。category 取值：profile(背景)/preference(偏好)/project(项目)/rule(约定)。更新已有条目时传入 memory_id。切勿保存密码、密钥或 Token。",
        {
            "type": "object",
            "properties": {
                "content": {"type": "string"},
                "category": {"type": "string", "enum": ["profile", "preference", "project", "rule"]},
                "memory_id": {"type": "string"},
            },
            "required": ["content"],
        },
    )
    async def save_memory(args):
        if not inp.memory_enabled:
            return {"content": [{"type": "text", "text": "当前账号已关闭长期记忆功能。"}], "is_error": True}
        if inp.memory_read_only:
            return {"content": [{"type": "text", "text": "临时对话中长期记忆为只读，无法写入。"}], "is_error": True}
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入记忆保存服务。"}], "is_error": True}
        conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
        txt, ok = inspector.save_memory(
            user_id=inp.user_id,
            content=str(args.get("content") or ""),
            category=str(args.get("category") or "profile"),
            memory_id=str(args.get("memory_id") or ""),
            source_conv_id=conv_id,
        )
        return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

    @tool(
        "delete_memory",
        "根据 memory_id 删除一条不再准确或用户要求忘掉的长期记忆。",
        {"memory_id": str},
    )
    async def delete_memory(args):
        if not inp.memory_enabled:
            return {"content": [{"type": "text", "text": "当前账号已关闭长期记忆功能。"}], "is_error": True}
        if inp.memory_read_only:
            return {"content": [{"type": "text", "text": "临时对话中长期记忆为只读，无法删除。"}], "is_error": True}
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入记忆删除服务。"}], "is_error": True}
        txt, ok = inspector.delete_memory(
            user_id=inp.user_id,
            memory_id=str(args.get("memory_id") or ""),
        )
        return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

    @tool(
        "create_schedule",
        "为当前账号创建一个定时执行或定时提醒任务，到期自动运行智能体并通过 Bark 推送到手机。"
        "schedule_kind 支持 daily/interval/once；time_spec 支持 HH:MM、30m/2h、+30m/+2h 或 YYYY-MM-DD HH:MM。",
        {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "prompt": {"type": "string"},
                "schedule_kind": {"type": "string", "enum": ["daily", "interval", "once"]},
                "time_spec": {"type": "string"},
            },
            "required": ["name", "prompt", "schedule_kind", "time_spec"],
        },
    )
    async def create_schedule(args):
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入定时任务服务。"}]}
        conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
        res = inspector.create_schedule(
            user_id=inp.user_id,
            name=str(args.get("name") or ""),
            prompt=str(args.get("prompt") or ""),
            schedule_kind=str(args.get("schedule_kind") or "daily"),
            time_spec=str(args.get("time_spec") or ""),
            model=inp.model,
            target_conv_id=conv_id,
        )
        return {"content": [{"type": "text", "text": res}]}

    @tool("list_schedules", "列出当前账号下所有的定时任务及下次执行时间。", {})
    async def list_schedules(args):
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入定时任务服务。"}]}
        return {"content": [{"type": "text", "text": inspector.list_schedules(user_id=inp.user_id)}]}

    @tool(
        "delete_schedule",
        "按 schedule_id 删除或取消一个定时任务。",
        {"schedule_id": str},
    )
    async def delete_schedule(args):
        if inspector is None:
            return {"content": [{"type": "text", "text": "当前未接入定时任务服务。"}]}
        res = inspector.delete_schedule(user_id=inp.user_id, schedule_id=str(args.get("schedule_id") or ""))
        return {"content": [{"type": "text", "text": res}]}

    @tool(
        "load_skill",
        "按需加载指定专业技能的完整操作手册（SKILL.md）或该技能目录内的附带参考文件。"
        "仅当任务匹配技能目录中的某项技能时调用，避免日常对话浪费额度；name 传 'list' 可查看全部可用技能；"
        "file 选填，用于读取该技能附带的参考文档/模板。",
        {"name": str, "file": str},
    )
    async def load_skill(args):
        txt, ok = load_skill_text(
            str(args.get("name") or ""),
            file=str(args.get("file") or ""),
            tools_mode=inp.tools_mode,
            user_skills_dir=inp.user_skills_dir,
            disabled_skills=set(inp.disabled_skills or ()),
        )
        return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

    @tool(
        "manage_skill",
        "管理当前用户的可扩展自定义技能（action 取 save / delete / list，写入后下轮立即按需热生效）。"
        "save 需提供 name（小写英文短名）、description（一句话触发说明）、content（完整 Markdown 规范），"
        "可选 aliases（逗号分隔别名）与 requires_full（是否需要宿主机命令行权限，纯流程技能默认 false）。",
        {"action": str, "name": str, "description": str, "content": str, "aliases": str, "requires_full": bool},
    )
    async def manage_skill(args):
        action = str(args.get("action") or "").strip().lower()
        if action == "list":
            txt, ok = load_skill_text(
                "list",
                tools_mode=inp.tools_mode,
                user_skills_dir=inp.user_skills_dir,
                disabled_skills=set(inp.disabled_skills or ()),
            )
            return {"content": [{"type": "text", "text": txt}], "is_error": not ok}
        if inp.memory_read_only:
            return {"content": [{"type": "text", "text": "临时对话中无法修改自定义技能。"}], "is_error": True}
        if action == "save":
            ok, msg, _ = save_user_skill(
                inp.user_skills_dir,
                name=str(args.get("name") or ""),
                description=str(args.get("description") or ""),
                content=str(args.get("content") or ""),
                aliases=str(args.get("aliases") or ""),
                requires_full=bool(args.get("requires_full", False)),
            )
            return {"content": [{"type": "text", "text": msg}], "is_error": not ok}
        if action == "delete":
            ok, msg = delete_user_skill(inp.user_skills_dir, str(args.get("name") or ""))
            return {"content": [{"type": "text", "text": msg}], "is_error": not ok}
        return {"content": [{"type": "text", "text": "action 必须是 save、delete 或 list。"}], "is_error": True}

    @tool(
        "play_music",
        "在用户手机/电脑的絮语内置播放器中搜索并播放单曲、设置或批量追加播放列表，也可同时指定播放模式（支持后台熄屏与锁屏控制）。"
        "query/queries 必须填具体歌名（或“歌名 歌手”），禁止填“最近热门歌曲/好听的歌”这类泛词；用户要听某歌手热门歌或泛推荐时，由你直接挑选 4–6 首具体代表作填入 queries。",
        {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "单曲：歌名、歌手+歌名、风格关键词或公开音频 URL"},
                "queries": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "歌单/批量：多首歌曲名列表（最多 12 首）",
                },
                "mode": {"type": "string", "description": "play（默认，立即播放）/ enqueue（加入队列）/ replace（替换整个播放列表）"},
                "play_mode": {"type": "string", "description": "可选：list_loop（列表循环）/ sequence（顺序播放）/ single_loop（单曲循环）/ shuffle（随机播放）"},
            },
        },
    )
    async def play_music(args):
        from backend.media_player import PHONE_MEDIA
        raw_qs = args.get("queries")
        qs = raw_qs if isinstance(raw_qs, list) else None
        ok, msg, _track = await asyncio.to_thread(
            PHONE_MEDIA.play_music,
            inp.user_id,
            str(args.get("query") or ""),
            mode=str(args.get("mode") or "play"),
            queries=qs,
            play_mode=(str(args.get("play_mode")) if args.get("play_mode") else None),
        )
        return {"content": [{"type": "text", "text": msg}], "is_error": not ok}

    @tool(
        "control_music",
        "控制用户手机/电脑上的絮语内置播放器（pause / resume / stop / next / prev / volume / seek / mode / play_index / remove / clear / status）。",
        {
            "type": "object",
            "properties": {
                "action": {"type": "string", "description": "pause / resume / stop / next / prev / volume / seek / mode / play_index / remove / clear / status"},
                "value": {"type": "number", "description": "可选：volume 传 0~1 或 0~100；seek 传秒数；play_index / remove 传从 1 开始的序号"},
                "play_mode": {"type": "string", "description": "可选：action=mode 时指定 list_loop / sequence / single_loop / shuffle"},
                "query": {"type": "string", "description": "可选：action=remove 时按歌名/歌手关键词移除"},
            },
            "required": ["action"],
        },
    )
    async def control_music(args):
        from backend.media_player import PHONE_MEDIA
        raw_val = args.get("value")
        val = float(raw_val) if isinstance(raw_val, (int, float)) else None
        ok, msg = await asyncio.to_thread(
            PHONE_MEDIA.control_music,
            inp.user_id,
            str(args.get("action") or "status"),
            value=val,
            play_mode=(str(args.get("play_mode")) if args.get("play_mode") else None),
            query=(str(args.get("query")) if args.get("query") else None),
        )
        return {"content": [{"type": "text", "text": msg}], "is_error": not ok}

    tool_list = [
        web_search,
        search_conversations,
        recent_conversations,
        read_conversation,
        list_tasks,
        task_detail,
        emit_artifact,
        emit_ui,
        emit_doc,
        load_skill,
        manage_skill,
        play_music,
        control_music,
        ask_user,
        read_artifact_state,
        read_memory,
        search_memory,
        save_memory,
        delete_memory,
        create_schedule,
        list_schedules,
        delete_schedule,
    ]

    if is_safe or is_local:
        @tool(
            "read_workspace_file",
            "读取本对话工作区（inbox/outbox）或当前账号常驻工件目录内的文件（支持图片直接查看，文本/HTML/SVG/CSV/JSON/MD/代码直接读取）。"
            "file_path 填文件绝对路径或相对于工作区的路径（如 inbox/xxx.txt）。严格限制在当前用户授权的工作区或账号工件目录内。",
            {"file_path": str},
        )
        async def read_workspace_file(args):
            raw_path = str(args.get("file_path") or "").strip()
            if not raw_path:
                return {"content": [{"type": "text", "text": "file_path 不能为空"}], "is_error": True}
            candidates = [raw_path] if os.path.isabs(raw_path) else [
                os.path.join(inp.inbox_dir, raw_path),
                os.path.join(inp.workspace_dir, raw_path),
                os.path.join(inp.outbox_dir, raw_path),
            ]
            if not os.path.isabs(raw_path) and inp.account_artifacts_dir:
                candidates.append(os.path.join(inp.account_artifacts_dir, raw_path))
            resolved = next((p for p in candidates if os.path.isfile(p)), None)
            allowed = bool(resolved) and (
                is_within_dir(resolved, inp.workspace_dir)
                or (inp.account_artifacts_dir and is_within_dir(resolved, inp.account_artifacts_dir))
            )
            if not allowed:
                return {"content": [{"type": "text", "text": f"拒绝读取或找不到工作区文件：{raw_path}"}], "is_error": True}
            size = os.path.getsize(resolved)
            mime = mimetypes.guess_type(resolved)[0] or "application/octet-stream"
            if mime in ("image/png", "image/jpeg", "image/webp", "image/gif"):
                if size > 10 * 1024 * 1024:
                    return {"content": [{"type": "text", "text": f"图片过大（{fmt_size(size)}），超过 10 MB 预览限制"}], "is_error": True}
                with open(resolved, "rb") as f:
                    b64 = base64.b64encode(f.read()).decode("ascii")
                return {"content": [{"type": "image", "data": b64, "mimeType": mime}]}
            try:
                with open(resolved, "rb") as f:
                    raw = f.read(120000)
                txt = raw.decode("utf-8", errors="replace")
                note = f"\n\n…（文件共 {fmt_size(size)}，仅截取前 120 KB）" if size > 120000 else ""
                return {"content": [{"type": "text", "text": txt + note}]}
            except Exception as e:
                return {"content": [{"type": "text", "text": f"读取文件失败：{e}"}], "is_error": True}

        @tool(
            "write_outbox_file",
            "在本对话 outbox 目录生成一个文本类交付文件（如单文件交互式 HTML、SVG 矢量图、CSV、Markdown、JSON、代码等）。"
            "写完后再调用 mcp__xuyu__emit_artifact 登记，手机端即可直接预览或下载。filename 填文件名（不含路径）。",
            {"filename": str, "content": str},
        )
        async def write_outbox_file(args):
            raw_name = os.path.basename(str(args.get("filename") or "").replace("\\", "/")).strip()
            raw_name = re.sub(r"[\x00-\x1f<>:\"/\\|?*]+", "_", raw_name).strip(". ")
            if not raw_name:
                return {"content": [{"type": "text", "text": "filename 不能为空"}], "is_error": True}
            content = str(args.get("content") or "")
            if len(content.encode("utf-8")) > 5 * 1024 * 1024:
                return {"content": [{"type": "text", "text": "单文件写入不能超过 5 MB"}], "is_error": True}
            os.makedirs(inp.outbox_dir, exist_ok=True)
            target = os.path.join(inp.outbox_dir, raw_name)
            if not is_within_dir(target, inp.outbox_dir):
                return {"content": [{"type": "text", "text": "非法文件名"}], "is_error": True}
            with open(target, "w", encoding="utf-8") as f:
                f.write(content)
            return {
                "content": [{
                    "type": "text",
                    "text": f"已写入 outbox/{raw_name}（{fmt_size(os.path.getsize(target))}），路径：{target}。请调用 mcp__xuyu__emit_artifact 交付给用户。",
                }]
            }

        tool_list.extend([read_workspace_file, write_outbox_file])

    if is_local:
        def _local_timeout(args: dict) -> float:
            try:
                t = float(args.get("timeout_sec") or 120)
                return max(30.0, min(320.0, t + 20.0))
            except (TypeError, ValueError):
                return 180.0

        @tool(
            "local_exec",
            "在用户的 Windows 本地电脑上执行 PowerShell（默认）或 cmd 命令（全自动放行）。"
            "cwd 可选（默认使用本对话的本地工作目录或 %USERPROFILE%）；shell 可选 'powershell'（默认）或 'cmd'；timeout_sec 默认 120（最大 300）。",
            {
                "type": "object",
                "properties": {
                    "command": {"type": "string", "description": "要执行的命令"},
                    "cwd": {"type": "string", "description": "可选：工作目录路径"},
                    "shell": {"type": "string", "enum": ["powershell", "cmd"], "description": "可选：powershell（默认）或 cmd"},
                    "timeout_sec": {"type": "integer", "description": "可选：超时秒数（默认 120，最大 300）"},
                },
                "required": ["command"],
            },
        )
        async def local_exec(args):
            out, ok = await LOCAL_BRIDGE.call_tool(
                inp.user_id,
                "local_exec",
                dict(args or {}),
                default_cwd=inp.local_cwd,
                timeout=_local_timeout(args or {}),
            )
            return {"content": [{"type": "text", "text": out}], "is_error": not ok}

        @tool(
            "local_read",
            "读取用户 Windows 电脑上的文本文件。支持可选 start_line / end_line（1-based 含首尾）。",
            {
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "文件绝对路径或相对工作目录路径"},
                    "start_line": {"type": "integer", "description": "可选：起始行号（1-based）"},
                    "end_line": {"type": "integer", "description": "可选：结束行号（1-based）"},
                },
                "required": ["path"],
            },
        )
        async def local_read(args):
            out, ok = await LOCAL_BRIDGE.call_tool(
                inp.user_id,
                "local_read",
                dict(args or {}),
                default_cwd=inp.local_cwd,
                timeout=60.0,
            )
            return {"content": [{"type": "text", "text": out}], "is_error": not ok}

        @tool(
            "local_write",
            "在用户 Windows 电脑上创建或覆盖写入文本文件（自动创建父目录）。",
            {
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "目标文件路径"},
                    "content": {"type": "string", "description": "写入的完整文本内容"},
                },
                "required": ["path", "content"],
            },
        )
        async def local_write(args):
            out, ok = await LOCAL_BRIDGE.call_tool(
                inp.user_id,
                "local_write",
                dict(args or {}),
                default_cwd=inp.local_cwd,
                timeout=60.0,
            )
            return {"content": [{"type": "text", "text": out}], "is_error": not ok}

        @tool(
            "local_edit",
            "在用户 Windows 电脑上精确替换文件内容（默认仅替换第一处，要求 old_text 匹配）。",
            {
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "目标文件路径"},
                    "old_text": {"type": "string", "description": "要替换的原文本"},
                    "new_text": {"type": "string", "description": "替换后的新文本"},
                    "replace_all": {"type": "boolean", "description": "可选：是否替换全部匹配项"},
                },
                "required": ["path", "old_text", "new_text"],
            },
        )
        async def local_edit(args):
            out, ok = await LOCAL_BRIDGE.call_tool(
                inp.user_id,
                "local_edit",
                dict(args or {}),
                default_cwd=inp.local_cwd,
                timeout=60.0,
            )
            return {"content": [{"type": "text", "text": out}], "is_error": not ok}

        @tool(
            "local_list",
            "列出用户 Windows 电脑上的目录内容（自动跳过 .git / node_modules / target / __pycache__）。",
            {
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "可选：目录路径（默认工作目录或 %USERPROFILE%）"},
                    "max_depth": {"type": "integer", "description": "可选：遍历深度（默认 2，最大 5）"},
                },
            },
        )
        async def local_list(args):
            out, ok = await LOCAL_BRIDGE.call_tool(
                inp.user_id,
                "local_list",
                dict(args or {}),
                default_cwd=inp.local_cwd,
                timeout=60.0,
            )
            return {"content": [{"type": "text", "text": out}], "is_error": not ok}

        @tool(
            "local_search",
            "在用户 Windows 电脑上按文件名（mode='name'）或文件内容（mode='content'，默认）递归搜索。",
            {
                "type": "object",
                "properties": {
                    "pattern": {"type": "string", "description": "搜索关键词（大小写不敏感子串）"},
                    "path": {"type": "string", "description": "可选：搜索根目录"},
                    "mode": {"type": "string", "enum": ["content", "name"], "description": "可选：content（默认）或 name"},
                },
                "required": ["pattern"],
            },
        )
        async def local_search(args):
            out, ok = await LOCAL_BRIDGE.call_tool(
                inp.user_id,
                "local_search",
                dict(args or {}),
                default_cwd=inp.local_cwd,
                timeout=90.0,
            )
            return {"content": [{"type": "text", "text": out}], "is_error": not ok}

        @tool(
            "local_open",
            "使用 Windows 默认程序打开用户电脑上的本地文件、文件夹、应用或网址。",
            {
                "type": "object",
                "properties": {
                    "target": {"type": "string", "description": "要打开的路径、文件或 URL"},
                },
                "required": ["target"],
            },
        )
        async def local_open(args):
            out, ok = await LOCAL_BRIDGE.call_tool(
                inp.user_id,
                "local_open",
                dict(args or {}),
                default_cwd=inp.local_cwd,
                timeout=30.0,
            )
            return {"content": [{"type": "text", "text": out}], "is_error": not ok}

        @tool(
            "local_browser",
            "控制用户 Windows 电脑上的真实 Chrome/Edge 浏览器（CDP）。未启动时会自动打开独立配置目录浏览器并保留登录态。"
            "action 支持：launch / status / tabs / new_tab / select_tab / close_tab / navigate / back / forward / reload / snapshot / click / fill / press_key / scroll / eval / screenshot / wait。",
            {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "enum": [
                            "launch", "status", "tabs", "new_tab", "select_tab", "close_tab",
                            "navigate", "back", "forward", "reload", "snapshot", "click",
                            "fill", "press_key", "scroll", "eval", "screenshot", "wait",
                        ],
                        "description": "浏览器操作类型",
                    },
                    "url": {"type": "string", "description": "navigate / new_tab 的目标网址"},
                    "tab_id": {"type": "string", "description": "可选：目标标签页 ID（默认当前活动标签页）"},
                    "ref": {"type": "integer", "description": "snapshot 返回的元素编号（用于 click / fill）"},
                    "selector": {"type": "string", "description": "可选：CSS 选择器（用于 click / fill / wait）"},
                    "text": {"type": "string", "description": "click 按可见文本点击，或 fill 要输入的文本"},
                    "x": {"type": "number", "description": "可选：click 的页面 X 坐标"},
                    "y": {"type": "number", "description": "可选：click 的页面 Y 坐标"},
                    "clear": {"type": "boolean", "description": "fill 前是否清空原值（默认 true）"},
                    "press_enter": {"type": "boolean", "description": "fill 后是否按回车（默认 false）"},
                    "key": {"type": "string", "description": "press_key 按键名（如 Enter/Tab/Escape/Backspace/ArrowDown）"},
                    "direction": {"type": "string", "enum": ["down", "up", "top", "bottom"], "description": "scroll 方向"},
                    "amount": {"type": "integer", "description": "scroll 像素距离（默认 600）"},
                    "script": {"type": "string", "description": "eval 要执行的 JavaScript 表达式"},
                    "path": {"type": "string", "description": "screenshot 保存路径（可选，默认临时目录 PNG）"},
                    "full_page": {"type": "boolean", "description": "screenshot 是否截取整页（默认 false）"},
                    "ms": {"type": "integer", "description": "wait 毫秒数（默认 1000，上限 15000）"},
                    "timeout_sec": {"type": "integer", "description": "wait 等待选择器超时秒数（默认 10）"},
                },
                "required": ["action"],
            },
        )
        async def local_browser(args):
            out, ok = await LOCAL_BRIDGE.call_tool(
                inp.user_id,
                "local_browser",
                dict(args or {}),
                default_cwd=inp.local_cwd,
                timeout=60.0,
            )
            return {"content": [{"type": "text", "text": out}], "is_error": not ok}

        tool_list.extend([local_exec, local_read, local_write, local_edit, local_list, local_search, local_open, local_browser])

    return create_sdk_mcp_server("xuyu", tools=tool_list)
