"""自定义 MCP 服务校验、实时探测与账号级持久化/OAuth 桥接 Mixin。"""
from __future__ import annotations

import asyncio
import json
import os
import re
import time
import uuid

from engines._common import validate_url_target
from mcp_oauth import (
    oauth_public_dto,
    refresh_oauth_token,
    start_oauth_flow,
)

from .config import _loads_json, log


MCP_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,39}$")


def normalize_mcp_payload(body: dict, tools_mode: str, existing: dict | None = None) -> tuple[dict | None, str | None, int]:
    """校验并规范化单个 MCP 服务配置，按账号权限隔离（safe 模式禁止 stdio）。"""
    ex_cfg = _loads_json(existing.get("config_json"), {}) if existing else {}
    name = str(body.get("name") if "name" in body else (existing["name"] if existing else "")).strip()
    if not name or not MCP_NAME_RE.match(name):
        return None, "MCP 名称仅支持 1-40 位字母、数字、下划线或短横线，且需以字母或数字开头。", 400
    if name.lower() == "xuyu":
        return None, "名称 xuyu 为系统内置保留名，请换一个名称。", 400

    raw_t = body.get("transport") if "transport" in body else body.get("type")
    if raw_t is None and existing:
        raw_t = existing["transport"]
    transport = str(raw_t or "").strip().lower()
    if transport in ("streamable_http", "streamable-http", "streamablehttp"):
        transport = "http"
    if not transport:
        if body.get("command") or ex_cfg.get("command"):
            transport = "stdio"
        elif body.get("url") or ex_cfg.get("url"):
            u0 = str(body.get("url") or ex_cfg.get("url") or "").lower()
            transport = "sse" if "/sse" in u0 else "http"
    if transport not in ("http", "sse", "stdio"):
        return None, "传输类型仅支持 http、sse 或 stdio。", 400

    if transport == "stdio" and tools_mode != "full":
        return None, "当前账号为安全模式，仅支持远程 HTTP / SSE MCP；本地 Stdio MCP 仅完整权限账号可用。", 403

    enabled = bool(body["enabled"]) if "enabled" in body else (bool(existing["enabled"]) if existing else True)

    def _clean_str_map(val) -> dict[str, str]:
        if not isinstance(val, dict):
            return {}
        out: dict[str, str] = {}
        for k, v in val.items():
            ks = str(k or "").strip()
            if not ks:
                continue
            out[ks] = str(v if v is not None else "")
        return out

    if transport in ("http", "sse"):
        url = str(body.get("url") if "url" in body else ex_cfg.get("url", "")).strip()
        if not url or not url.lower().startswith(("http://", "https://")):
            return None, "远程 MCP 的 URL 必须以 http:// 或 https:// 开头。", 400
        ok_url, url_err = validate_url_target(url, allow_private=(tools_mode == "full"))
        if not ok_url:
            return None, url_err, 403
        headers = _clean_str_map(body["headers"]) if "headers" in body else _clean_str_map(ex_cfg.get("headers"))
        cfg: dict = {"url": url}
        if headers:
            cfg["headers"] = headers
        oauth = dict(ex_cfg.get("oauth")) if isinstance(ex_cfg.get("oauth"), dict) else {}
        old_url = str(ex_cfg.get("url") or "").strip()
        if old_url and old_url != url:
            for k in ("access_token", "refresh_token", "expires_at", "authorized_at", "authorization_endpoint", "token_endpoint", "registration_endpoint", "issuer", "resource"):
                oauth.pop(k, None)
        if "oauth_client_id" in body:
            cid = str(body.get("oauth_client_id") or "").strip()
            if cid:
                oauth["client_id"] = cid
                oauth["manual_client"] = True
            else:
                oauth.pop("client_id", None)
                oauth["manual_client"] = False
        if "oauth_client_secret" in body:
            csec = str(body.get("oauth_client_secret") or "").strip()
            if csec:
                oauth["client_secret"] = csec
        if body.get("oauth_clear_secret"):
            oauth.pop("client_secret", None)
        if "oauth_scope" in body:
            sc = str(body.get("oauth_scope") or "").strip()
            if sc:
                oauth["scope"] = sc
            else:
                oauth.pop("scope", None)
        if oauth:
            cfg["oauth"] = oauth
    else:
        command = str(body.get("command") if "command" in body else ex_cfg.get("command", "")).strip()
        if not command:
            return None, "Stdio MCP 必须填写启动命令（command），如 npx、uvx 或 python3。", 400
        if "args" in body:
            raw_args = body.get("args")
            if isinstance(raw_args, str):
                args = [a for a in raw_args.split() if a]
            elif isinstance(raw_args, list):
                args = [str(a) for a in raw_args if str(a).strip()]
            else:
                args = []
        else:
            args = [str(a) for a in (ex_cfg.get("args") or [])]
        env = _clean_str_map(body["env"]) if "env" in body else _clean_str_map(ex_cfg.get("env"))
        cfg = {"command": command, "args": args}
        if env:
            cfg["env"] = env

    return {"name": name, "transport": transport, "config": cfg, "enabled": enabled}, None, 200


