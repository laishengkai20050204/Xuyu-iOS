#!/usr/bin/env python3
"""MCP OAuth 2.1 自动发现（RFC 9728 / RFC 8414）、动态客户端注册（RFC 7591）、
PKCE（S256）、授权码交换与无感令牌刷新。
"""
from __future__ import annotations

import base64
import hashlib
import html as _html
import json
import re
import secrets
import threading
import time
from urllib.parse import urlencode, urljoin, urlsplit

import httpx2 as httpx

from engines._common import validate_url_target

PENDING_TTL_SECONDS = 600
_PENDING_LOCK = threading.RLock()
_PENDING_OAUTH: dict[str, dict] = {}


def _prune_pending_locked(now: float) -> None:
    expired = [k for k, v in _PENDING_OAUTH.items() if now - float(v.get("created_at") or 0) > PENDING_TTL_SECONDS]
    for k in expired:
        _PENDING_OAUTH.pop(k, None)


def generate_pkce() -> tuple[str, str]:
    """生成 PKCE code_verifier 与 S256 code_challenge（无 '=' 填充）。"""
    verifier = secrets.token_urlsafe(48)
    digest = hashlib.sha256(verifier.encode("ascii")).digest()
    challenge = base64.urlsafe_b64encode(digest).rstrip(b"=").decode("ascii")
    return verifier, challenge


def parse_www_authenticate(header_val: str) -> dict[str, str]:
    """解析 HTTP WWW-Authenticate 响应头中的关键参数（resource_metadata / scope / realm / error）。"""
    out: dict[str, str] = {}
    if not header_val:
        return out
    for m in re.finditer(r'([a-zA-Z_][a-zA-Z0-9_-]*)\s*=\s*(?:"([^"]*)"|([^\s,]+))', header_val):
        key = m.group(1).lower()
        val = m.group(2) if m.group(2) is not None else (m.group(3) or "")
        out[key] = val.strip()
    return out


def _origin(url: str) -> str:
    p = urlsplit(url)
    return f"{p.scheme}://{p.netloc}"


def _well_known_urls(base_url: str, suffix: str) -> list[str]:
    p = urlsplit(base_url)
    origin = f"{p.scheme}://{p.netloc}"
    path = (p.path or "").rstrip("/")
    urls: list[str] = []
    if path and path != "/":
        urls.append(f"{origin}/.well-known/{suffix}{path}")
    urls.append(f"{origin}/.well-known/{suffix}")
    return urls


def _safe_get(
    client: httpx.Client,
    url: str,
    headers: dict[str, str],
    allow_private: bool,
    max_redirects: int = 5,
) -> httpx.Response | None:
    """带逐跳 SSRF 校验的 GET 请求，防止 302 跳转内网绕过校验。"""
    cur = str(url or "").strip()
    for _ in range(max_redirects + 1):
        ok, _ = validate_url_target(cur, allow_private=allow_private)
        if not ok:
            return None
        try:
            r = client.get(cur, headers=headers)
        except Exception:
            return None
        if r.status_code in (301, 302, 303, 307, 308):
            loc = (r.headers.get("Location") or r.headers.get("location") or "").strip()
            if not loc:
                return r
            cur = urljoin(cur, loc)
            continue
        return r
    return None


def _safe_get_json(client: httpx.Client, url: str, allow_private: bool) -> dict | None:
    r = _safe_get(client, url, headers={"Accept": "application/json"}, allow_private=allow_private)
    if r is None:
        return None
    try:
        if 200 <= r.status_code < 300:
            data = r.json()
            return data if isinstance(data, dict) else None
    except Exception:
        return None
    return None


def _validate_endpoint(url: str, label: str, allow_private: bool) -> str:
    u = str(url or "").strip()
    if not u or not u.lower().startswith(("http://", "https://")):
        raise ValueError(f"OAuth {label} 地址无效。")
    ok, err = validate_url_target(u, allow_private=allow_private)
    if not ok:
        raise ValueError(f"OAuth {label} 被安全策略拦截：{err}")
    return u


