"""多账号认证、密码哈希、防暴力破解限流与注册表热加载。"""
from __future__ import annotations

import fcntl
import hashlib
import hmac
import json
import os
import secrets
import shutil
import sqlite3
import threading
import time
from dataclasses import dataclass

from .config import (
    DATA_ROOT,
    LEGACY_ACCESS,
    TOKEN_ALPHABET,
    USER_ID_RE,
    USERS_DIR,
    USERS_FILE,
    log,
)


def gen_token() -> str:
    return "-".join("".join(secrets.choice(TOKEN_ALPHABET) for _ in range(4)) for _ in range(4))


def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    dk = hashlib.scrypt(password.encode("utf-8"), salt=salt, n=16384, r=8, p=1, dklen=32)
    return f"scrypt${salt.hex()}${dk.hex()}"


def verify_password(password: str, stored_hash: str) -> bool:
    if not stored_hash or not password:
        return False
    parts = stored_hash.split("$")
    if len(parts) != 3 or parts[0] != "scrypt":
        return False
    try:
        salt = bytes.fromhex(parts[1])
        expected = bytes.fromhex(parts[2])
        dk = hashlib.scrypt(password.encode("utf-8"), salt=salt, n=16384, r=8, p=1, dklen=len(expected))
        return hmac.compare_digest(dk, expected)
    except Exception:
        return False


class LoginRateLimiter:
    """简易内存防暴力破解限流：5 分钟内失败超过 10 次冷却 60 秒。"""

    def __init__(self, max_fails: int = 10, window_s: int = 300, lock_s: int = 60):
        self.max_fails = max_fails
        self.window_s = window_s
        self.lock_s = lock_s
        self._lock = threading.Lock()
        self._fails: dict[str, list[float]] = {}
        self._blocked_until: dict[str, float] = {}

    def check(self, key: str) -> int:
        now = time.time()
        with self._lock:
            until = self._blocked_until.get(key, 0.0)
            if until > now:
                return max(1, int(until - now))
            return 0

    def record_fail(self, key: str):
        now = time.time()
        with self._lock:
            arr = [t for t in self._fails.get(key, []) if now - t < self.window_s]
            arr.append(now)
            self._fails[key] = arr
            if len(arr) >= self.max_fails:
                self._blocked_until[key] = now + self.lock_s
                self._fails[key] = []

    def clear(self, key: str):
        with self._lock:
            self._fails.pop(key, None)
            self._blocked_until.pop(key, None)


LOGIN_LIMITER = LoginRateLimiter()



@dataclass
class UserProfile:
    id: str
    username: str
    name: str
    role: str              # admin | member
    tools_mode: str        # full | safe
    token: str
    password_hash: str
    cwd: str
    disabled: bool = False
    created_at: float = 0.0

    def public_dict(self) -> dict:
        return {
            "id": self.id,
            "username": self.username,
            "name": self.name,
            "role": self.role,
            "tools_mode": self.tools_mode,
            "has_password": bool(self.password_hash),
        }