async def probe_mcp_server(transport: str, cfg: dict, allow_private: bool = False) -> tuple[bool, dict]:
    """真实执行一次 MCP 握手与 tools/list 探测，返回连通状态与工具清单。"""
    from mcp import ClientSession

    if transport in ("http", "sse"):
        ok_url, url_err = validate_url_target(str(cfg.get("url") or ""), allow_private=allow_private)
        if not ok_url:
            return False, {"error": {"message": url_err}}

    t0 = time.time()

    async def _run() -> list[dict]:
        if transport == "http":
            import httpx2
            from mcp.client.streamable_http import streamable_http_client

            headers = cfg.get("headers") or {}
            async with httpx2.AsyncClient(headers=headers, timeout=10.0, follow_redirects=False) as hclient:
                async with streamable_http_client(cfg["url"], http_client=hclient) as streams:
                    r_stream, w_stream = streams[0], streams[1]
                    async with ClientSession(r_stream, w_stream) as session:
                        await session.initialize()
                        res = await session.list_tools()
                        return [
                            {"name": t.name, "description": (t.description or "")[:120]}
                            for t in (res.tools or [])
                        ]
        elif transport == "sse":
            from mcp.client.sse import sse_client

            headers = cfg.get("headers") or None
            async with sse_client(cfg["url"], headers=headers, timeout=8.0, sse_read_timeout=12.0) as streams:
                r_stream, w_stream = streams[0], streams[1]
                async with ClientSession(r_stream, w_stream) as session:
                    await session.initialize()
                    res = await session.list_tools()
                    return [
                        {"name": t.name, "description": (t.description or "")[:120]}
                        for t in (res.tools or [])
                    ]
        elif transport == "stdio":
            from mcp.client.stdio import StdioServerParameters, stdio_client

            merged_env = dict(os.environ)
            merged_env.update(cfg.get("env") or {})
            params = StdioServerParameters(
                command=cfg["command"],
                args=list(cfg.get("args") or []),
                env=merged_env,
            )
            async with stdio_client(params) as (r_stream, w_stream):
                async with ClientSession(r_stream, w_stream) as session:
                    await session.initialize()
                    res = await session.list_tools()
                    return [
                        {"name": t.name, "description": (t.description or "")[:120]}
                        for t in (res.tools or [])
                    ]
        else:
            raise ValueError(f"不支持的传输类型：{transport}")

    try:
        tools = await asyncio.wait_for(_run(), timeout=14.0)
        elapsed_ms = int((time.time() - t0) * 1000)
        return True, {
            "ok": True,
            "elapsed_ms": elapsed_ms,
            "tool_count": len(tools),
            "tools": tools[:40],
        }
    except asyncio.TimeoutError:
        return False, {"error": {"message": "连接 MCP 超时（14 秒），请检查地址、鉴权头或命令是否可用。"}}
    except Exception as e:
        msg = str(e).strip() or type(e).__name__
        if hasattr(e, "exceptions") and getattr(e, "exceptions"):
            first = e.exceptions[0]
            msg = str(first).strip() or type(first).__name__
        if transport in ("http", "sse") and re.search(r"\b401\b|unauthorized|invalid_token", msg, re.I):
            return False, {
                "error": {"message": "MCP 需要 OAuth 授权（401），请点击卡片上的「OAuth 授权」完成登录。"},
                "needs_oauth": True,
            }
        return False, {"error": {"message": f"MCP 连接失败：{msg[:220]}"}}