def discover_oauth(mcp_url: str, allow_private: bool = False) -> dict:
    """按 RFC 9728 -> RFC 8414 / OIDC -> MCP 经典回退路径发现 OAuth 端点。"""
    mcp_url = _validate_endpoint(mcp_url, "MCP 服务", allow_private=allow_private)
    www_meta: dict[str, str] = {}

    with httpx.Client(timeout=10.0, follow_redirects=False) as client:
        # 1. 探测 MCP URL 获取 401 WWW-Authenticate（若存在，逐跳校验重定向防止 SSRF）
        r = _safe_get(
            client,
            mcp_url,
            headers={"Accept": "application/json, text/event-stream"},
            allow_private=allow_private,
        )
        if r is not None:
            wa = r.headers.get("WWW-Authenticate") or r.headers.get("www-authenticate") or ""
            if wa:
                www_meta = parse_www_authenticate(wa)

        # 2. RFC 9728 Protected Resource Metadata
        prm_candidates: list[str] = []
        if www_meta.get("resource_metadata"):
            prm_candidates.append(www_meta["resource_metadata"])
        prm_candidates.extend(_well_known_urls(mcp_url, "oauth-protected-resource"))

        prm: dict | None = None
        for u in prm_candidates:
            prm = _safe_get_json(client, u, allow_private=allow_private)
            if prm:
                break

        resource = mcp_url
        scopes_supported: list[str] = []
        issuer = _origin(mcp_url)
        if prm:
            if isinstance(prm.get("resource"), str) and prm["resource"].strip():
                resource = prm["resource"].strip()
            auth_servers = prm.get("authorization_servers")
            if isinstance(auth_servers, list) and auth_servers and isinstance(auth_servers[0], str):
                issuer = auth_servers[0].strip().rstrip("/")
            if isinstance(prm.get("scopes_supported"), list):
                scopes_supported = [str(s).strip() for s in prm["scopes_supported"] if str(s).strip()]

        # 3. RFC 8414 / OIDC Authorization Server Metadata
        asm_candidates: list[str] = []
        asm_candidates.extend(_well_known_urls(issuer, "oauth-authorization-server"))
        asm_candidates.extend(_well_known_urls(issuer, "openid-configuration"))
        # 某些服务端将 OIDC 文档挂在 issuer/.well-known/openid-configuration
        if issuer.rstrip("/") != _origin(issuer):
            asm_candidates.append(f"{issuer.rstrip('/')}/.well-known/openid-configuration")

        asm: dict | None = None
        seen: set[str] = set()
        for u in asm_candidates:
            if u in seen:
                continue
            seen.add(u)
            asm = _safe_get_json(client, u, allow_private=allow_private)
            if asm and asm.get("authorization_endpoint") and asm.get("token_endpoint"):
                break

    if asm and asm.get("authorization_endpoint") and asm.get("token_endpoint"):
        auth_ep = _validate_endpoint(asm["authorization_endpoint"], "authorization_endpoint", allow_private)
        tok_ep = _validate_endpoint(asm["token_endpoint"], "token_endpoint", allow_private)
        reg_ep_raw = str(asm.get("registration_endpoint") or "").strip()
        reg_ep = ""
        if reg_ep_raw:
            try:
                reg_ep = _validate_endpoint(reg_ep_raw, "registration_endpoint", allow_private)
            except ValueError:
                reg_ep = ""
        if not scopes_supported and isinstance(asm.get("scopes_supported"), list):
            scopes_supported = [str(s).strip() for s in asm["scopes_supported"] if str(s).strip()]
    else:
        # MCP 经典回退路径：<origin>/authorize, <origin>/token, <origin>/register
        io = _origin(issuer)
        auth_ep = _validate_endpoint(f"{io}/authorize", "authorization_endpoint", allow_private)
        tok_ep = _validate_endpoint(f"{io}/token", "token_endpoint", allow_private)
        reg_ep = f"{io}/register"

    return {
        "issuer": issuer,
        "resource": resource,
        "authorization_endpoint": auth_ep,
        "token_endpoint": tok_ep,
        "registration_endpoint": reg_ep,
        "www_scope": www_meta.get("scope", ""),
        "scopes_supported": scopes_supported,
        "discovered_at": time.time(),
    }


