"""跨对话 SQLite 检索与任务只读视图 Mixin。"""
from __future__ import annotations

import re
import time

from .config import _loads_json, strip_hidden


class SearchMixin:
    """按账号严格隔离的历史对话搜索、分页读取与任务状态视图。"""

    @staticmethod
    def _ago(t):
        if not t:
            return "?"
        s = int(time.time() - t)
        if s < 60:
            return f"{s}秒"
        if s < 3600:
            return f"{s // 60}分{s % 60}秒"
        return f"{s // 3600}小时{s % 3600 // 60}分"

    @staticmethod
    def _fmt_ts(t) -> str:
        if not t:
            return "未知时间"
        try:
            return time.strftime("%Y-%m-%d %H:%M", time.localtime(float(t)))
        except Exception:
            return "未知时间"

    @staticmethod
    def _snippet(text: str, terms: list[str], max_len: int = 180) -> str:
        clean = " ".join(strip_hidden(text or "").split())
        if not clean:
            return ""
        low = clean.lower()
        pos = -1
        for term in terms:
            idx = low.find(term.lower())
            if idx != -1 and (pos == -1 or idx < pos):
                pos = idx
        if pos == -1 or len(clean) <= max_len:
            return clean[:max_len] + ("…" if len(clean) > max_len else "")
        half = max_len // 2
        start = max(0, pos - half)
        end = min(len(clean), start + max_len)
        if end - start < max_len:
            start = max(0, end - max_len)
        prefix = "…" if start > 0 else ""
        suffix = "…" if end < len(clean) else ""
        return prefix + clean[start:end] + suffix

    def search_conversations(self, query: str, limit: int = 8, exclude_conv_id: str = "") -> str:
        """在当前账号的 SQLite 历史对话与消息中按关键词搜索（支持多词 AND 优先、OR 回退）。"""
        q = (query or "").strip()
        if not q:
            return "请提供要搜索的关键词。"
        try:
            lim = max(1, min(int(limit or 8), 15))
        except (TypeError, ValueError):
            lim = 8

        terms = [t for t in re.split(r"[\s,，、]+", q) if t][:6]
        if not terms:
            return "请提供有效的搜索关键词。"

        def _escape_like(s: str) -> str:
            return s.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")

        def _run_search(match_all: bool) -> list[dict]:
            joiner = " AND " if match_all else " OR "
            msg_conds, msg_args = [], []
            title_conds, title_args = [], []
            for t in terms:
                pat = f"%{_escape_like(t)}%"
                msg_conds.append("m.content LIKE ? ESCAPE '\\'")
                msg_args.append(pat)
                title_conds.append("c.title LIKE ? ESCAPE '\\'")
                title_args.append(pat)

            excl_sql = " AND c.id != ?" if exclude_conv_id else ""
            excl_args = [exclude_conv_id] if exclude_conv_id else []

            # 1) 命中的消息行
            m_rows = self.q(
                f"""SELECT m.conv_id, m.ord, m.role, m.content, m.created_at,
                           c.title, c.updated_at
                    FROM messages m
                    JOIN conversations c ON c.id = m.conv_id
                    WHERE COALESCE(c.ephemeral, 0) = 0
                      AND m.content != ''
                      AND m.status IN ('done', 'stopped')
                      AND ({joiner.join(msg_conds)}){excl_sql}
                    ORDER BY c.updated_at DESC, m.ord DESC
                    LIMIT 120""",
                tuple(msg_args + excl_args),
            )
            # 2) 命中的对话标题
            t_rows = self.q(
                f"""SELECT c.id AS conv_id, c.title, c.updated_at
                    FROM conversations c
                    WHERE COALESCE(c.ephemeral, 0) = 0
                      AND ({joiner.join(title_conds)}){excl_sql}
                    ORDER BY c.updated_at DESC
                    LIMIT 30""",
                tuple(title_args + excl_args),
            )

            grouped: dict[str, dict] = {}
            for r in t_rows:
                cid = r["conv_id"]
                grouped[cid] = {
                    "conv_id": cid,
                    "title": r["title"] or "新对话",
                    "updated_at": r["updated_at"] or 0,
                    "title_hit": True,
                    "hits": [],
                }
            for r in m_rows:
                cid = r["conv_id"]
                g = grouped.setdefault(cid, {
                    "conv_id": cid,
                    "title": r["title"] or "新对话",
                    "updated_at": r["updated_at"] or 0,
                    "title_hit": False,
                    "hits": [],
                })
                if len(g["hits"]) < 2:
                    g["hits"].append(r)

            items = list(grouped.values())
            items.sort(key=lambda x: (1 if x["title_hit"] else 0, len(x["hits"]), x["updated_at"]), reverse=True)
            return items[:lim]

        matches = _run_search(match_all=True)
        fallback_or = False
        if not matches and len(terms) > 1:
            matches = _run_search(match_all=False)
            fallback_or = True

        if not matches:
            return f"在当前账号的其他历史对话中，没有找到包含「{q}」的内容。"

        head = f"在历史对话中找到 {len(matches)} 个相关会话（关键词：{q}" + ("，已放宽为任一词匹配" if fallback_or else "") + "）："
        lines = [head]
        for idx, item in enumerate(matches, 1):
            cid = item["conv_id"]
            cnt_row = self.q1(
                "SELECT COUNT(*) AS n FROM messages WHERE conv_id=? AND status IN ('done','stopped') AND content!=''",
                (cid,),
            )
            msg_cnt = int(cnt_row["n"]) if cnt_row else 0
            lines.append(
                f"{idx}. 「{item['title']}」 (conv_id={cid} | 更新于 {self._fmt_ts(item['updated_at'])} | 共 {msg_cnt} 条消息)"
            )
            if item["hits"]:
                for h in item["hits"]:
                    role_lbl = {"user": "用户", "assistant": "助手", "artifact_event": "工件提交"}.get(h["role"], h["role"])
                    snip = self._snippet(h["content"], terms, max_len=160)
                    lines.append(f"   - [#{h['ord']} {role_lbl}] {snip}")
            else:
                last_m = self.q1(
                    "SELECT ord, role, content FROM messages WHERE conv_id=? AND role != 'artifact_event' AND content != '' ORDER BY ord DESC LIMIT 1",
                    (cid,),
                )
                if last_m:
                    snip = self._snippet(last_m["content"], terms, max_len=140)
                    lines.append(f"   - [标题命中 · 最新] {snip}")
        lines.append("提示：如需查看某条对话的详细上下文，请调用 read_conversation(conversation=conv_id) 工具。")
        return "\n".join(lines)

    def search_conversations_json(self, query: str, limit: int = 20) -> list[dict]:
        """跨对话全文检索（返回结构化 JSON，含命中 message_id 与摘要供客户端直跳）。"""
        q = (query or "").strip()
        if not q:
            return []
        try:
            lim = max(1, min(int(limit or 20), 40))
        except (TypeError, ValueError):
            lim = 20

        terms = [t for t in re.split(r"[\s,，、]+", q) if t][:6]
        if not terms:
            return []

        def _escape_like(s: str) -> str:
            return s.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")

        def _run(match_all: bool) -> list[dict]:
            joiner = " AND " if match_all else " OR "
            msg_conds, msg_args = [], []
            title_conds, title_args = [], []
            for t in terms:
                pat = f"%{_escape_like(t)}%"
                msg_conds.append("m.content LIKE ? ESCAPE '\\'")
                msg_args.append(pat)
                title_conds.append("c.title LIKE ? ESCAPE '\\'")
                title_args.append(pat)

            m_rows = self.q(
                f"""SELECT m.id AS message_id, m.conv_id, m.ord, m.role, m.content, m.created_at,
                           c.title, c.updated_at, COALESCE(c.pinned, 0) AS pinned
                    FROM messages m
                    JOIN conversations c ON c.id = m.conv_id
                    WHERE COALESCE(c.ephemeral, 0) = 0
                      AND m.content != ''
                      AND m.status IN ('done', 'stopped')
                      AND ({joiner.join(msg_conds)})
                    ORDER BY c.updated_at DESC, m.ord DESC
                    LIMIT 160""",
                tuple(msg_args),
            )
            t_rows = self.q(
                f"""SELECT c.id AS conv_id, c.title, c.updated_at, COALESCE(c.pinned, 0) AS pinned
                    FROM conversations c
                    WHERE COALESCE(c.ephemeral, 0) = 0
                      AND ({joiner.join(title_conds)})
                    ORDER BY c.updated_at DESC
                    LIMIT 40""",
                tuple(title_args),
            )

            grouped: dict[str, dict] = {}
            for r in t_rows:
                cid = r["conv_id"]
                grouped[cid] = {
                    "conv_id": cid,
                    "title": r["title"] or "新对话",
                    "updated_at": r["updated_at"] or 0,
                    "pinned": bool(r.get("pinned")),
                    "title_hit": True,
                    "hits": [],
                }
            for r in m_rows:
                cid = r["conv_id"]
                g = grouped.setdefault(cid, {
                    "conv_id": cid,
                    "title": r["title"] or "新对话",
                    "updated_at": r["updated_at"] or 0,
                    "pinned": bool(r.get("pinned")),
                    "title_hit": False,
                    "hits": [],
                })
                if len(g["hits"]) < 3:
                    g["hits"].append({
                        "message_id": r["message_id"],
                        "ord": int(r["ord"] or 0),
                        "role": str(r["role"] or ""),
                        "snippet": self._snippet(str(r["content"] or ""), terms, max_len=120),
                        "created_at": r.get("created_at") or 0,
                    })

            items = list(grouped.values())
            items.sort(
                key=lambda x: (1 if x["pinned"] else 0, 1 if x["title_hit"] else 0, len(x["hits"]), x["updated_at"]),
                reverse=True,
            )
            return items[:lim]

        matches = _run(match_all=True)
        if not matches and len(terms) > 1:
            matches = _run(match_all=False)
        return matches

    def recent_conversations(self, limit: int = 10, exclude_conv_id: str = "") -> str:
        """按最近更新时间列出当前账号的其他历史对话。"""
        try:
            lim = max(1, min(int(limit or 10), 25))
        except (TypeError, ValueError):
            lim = 10

        if exclude_conv_id:
            rows = self.q(
                """SELECT c.id, c.title, c.model, c.updated_at,
                          (SELECT COUNT(*) FROM messages m WHERE m.conv_id=c.id AND m.status IN ('done','stopped') AND m.content!='') AS msg_count,
                          (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role='user' AND m.content!='' ORDER BY m.ord ASC LIMIT 1) AS first_user,
                          (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role!='artifact_event' AND m.content!='' ORDER BY m.ord DESC LIMIT 1) AS last_preview
                   FROM conversations c
                   WHERE COALESCE(c.ephemeral, 0) = 0 AND c.id != ?
                   ORDER BY c.updated_at DESC
                   LIMIT ?""",
                (exclude_conv_id, lim),
            )
        else:
            rows = self.q(
                """SELECT c.id, c.title, c.model, c.updated_at,
                          (SELECT COUNT(*) FROM messages m WHERE m.conv_id=c.id AND m.status IN ('done','stopped') AND m.content!='') AS msg_count,
                          (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role='user' AND m.content!='' ORDER BY m.ord ASC LIMIT 1) AS first_user,
                          (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role!='artifact_event' AND m.content!='' ORDER BY m.ord DESC LIMIT 1) AS last_preview
                   FROM conversations c
                   WHERE COALESCE(c.ephemeral, 0) = 0
                   ORDER BY c.updated_at DESC
                   LIMIT ?""",
                (lim,),
            )

        if not rows:
            return "当前账号还没有其他历史对话。"

        lines = [f"当前账号最近 {len(rows)} 条历史对话（按最近活跃排序）："]
        for idx, r in enumerate(rows, 1):
            preview_src = r.get("last_preview") or r.get("first_user") or ""
            preview = self._snippet(preview_src, [], max_len=90)
            lines.append(
                f"{idx}. 「{r['title'] or '新对话'}」 (conv_id={r['id']} | {self._fmt_ts(r['updated_at'])} | {int(r.get('msg_count') or 0)} 条消息)"
            )
            if preview:
                lines.append(f"   摘要：{preview}")
        lines.append("提示：可用 read_conversation(conversation=conv_id) 工具读取具体内容。")
        return "\n".join(lines)

    def read_conversation(self, key: str, offset: int = 0, limit: int = 12, from_end: bool = False) -> str:
        """按 conv_id 或标题分页读取当前账号某条历史对话的具体消息（含产物标题）。"""
        key = (key or "").strip()
        if not key:
            return "请提供对话的 conv_id 或标题关键词。"
        conv = self.q1("SELECT * FROM conversations WHERE id=?", (key,)) or \
            self.q1("SELECT * FROM conversations WHERE title LIKE ? ORDER BY updated_at DESC LIMIT 1", (f"%{key}%",))
        if not conv:
            return f"在当前账号中未找到 ID 或标题匹配「{key}」的对话。"

        try:
            lim = max(1, min(int(limit or 12), 30))
        except (TypeError, ValueError):
            lim = 12
        try:
            off = max(0, int(offset or 0))
        except (TypeError, ValueError):
            off = 0

        all_rows = self.q(
            """SELECT ord, role, content, artifacts_json, cards_json, created_at
               FROM messages
               WHERE conv_id=? AND status IN ('done','stopped')
                 AND (content != '' OR artifacts_json != '[]' OR cards_json != '[]')
               ORDER BY ord ASC""",
            (conv["id"],),
        )
        total = len(all_rows)
        if total == 0:
            return f"对话「{conv['title']}」(conv_id={conv['id']}) 暂无已完成的消息。"

        if from_end:
            start = max(0, total - lim)
            chunk = all_rows[start:]
        else:
            start = min(off, total)
            chunk = all_rows[start:start + lim]

        header = (
            f"对话「{conv['title']}」(conv_id={conv['id']} | 更新于 {self._fmt_ts(conv['updated_at'])} | "
            f"共 {total} 条消息，当前展示第 {start + 1}～{start + len(chunk)} 条)："
        )
        lines = [header]
        budget = 14000
        used = len(header)
        shown = 0
        for r in chunk:
            role_lbl = {"user": "用户", "assistant": "助手", "artifact_event": "工件提交"}.get(r["role"], r["role"])
            ts = self._fmt_ts(r.get("created_at"))
            body = strip_hidden(r.get("content") or "").strip()
            if len(body) > 1600:
                body = body[:1600] + "…（单条过长已截断）"
            extras = []
            for a in _loads_json(r.get("artifacts_json"), []):
                if isinstance(a, dict):
                    extras.append(f"产物:{a.get('title') or a.get('name') or a.get('id')}")
            for c in _loads_json(r.get("cards_json"), []):
                if isinstance(c, dict):
                    extras.append(f"卡片:{c.get('title') or c.get('type')}")
            extra_str = f"  [{', '.join(extras)}]" if extras else ""
            block = f"\n[#{r['ord']} {role_lbl} · {ts}]{extra_str}\n{body or '（无文本正文）'}"
            if used + len(block) > budget and shown > 0:
                lines.append("\n…（已达到单次读取字符上限，请调整 offset 继续分页读取）")
                break
            lines.append(block)
            used += len(block)
            shown += 1

        remaining = total - (start + shown)
        if remaining > 0:
            lines.append(f"\n（后面还有 {remaining} 条消息，可传 offset={start + shown} 继续读取，或传 from_end=true 直接读最后几条）")
        return "\n".join(lines)

    def describe_tasks(self, current_task=None, brief=False):
        with self.lock:
            cur_run_id = next((rid for rid, meta in self.live_runs.items() if meta.get("task_id") == current_task), None)
        rows = self.q(
            """SELECT r.id, r.status, r.model, r.created_at, r.started_at, r.finished_at,
                      r.user_text, r.progress_text, c.title
               FROM runs r LEFT JOIN conversations c ON c.id=r.conv_id
               WHERE r.status IN ('running','queued') OR r.finished_at > ?
               ORDER BY r.created_at DESC LIMIT 20""",
            (time.time() - 6 * 3600,),
        )
        if brief:
            active_rows = [r for r in rows if r["status"] in ("running", "queued") and r["id"] != cur_run_id]
            return "\n".join(
                f"- 「{r['title']}」{'在跑' if r['status'] == 'running' else '排队中'}，"
                f"已 {self._ago(r['started_at'] or r['created_at'])}：{(r['user_text'] or '')[:40]}"
                for r in active_rows
            )
        lines = []
        for r in rows:
            mark = "（就是你现在这条）" if r["id"] == cur_run_id else ""
            if r["status"] == "running":
                head = f"● 在跑 {self._ago(r['started_at'] or r['created_at'])}"
                if r.get("progress_text"):
                    head += f"（{r['progress_text']}）"
            elif r["status"] == "queued":
                head = "○ 排队中"
            else:
                head = {"done": "✓ 完成", "stopped": "■ 已停止", "error": "✗ 出错"}.get(r["status"], r["status"])
                head += f"（{self._ago(r['finished_at'])}前）"
            lines.append(f"{head} 对话「{r['title']}」{mark} 模型 {r['model']}\n  用户说：{(r['user_text'] or '')[:80]}")
        return "\n".join(lines) or "最近 6 小时没有任务。"

    def task_detail(self, key: str):
        key = key.strip()
        conv = self.q1("SELECT * FROM conversations WHERE id=?", (key,)) or \
            self.q1("SELECT * FROM conversations WHERE title LIKE ? ORDER BY updated_at DESC LIMIT 1", (f"%{key}%",))
        if not conv:
            return f"没找到标题包含“{key}”的对话。"
        run = self.q1("SELECT * FROM runs WHERE conv_id=? ORDER BY created_at DESC LIMIT 1", (conv["id"],))
        if not run:
            return f"对话「{conv['title']}」还没有任务。"
        out = [
            f"对话「{conv['title']}」最近一次任务：{run['status']}，模型 {run['model']}",
            f"用户说：{(run['user_text'] or '')[:300]}",
        ]
        if run.get("progress_text"):
            out.append(f"当前进度：{run['progress_text']}")
        msg = self.q1("SELECT content, trace_json, steps_json FROM messages WHERE id=?", (run["asst_msg_id"],))
        if msg:
            steps = _loads_json(msg.get("steps_json"), [])
            if steps:
                out.append("步骤：")
                for st in steps[-20:]:
                    out.append(f"  · {st.get('name')} {st.get('detail') or ''}".rstrip())
            if msg.get("content"):
                out.append("回答：" + msg["content"][:1500])
        if run["error"]:
            out.append("错误：" + run["error"])
        return "\n".join(out)