class UserRegistry:
    def __init__(self, path: str):
        self.path = path
        self._lock = threading.RLock()
        self._mtime_ns: int = -1
        self._raw: dict = {"version": 1, "users": [], "invites": []}
        self._users: dict[str, UserProfile] = {}

    def _parse_raw(self, raw: dict):
        parsed: dict[str, UserProfile] = {}
        for item in raw.get("users") or []:
            if not isinstance(item, dict):
                continue
            uid = str(item.get("id") or "").strip()
            tok = str(item.get("token") or "").strip()
            if not uid or not tok:
                continue
            role = "admin" if item.get("role") == "admin" else "member"
            tmode = item.get("tools_mode")
            if tmode not in ("full", "safe"):
                tmode = "full" if role == "admin" else "safe"
            cwd = str(item.get("cwd") or os.path.join(USERS_DIR, uid)).strip()
            uname = str(item.get("username") or uid).strip().lower()
            parsed[uid] = UserProfile(
                id=uid,
                username=uname,
                name=str(item.get("name") or uid),
                role=role,
                tools_mode=tmode,
                token=tok,
                password_hash=str(item.get("password_hash") or ""),
                cwd=cwd,
                disabled=bool(item.get("disabled", False)),
                created_at=float(item.get("created_at") or 0.0),
            )
        self._raw = raw
        self._users = parsed

    def _reload_if_needed(self):
        with self._lock:
            try:
                st = os.stat(self.path)
            except FileNotFoundError:
                return
            if st.st_mtime_ns == self._mtime_ns:
                return
            try:
                raw = json.load(open(self.path, encoding="utf-8"))
                if not isinstance(raw, dict):
                    return
                raw.setdefault("users", [])
                raw.setdefault("invites", [])
            except Exception as e:
                log(f"[users] 读取 {self.path} 失败：{e}")
                return
            self._parse_raw(raw)
            self._mtime_ns = st.st_mtime_ns

    def _save_locked(self):
        os.makedirs(os.path.dirname(self.path), exist_ok=True)
        lock_path = self.path + ".lock"
        lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
            tmp = f"{self.path}.tmp.{os.getpid()}.{threading.get_ident()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(self._raw, f, ensure_ascii=False, indent=2)
                f.write("\n")
            os.replace(tmp, self.path)
        finally:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            finally:
                os.close(lock_fd)
        self._parse_raw(self._raw)
        try:
            self._mtime_ns = os.stat(self.path).st_mtime_ns
        except OSError:
            self._mtime_ns = -1

    def authenticate(self, token: str) -> UserProfile | None:
        tok = (token or "").strip()
        if not tok:
            return None
        self._reload_if_needed()
        tok_b = tok.encode()
        with self._lock:
            matched: UserProfile | None = None
            for u in self._users.values():
                if u.disabled:
                    continue
                if hmac.compare_digest(tok_b, u.token.encode()):
                    matched = u
            return matched

    def login(self, username: str, password: str) -> tuple[UserProfile | None, str]:
        uname = (username or "").strip().lower()
        pw = password or ""
        if not uname or not pw:
            return None, "请输入账号和密码。"
        self._reload_if_needed()
        with self._lock:
            target = None
            for u in self._users.values():
                if u.username.lower() == uname or u.id.lower() == uname:
                    target = u
                    break
            if target is None:
                return None, "账号或密码错误。"
            if target.disabled:
                return None, "该账号已被停用，请联系管理员。"
            if target.password_hash:
                if verify_password(pw, target.password_hash):
                    return target, ""
                return None, "账号或密码错误。"
            # 兼容尚未设密码的老账号（例如刚迁移的 admin）：允许用原访问码登录
            if hmac.compare_digest(pw.strip().encode(), target.token.encode()):
                return target, ""
            return None, "该账号尚未设置登录密码，请使用访问码登录，或联系管理员设置密码。"

    def register(self, username: str, password: str, name: str, invite_code: str) -> tuple[UserProfile | None, str]:
        uid = (username or "").strip().lower()
        pw = password or ""
        disp = (name or "").strip()[:30] or uid
        inv_code = (invite_code or "").strip().upper()
        if not USER_ID_RE.match(uid):
            return None, "账号需为 2-32 位字母、数字、下划线或短横线，且以字母或数字开头。"
        if len(pw) < 6 or len(pw) > 128:
            return None, "密码长度需在 6 到 128 位之间。"
        if not inv_code:
            return None, "请输入邀请码。"

        with self._lock:
            self._reload_if_needed()
            for u in self._users.values():
                if u.id.lower() == uid or u.username.lower() == uid:
                    return None, "该账号已被注册，请换一个用户名。"

            invites = self._raw.setdefault("invites", [])
            matched_inv = None
            for inv in invites:
                if isinstance(inv, dict) and str(inv.get("code") or "").strip().upper() == inv_code:
                    matched_inv = inv
                    break
            if matched_inv is None:
                return None, "邀请码无效，请联系管理员获取。"
            max_uses = int(matched_inv.get("max_uses") or 1)
            used = int(matched_inv.get("used") or 0)
            if used >= max_uses:
                return None, "该邀请码已用完，请联系管理员获取新邀请码。"

            role = "admin" if matched_inv.get("role") == "admin" else "member"
            tmode = matched_inv.get("tools_mode")
            if tmode not in ("full", "safe"):
                tmode = "full" if role == "admin" else "safe"
            tok = gen_token()
            existing_toks = {u.token for u in self._users.values()}
            while tok in existing_toks:
                tok = gen_token()

            user_dir = os.path.join(USERS_DIR, uid)
            os.makedirs(os.path.join(user_dir, "workspaces", "_staging"), exist_ok=True)
            entry = {
                "id": uid,
                "username": uid,
                "name": disp,
                "role": role,
                "tools_mode": tmode,
                "token": tok,
                "password_hash": hash_password(pw),
                "cwd": user_dir,
                "disabled": False,
                "created_at": time.time(),
            }
            self._raw.setdefault("users", []).append(entry)
            matched_inv["used"] = used + 1
            self._save_locked()
            return self._users.get(uid), ""

    def set_password(self, user_id: str, old_password: str, new_password: str, rotate_token: bool = False) -> tuple[UserProfile | None, str]:
        if len(new_password or "") < 6 or len(new_password or "") > 128:
            return None, "新密码长度需在 6 到 128 位之间。"
        with self._lock:
            self._reload_if_needed()
            raw_users = self._raw.setdefault("users", [])
            target_dict = next((x for x in raw_users if isinstance(x, dict) and x.get("id") == user_id), None)
            if target_dict is None:
                return None, "账号不存在。"
            existing_hash = str(target_dict.get("password_hash") or "")
            if existing_hash:
                if not verify_password(old_password or "", existing_hash):
                    return None, "当前密码不正确。"
            target_dict["password_hash"] = hash_password(new_password)
            if rotate_token:
                target_dict["token"] = gen_token()
            self._save_locked()
            return self._users.get(user_id), ""

    def get(self, user_id: str) -> UserProfile | None:
        self._reload_if_needed()
        with self._lock:
            return self._users.get(user_id)

    def all_users(self) -> list[UserProfile]:
        self._reload_if_needed()
        with self._lock:
            return list(self._users.values())