def register_dynamic_client(registration_endpoint: str, redirect_uri: str, allow_private: bool = False) -> dict:
    """按 RFC 7591 向 MCP 授权服务器动态注册公开客户端。"""
    reg_ep = _validate_endpoint(registration_endpoint, "registration_endpoint", allow_private=allow_private)
    payload = {
        "client_name": "Xuyu (絮语)",
        "redirect_uris": [redirect_uri],
        "grant_types": ["authorization_code", "refresh_token"],
        "response_types": ["code"],
        "token_endpoint_auth_method": "none",
    }
    try:
        with httpx.Client(timeout=12.0, follow_redirects=False) as client:
            r = client.post(reg_ep, json=payload, headers={"Accept": "application/json"})
    except Exception as e:
        raise ValueError(f"动态注册 OAuth 客户端失败：{e}")
    if not (200 <= r.status_code < 300):
        detail = ""
        try:
            err_obj = r.json()
            detail = str(err_obj.get("error_description") or err_obj.get("error") or "")[:160]
        except Exception:
            detail = (r.text or "")[:160]
        raise ValueError(
            f"自动注册 OAuth 客户端失败（HTTP {r.status_code}）"
            + (f"：{detail}" if detail else "")
            + "。请在编辑页「OAuth 高级参数」中手动填写 Client ID。"
        )
    data = r.json()
    cid = str(data.get("client_id") or "").strip()
    if not cid:
        raise ValueError("授权服务器未返回 client_id，请手动填写 Client ID 后再试。")
    return {
        "client_id": cid,
        "client_secret": str(data.get("client_secret") or "").strip(),
    }


def start_oauth_flow(
    user_id: str,
    mcp_id: str,
    mcp_url: str,
    existing_oauth: dict | None,
    redirect_uri: str,
    allow_private: bool = False,
) -> tuple[str, dict]:
    """执行发现 + 客户端准备 + PKCE/state 初始化，返回 (authorize_url, updated_oauth_meta)。"""
    cur = dict(existing_oauth) if isinstance(existing_oauth, dict) else {}
    meta = discover_oauth(mcp_url, allow_private=allow_private)

    manual_client = bool(cur.get("manual_client")) and bool(cur.get("client_id"))
    reusable_dcr = (
        bool(cur.get("client_id"))
        and cur.get("redirect_uri") == redirect_uri
        and cur.get("issuer") == meta["issuer"]
    )
    if manual_client or reusable_dcr:
        client_id = str(cur["client_id"]).strip()
        client_secret = str(cur.get("client_secret") or "").strip()
    else:
        if not meta.get("registration_endpoint"):
            raise ValueError("该 MCP 服务不支持自动注册客户端，请在编辑页「OAuth 高级参数」中填写 Client ID 后再授权。")
        reg = register_dynamic_client(meta["registration_endpoint"], redirect_uri, allow_private=allow_private)
        client_id = reg["client_id"]
        client_secret = reg.get("client_secret") or ""

    scope = str(cur.get("scope") or "").strip()
    if not scope:
        if meta.get("www_scope"):
            scope = meta["www_scope"].strip()
        elif meta.get("scopes_supported"):
            joined = " ".join(meta["scopes_supported"])
            if len(joined) <= 300:
                scope = joined

    verifier, challenge = generate_pkce()
    state = secrets.token_urlsafe(32)
    pending = {
        "user_id": user_id,
        "mcp_id": mcp_id,
        "mcp_url": mcp_url,
        "redirect_uri": redirect_uri,
        "client_id": client_id,
        "client_secret": client_secret,
        "code_verifier": verifier,
        "token_endpoint": meta["token_endpoint"],
        "authorization_endpoint": meta["authorization_endpoint"],
        "registration_endpoint": meta.get("registration_endpoint") or "",
        "issuer": meta["issuer"],
        "resource": meta["resource"],
        "scope": scope,
        "allow_private": bool(allow_private),
        "created_at": time.time(),
    }
    with _PENDING_LOCK:
        _prune_pending_locked(pending["created_at"])
        _PENDING_OAUTH[state] = pending

    params = {
        "response_type": "code",
        "client_id": client_id,
        "redirect_uri": redirect_uri,
        "code_challenge": challenge,
        "code_challenge_method": "S256",
        "state": state,
    }
    if scope:
        params["scope"] = scope
    if meta.get("resource"):
        params["resource"] = meta["resource"]

    sep = "&" if "?" in meta["authorization_endpoint"] else "?"
    authorize_url = f"{meta['authorization_endpoint']}{sep}{urlencode(params)}"

    updated_oauth = dict(cur)
    updated_oauth.update({
        "client_id": client_id,
        "client_secret": client_secret,
        "manual_client": manual_client,
        "redirect_uri": redirect_uri,
        "issuer": meta["issuer"],
        "resource": meta["resource"],
        "authorization_endpoint": meta["authorization_endpoint"],
        "token_endpoint": meta["token_endpoint"],
        "registration_endpoint": meta.get("registration_endpoint") or "",
        "scope": scope,
    })
    return authorize_url, updated_oauth