class MCPMixin:
    """自定义 MCP 服务管理（按账号物理隔离，safe 模式自动屏蔽 stdio）。"""

    @staticmethod
    def _mcp_dto(row: dict, tools_mode: str) -> dict:
        cfg = _loads_json(row.get("config_json"), {})
        transport = row["transport"]
        allowed = (transport != "stdio") or (tools_mode == "full")
        return {
            "id": row["id"],
            "name": row["name"],
            "transport": transport,
            "url": cfg.get("url") or "",
            "headers": cfg.get("headers") or {},
            "command": cfg.get("command") or "",
            "args": cfg.get("args") or [],
            "env": cfg.get("env") or {},
            "enabled": bool(row.get("enabled", 1)),
            "allowed": allowed,
            "oauth": oauth_public_dto(cfg.get("oauth")),
            "created_at": row["created_at"],
            "updated_at": row["updated_at"],
        }

    def list_mcp_servers(self, tools_mode: str) -> list[dict]:
        rows = self.q("SELECT * FROM mcp_servers ORDER BY created_at DESC")
        return [self._mcp_dto(r, tools_mode) for r in rows]

    def create_mcp_server(self, body: dict, tools_mode: str) -> tuple[int, dict]:
        parsed, err, code = normalize_mcp_payload(body, tools_mode)
        if err or not parsed:
            return code, {"error": {"message": err or "配置无效。"}}
        dup = self.q1("SELECT id FROM mcp_servers WHERE LOWER(name)=LOWER(?)", (parsed["name"],))
        if dup:
            return 409, {"error": {"message": f"已存在同名 MCP「{parsed['name']}」。"}}
        mid = "mcp_" + uuid.uuid4().hex[:12]
        now = time.time()
        with self.lock:
            self.db.execute(
                "INSERT INTO mcp_servers(id, name, transport, config_json, enabled, created_at, updated_at) "
                "VALUES(?,?,?,?,?,?,?)",
                (
                    mid,
                    parsed["name"],
                    parsed["transport"],
                    json.dumps(parsed["config"], ensure_ascii=False),
                    1 if parsed["enabled"] else 0,
                    now,
                    now,
                ),
            )
            row = dict(self.db.execute("SELECT * FROM mcp_servers WHERE id=?", (mid,)).fetchone())
        return 201, {"server": self._mcp_dto(row, tools_mode)}

    def update_mcp_server(self, mid: str, body: dict, tools_mode: str) -> tuple[int, dict]:
        existing = self.q1("SELECT * FROM mcp_servers WHERE id=?", (mid,))
        if not existing:
            return 404, {"error": {"message": "没有这个 MCP 配置。"}}
        parsed, err, code = normalize_mcp_payload(body, tools_mode, existing=existing)
        if err or not parsed:
            return code, {"error": {"message": err or "配置无效。"}}
        dup = self.q1("SELECT id FROM mcp_servers WHERE LOWER(name)=LOWER(?) AND id!=?", (parsed["name"], mid))
        if dup:
            return 409, {"error": {"message": f"已存在同名 MCP「{parsed['name']}」。"}}
        now = time.time()
        with self.lock:
            self.db.execute(
                "UPDATE mcp_servers SET name=?, transport=?, config_json=?, enabled=?, updated_at=? WHERE id=?",
                (
                    parsed["name"],
                    parsed["transport"],
                    json.dumps(parsed["config"], ensure_ascii=False),
                    1 if parsed["enabled"] else 0,
                    now,
                    mid,
                ),
            )
            row = dict(self.db.execute("SELECT * FROM mcp_servers WHERE id=?", (mid,)).fetchone())
        return 200, {"server": self._mcp_dto(row, tools_mode)}

    def delete_mcp_server(self, mid: str) -> tuple[int, dict]:
        existing = self.q1("SELECT id FROM mcp_servers WHERE id=?", (mid,))
        if not existing:
            return 404, {"error": {"message": "没有这个 MCP 配置。"}}
        self.x("DELETE FROM mcp_servers WHERE id=?", (mid,))
        return 200, {"ok": True}

    def import_mcp_json(self, raw_text: str, tools_mode: str) -> tuple[int, dict]:
        """一键导入 Claude Desktop / Cursor 标准 mcpServers JSON 配置。"""
        txt = (raw_text or "").strip()
        if not txt:
            return 400, {"error": {"message": "请粘贴 JSON 配置内容。"}}
        try:
            obj = json.loads(txt)
        except ValueError as e:
            return 400, {"error": {"message": f"JSON 解析失败：{e}"}}
        if not isinstance(obj, dict):
            return 400, {"error": {"message": "JSON 顶层必须是对象（如 {\"mcpServers\": {...}}）。"}}
        servers_map = obj.get("mcpServers") if isinstance(obj.get("mcpServers"), dict) else obj
        if not servers_map:
            return 400, {"error": {"message": "没有在 JSON 中找到任何 MCP 服务项。"}}

        imported: list[str] = []
        skipped: list[str] = []
        now = time.time()
        for raw_name, raw_cfg in servers_map.items():
            if not isinstance(raw_cfg, dict):
                skipped.append(f"{raw_name}（配置不是对象）")
                continue
            item_body = dict(raw_cfg)
            item_body["name"] = str(raw_name).strip()
            parsed, err, _ = normalize_mcp_payload(item_body, tools_mode)
            if err or not parsed:
                skipped.append(f"{raw_name}（{err}）")
                continue
            existing = self.q1("SELECT id FROM mcp_servers WHERE LOWER(name)=LOWER(?)", (parsed["name"],))
            with self.lock:
                if existing:
                    self.db.execute(
                        "UPDATE mcp_servers SET name=?, transport=?, config_json=?, enabled=?, updated_at=? WHERE id=?",
                        (
                            parsed["name"],
                            parsed["transport"],
                            json.dumps(parsed["config"], ensure_ascii=False),
                            1 if parsed["enabled"] else 0,
                            now,
                            existing["id"],
                        ),
                    )
                else:
                    mid = "mcp_" + uuid.uuid4().hex[:12]
                    self.db.execute(
                        "INSERT INTO mcp_servers(id, name, transport, config_json, enabled, created_at, updated_at) "
                        "VALUES(?,?,?,?,?,?,?)",
                        (
                            mid,
                            parsed["name"],
                            parsed["transport"],
                            json.dumps(parsed["config"], ensure_ascii=False),
                            1 if parsed["enabled"] else 0,
                            now,
                            now,
                        ),
                    )
            imported.append(parsed["name"])

        if not imported:
            reason = "；".join(skipped[:3]) or "无有效条目"
            return 400, {"error": {"message": f"未能导入任何 MCP：{reason}"}}
        return 200, {
            "imported": imported,
            "skipped": skipped,
            "data": self.list_mcp_servers(tools_mode),
        }

    def resolve_mcp_headers(self, row: dict, cfg: dict, allow_private: bool = False) -> dict[str, str]:
        """合并手动 Headers 与 OAuth access_token；令牌即将过期时自动 refresh 并回写 SQLite。"""
        headers = {str(k): str(v) for k, v in (cfg.get("headers") or {}).items() if str(k).strip()}
        oauth = cfg.get("oauth")
        if not isinstance(oauth, dict) or not str(oauth.get("access_token") or "").strip():
            return headers
        has_manual_auth = any(k.lower() == "authorization" for k in headers)
        if has_manual_auth:
            return headers

        exp = oauth.get("expires_at")
        try:
            exp_ts = float(exp) if exp is not None else None
        except (TypeError, ValueError):
            exp_ts = None

        if exp_ts is not None and exp_ts <= time.time() + 90 and oauth.get("refresh_token"):
            refreshed = refresh_oauth_token(oauth, allow_private=allow_private)
            if refreshed:
                new_cfg = dict(cfg)
                new_cfg["oauth"] = refreshed
                oauth = refreshed
                with self.lock:
                    self.db.execute(
                        "UPDATE mcp_servers SET config_json=?, updated_at=? WHERE id=?",
                        (json.dumps(new_cfg, ensure_ascii=False), time.time(), row["id"]),
                    )
                log(f"[mcp-oauth] user={self.user_id} mcp={row['name']} 已自动刷新 access_token")

        tok = str(oauth.get("access_token") or "").strip()
        tok_type = str(oauth.get("token_type") or "Bearer").strip() or "Bearer"
        if tok:
            headers["Authorization"] = f"{tok_type} {tok}"
        return headers

    def start_mcp_oauth(self, mid: str, tools_mode: str, public_api_base: str) -> tuple[int, dict]:
        row = self.q1("SELECT * FROM mcp_servers WHERE id=?", (mid,))
        if not row:
            return 404, {"error": {"message": "没有这个 MCP 配置。"}}
        if row["transport"] not in ("http", "sse"):
            return 400, {"error": {"message": "仅远程 HTTP / SSE MCP 支持 OAuth 授权。"}}
        cfg = _loads_json(row.get("config_json"), {})
        url = str(cfg.get("url") or "").strip()
        if not url:
            return 400, {"error": {"message": "请先填写远程 MCP 地址。"}}
        base = public_api_base.rstrip("/")
        redirect_uri = f"{base}/v2/mcp/oauth/callback"
        allow_priv = (tools_mode == "full")
        try:
            auth_url, updated_oauth = start_oauth_flow(
                user_id=self.user_id,
                mcp_id=mid,
                mcp_url=url,
                existing_oauth=cfg.get("oauth"),
                redirect_uri=redirect_uri,
                allow_private=allow_priv,
            )
        except ValueError as e:
            return 400, {"error": {"message": str(e)}}
        new_cfg = dict(cfg)
        new_cfg["oauth"] = updated_oauth
        with self.lock:
            self.db.execute(
                "UPDATE mcp_servers SET config_json=?, updated_at=? WHERE id=?",
                (json.dumps(new_cfg, ensure_ascii=False), time.time(), mid),
            )
        return 200, {"authorize_url": auth_url, "redirect_uri": redirect_uri}

    def complete_mcp_oauth(self, mid: str, token_data: dict, pending: dict) -> tuple[bool, str]:
        with self.lock:
            row = self.q1("SELECT * FROM mcp_servers WHERE id=?", (mid,))
            if not row:
                return False, ""
            cfg = _loads_json(row.get("config_json"), {})
            oauth = dict(cfg.get("oauth")) if isinstance(cfg.get("oauth"), dict) else {}
            oauth.update({
                "client_id": pending.get("client_id") or oauth.get("client_id") or "",
                "client_secret": pending.get("client_secret") or oauth.get("client_secret") or "",
                "redirect_uri": pending.get("redirect_uri") or oauth.get("redirect_uri") or "",
                "issuer": pending.get("issuer") or oauth.get("issuer") or "",
                "resource": pending.get("resource") or oauth.get("resource") or "",
                "authorization_endpoint": pending.get("authorization_endpoint") or oauth.get("authorization_endpoint") or "",
                "token_endpoint": pending.get("token_endpoint") or oauth.get("token_endpoint") or "",
                "registration_endpoint": pending.get("registration_endpoint") or oauth.get("registration_endpoint") or "",
            })
            oauth.update(token_data)
            cfg["oauth"] = oauth
            self.db.execute(
                "UPDATE mcp_servers SET config_json=?, updated_at=? WHERE id=?",
                (json.dumps(cfg, ensure_ascii=False), time.time(), mid),
            )
            return True, row["name"]

    def revoke_mcp_oauth(self, mid: str, tools_mode: str) -> tuple[int, dict]:
        with self.lock:
            row = self.q1("SELECT * FROM mcp_servers WHERE id=?", (mid,))
            if not row:
                return 404, {"error": {"message": "没有这个 MCP 配置。"}}
            cfg = _loads_json(row.get("config_json"), {})
            oauth = dict(cfg.get("oauth")) if isinstance(cfg.get("oauth"), dict) else {}
            for k in ("access_token", "refresh_token", "expires_at", "authorized_at"):
                oauth.pop(k, None)
            if oauth:
                cfg["oauth"] = oauth
            else:
                cfg.pop("oauth", None)
            self.db.execute(
                "UPDATE mcp_servers SET config_json=?, updated_at=? WHERE id=?",
                (json.dumps(cfg, ensure_ascii=False), time.time(), mid),
            )
            updated = dict(self.db.execute("SELECT * FROM mcp_servers WHERE id=?", (mid,)).fetchone())
        return 200, {"server": self._mcp_dto(updated, tools_mode)}

    def enabled_mcp_configs(self, tools_mode: str) -> dict[str, dict]:
        rows = self.q("SELECT * FROM mcp_servers WHERE enabled=1 ORDER BY created_at ASC")
        allow_priv = (tools_mode == "full")
        out: dict[str, dict] = {}
        for r in rows:
            t = r["transport"]
            if t == "stdio" and not allow_priv:
                continue
            cfg = _loads_json(r.get("config_json"), {})
            if t in ("http", "sse"):
                url = str(cfg.get("url") or "").strip()
                if not url:
                    continue
                entry: dict = {"type": t, "url": url}
                headers = self.resolve_mcp_headers(r, cfg, allow_private=allow_priv)
                if headers:
                    entry["headers"] = headers
                out[r["name"]] = entry
            elif t == "stdio":
                cmd = str(cfg.get("command") or "").strip()
                if not cmd:
                    continue
                entry = {"type": "stdio", "command": cmd}
                if cfg.get("args"):
                    entry["args"] = cfg["args"]
                if cfg.get("env"):
                    entry["env"] = cfg["env"]
                out[r["name"]] = entry
        return out