def migrate_legacy_to_admin():
    """首次升级到 v2.5 时，平滑将旧单用户数据迁移到 users/admin/，并初始化 users.json。"""
    os.makedirs(USERS_DIR, exist_ok=True)
    admin_dir = os.path.join(USERS_DIR, "admin")
    os.makedirs(admin_dir, exist_ok=True)

    legacy_db = os.path.join(DATA_ROOT, "xuyu.db")
    admin_db = os.path.join(admin_dir, "xuyu.db")
    if os.path.isfile(legacy_db) and not os.path.isfile(admin_db):
        log("[migrate] 检测到旧版单用户数据库，正在平滑迁移至 users/admin/ …")
        try:
            conn = sqlite3.connect(legacy_db, isolation_level=None)
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            conn.close()
        except Exception as e:
            log(f"[migrate] WAL checkpoint 提示：{e}")
        shutil.move(legacy_db, admin_db)
        for suffix in ("-wal", "-shm"):
            p = legacy_db + suffix
            if os.path.exists(p):
                shutil.move(p, admin_db + suffix)
        log("[migrate] xuyu.db 迁移完成")

    legacy_ws = os.path.join(DATA_ROOT, "workspaces")
    admin_ws = os.path.join(admin_dir, "workspaces")
    if os.path.isdir(legacy_ws) and not os.path.exists(admin_ws):
        shutil.move(legacy_ws, admin_ws)
        log("[migrate] workspaces/ 迁移至 users/admin/workspaces/")

    legacy_mem = os.path.join(DATA_ROOT, "MEMORY.md")
    admin_mem = os.path.join(admin_dir, "MEMORY.md")
    if os.path.isfile(legacy_mem) and not os.path.exists(admin_mem):
        shutil.move(legacy_mem, admin_mem)
        log("[migrate] MEMORY.md 迁移至 users/admin/MEMORY.md")

    if not os.path.isfile(USERS_FILE):
        if not LEGACY_ACCESS:
            raise RuntimeError("首次初始化缺少 XUYU_ACCESS_CODE，无法创建默认 admin 账号。")
        payload = {
            "version": 1,
            "users": [
                {
                    "id": "admin",
                    "name": "管理员",
                    "role": "admin",
                    "tools_mode": "full",
                    "token": LEGACY_ACCESS,
                    "cwd": admin_dir,
                    "disabled": False,
                    "created_at": time.time(),
                }
            ],
        }
        tmp = USERS_FILE + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
            f.write("\n")
        os.replace(tmp, USERS_FILE)
        log(f"[migrate] 已创建多账号注册表 {USERS_FILE}（默认账号：admin）")



REGISTRY = UserRegistry(USERS_FILE)