def consume_pending_state(state: str) -> dict | None:
    """一次性取出并校验 state（10 分钟有效期）。"""
    st = str(state or "").strip()
    if not st:
        return None
    now = time.time()
    with _PENDING_LOCK:
        _prune_pending_locked(now)
        item = _PENDING_OAUTH.pop(st, None)
    if not item:
        return None
    if now - float(item.get("created_at") or 0) > PENDING_TTL_SECONDS:
        return None
    return item


def _parse_token_response(resp_json: dict, fallback_refresh: str = "", fallback_scope: str = "") -> dict:
    access = str(resp_json.get("access_token") or "").strip()
    if not access:
        raise ValueError("授权服务器未返回 access_token。")
    refresh = str(resp_json.get("refresh_token") or fallback_refresh or "").strip()
    token_type = str(resp_json.get("token_type") or "Bearer").strip() or "Bearer"
    if token_type.lower() == "bearer":
        token_type = "Bearer"
    expires_at: float | None = None
    if resp_json.get("expires_in") is not None:
        try:
            expires_at = time.time() + max(0.0, float(resp_json["expires_in"]))
        except (TypeError, ValueError):
            expires_at = None
    scope = str(resp_json.get("scope") or fallback_scope or "").strip()
    return {
        "access_token": access,
        "refresh_token": refresh,
        "token_type": token_type,
        "expires_at": expires_at,
        "authorized_at": time.time(),
        "scope": scope,
    }


def exchange_code_for_token(pending: dict, code: str, allow_private: bool = False) -> dict:
    """用授权码 + PKCE code_verifier 交换 access_token / refresh_token。"""
    tok_ep = _validate_endpoint(pending.get("token_endpoint") or "", "token_endpoint", allow_private=allow_private)
    form = {
        "grant_type": "authorization_code",
        "code": str(code or "").strip(),
        "redirect_uri": str(pending.get("redirect_uri") or ""),
        "client_id": str(pending.get("client_id") or ""),
        "code_verifier": str(pending.get("code_verifier") or ""),
    }
    if pending.get("client_secret"):
        form["client_secret"] = str(pending["client_secret"])
    if pending.get("resource"):
        form["resource"] = str(pending["resource"])

    try:
        with httpx.Client(timeout=15.0, follow_redirects=False) as client:
            r = client.post(tok_ep, data=form, headers={"Accept": "application/json"})
    except Exception as e:
        raise ValueError(f"交换 OAuth 令牌失败：{e}")
    if not (200 <= r.status_code < 300):
        detail = ""
        try:
            err_obj = r.json()
            detail = str(err_obj.get("error_description") or err_obj.get("error") or "")[:180]
        except Exception:
            detail = (r.text or "")[:180]
        raise ValueError(f"交换令牌失败（HTTP {r.status_code}）" + (f"：{detail}" if detail else ""))
    return _parse_token_response(r.json(), fallback_scope=str(pending.get("scope") or ""))


def refresh_oauth_token(oauth: dict, allow_private: bool = False) -> dict | None:
    """使用 refresh_token 无感续期；失败返回 None（交由上层提示重新授权）。"""
    if not isinstance(oauth, dict):
        return None
    refresh_tok = str(oauth.get("refresh_token") or "").strip()
    tok_ep = str(oauth.get("token_endpoint") or "").strip()
    cid = str(oauth.get("client_id") or "").strip()
    if not refresh_tok or not tok_ep or not cid:
        return None
    try:
        tok_ep = _validate_endpoint(tok_ep, "token_endpoint", allow_private=allow_private)
    except ValueError:
        return None

    form = {
        "grant_type": "refresh_token",
        "refresh_token": refresh_tok,
        "client_id": cid,
    }
    if oauth.get("client_secret"):
        form["client_secret"] = str(oauth["client_secret"])
    if oauth.get("resource"):
        form["resource"] = str(oauth["resource"])
    try:
        with httpx.Client(timeout=12.0, follow_redirects=False) as client:
            r = client.post(tok_ep, data=form, headers={"Accept": "application/json"})
        if not (200 <= r.status_code < 300):
            return None
        parsed = _parse_token_response(
            r.json(),
            fallback_refresh=refresh_tok,
            fallback_scope=str(oauth.get("scope") or ""),
        )
        updated = dict(oauth)
        updated.update(parsed)
        return updated
    except Exception:
        return None


def oauth_public_dto(oauth: dict | None) -> dict:
    """返回安全的脱敏 OAuth 状态（绝不暴露 access_token / refresh_token / client_secret）。"""
    if not isinstance(oauth, dict):
        return {
            "status": "none",
            "has_refresh_token": False,
            "expires_at": None,
            "authorized_at": None,
            "client_id": "",
            "scope": "",
            "has_client_secret": False,
        }
    access = str(oauth.get("access_token") or "").strip()
    refresh = str(oauth.get("refresh_token") or "").strip()
    expires_at = oauth.get("expires_at")
    try:
        exp = float(expires_at) if expires_at is not None else None
    except (TypeError, ValueError):
        exp = None

    now = time.time()
    if access:
        if exp is None or exp > now + 30 or refresh:
            status = "authorized"
        else:
            status = "expired"
    else:
        status = "none"

    auth_at = oauth.get("authorized_at")
    try:
        auth_ts = float(auth_at) if auth_at is not None else None
    except (TypeError, ValueError):
        auth_ts = None

    return {
        "status": status,
        "has_refresh_token": bool(refresh),
        "expires_at": exp,
        "authorized_at": auth_ts,
        "client_id": str(oauth.get("client_id") or ""),
        "scope": str(oauth.get("scope") or ""),
        "has_client_secret": bool(oauth.get("client_secret")),
    }


def render_callback_html(ok: bool, deep_link: str, title: str, detail: str) -> str:
    """生成极简曜石黑白风格 OAuth 回调页，自动拉起 xuyu:// 返回 App。"""
    t_esc = _html.escape(title)
    d_esc = _html.escape(detail)
    href_esc = _html.escape(deep_link, quote=True)
    js_link = json.dumps(deep_link)
    icon_svg = (
        '<svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="20 6 9 17 4 12"/></svg>'
        if ok
        else '<svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>'
    )
    return f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{t_esc} · 絮语</title>
<style>
  :root {{ --bg:#FAFAFA; --card:#FFFFFF; --ink:#111113; --sub:#636366; --line:rgba(0,0,0,.08); --btn:#111113; --btn-ink:#FFFFFF; }}
  @media (prefers-color-scheme: dark) {{
    :root {{ --bg:#0C0C0E; --card:#151518; --ink:#F2F2F0; --sub:#98989D; --line:rgba(255,255,255,.10); --btn:#F2F2F0; --btn-ink:#111113; }}
  }}
  * {{ box-sizing:border-box; }}
  body {{ margin:0; min-height:100vh; display:flex; align-items:center; justify-content:center; padding:24px; background:var(--bg); color:var(--ink); font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif; }}
  .card {{ width:100%; max-width:360px; background:var(--card); border:1px solid var(--line); border-radius:20px; padding:32px 24px; text-align:center; }}
  .badge {{ width:52px; height:52px; border-radius:999px; border:1px solid var(--line); display:flex; align-items:center; justify-content:center; margin:0 auto 16px; }}
  h1 {{ margin:0 0 8px; font-size:19px; font-weight:600; letter-spacing:-0.01em; }}
  p {{ margin:0 0 24px; font-size:14px; line-height:1.5; color:var(--sub); word-break:break-word; }}
  a {{ display:inline-block; width:100%; padding:13px 16px; border-radius:999px; background:var(--btn); color:var(--btn-ink); text-decoration:none; font-size:15px; font-weight:600; }}
</style>
</head>
<body>
  <div class="card">
    <div class="badge">{icon_svg}</div>
    <h1>{t_esc}</h1>
    <p>{d_esc}</p>
    <a href="{href_esc}">返回絮语</a>
  </div>
  <script>setTimeout(function(){{ window.location.replace({js_link}); }}, 120);</script>
</body>
</html>"""
