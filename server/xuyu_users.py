#!/usr/bin/env python3
"""絮语多账号命令行管理工具（xuyu-user）。

直接管理 /var/lib/xuyu/users.json（账号、scrypt 密码、邀请码）与各用户独立目录，
后端自动热加载，无需重启服务。

常用示例：
  xuyu-user list [--show-tokens]
  xuyu-user add alice --name 爱丽丝 --password mypass --tools safe
  xuyu-user passwd admin --password newpass
  xuyu-user invite [--max-uses 1] [--tools safe]
  xuyu-user invites
  xuyu-user revoke-invite <code>
  xuyu-user set alice --tools full --name 爱丽丝Pro
  xuyu-user rotate alice
  xuyu-user disable alice / enable alice
  xuyu-user info alice
  xuyu-user delete alice [--purge]
"""
from __future__ import annotations

import argparse
import fcntl
import getpass
import hashlib
import hmac
import json
import os
import pwd
import re
import secrets
import shutil
import sqlite3
import sys
import time

DATA_ROOT = os.getenv("XUYU_DATA_DIR", "/var/lib/xuyu")
USERS_FILE = os.getenv("XUYU_USERS_FILE", os.path.join(DATA_ROOT, "users.json"))
USERS_DIR = os.path.join(DATA_ROOT, "users")
USER_ID_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_-]{1,31}$")
ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"


def gen_token() -> str:
    return "-".join("".join(secrets.choice(ALPHABET) for _ in range(4)) for _ in range(4))


def gen_invite_code() -> str:
    return "-".join("".join(secrets.choice(ALPHABET) for _ in range(4)) for _ in range(2)).upper()


def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    dk = hashlib.scrypt(password.encode("utf-8"), salt=salt, n=16384, r=8, p=1, dklen=32)
    return f"scrypt${salt.hex()}${dk.hex()}"


def mask_token(tok: str) -> str:
    if len(tok) <= 8:
        return "****"
    return tok[:4] + "-****-****-" + tok[-4:]


def fmt_size(n: int) -> str:
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    return f"{n / (1024 * 1024):.1f} MB"


def dir_size(path: str) -> int:
    if not os.path.isdir(path):
        return 0
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            try:
                total += os.path.getsize(os.path.join(root, fn))
            except OSError:
                pass
    return total


def _chown_ubuntu(path: str, recursive: bool = False):
    if os.geteuid() != 0:
        return
    try:
        pw = pwd.getpwnam("ubuntu")
    except KeyError:
        return
    if not recursive:
        try:
            os.chown(path, pw.pw_uid, pw.pw_gid)
        except OSError:
            pass
        return
    for root, dirs, files in os.walk(path):
        try:
            os.chown(root, pw.pw_uid, pw.pw_gid)
        except OSError:
            pass
        for name in dirs + files:
            try:
                os.chown(os.path.join(root, name), pw.pw_uid, pw.pw_gid)
            except OSError:
                pass


def load_registry() -> dict:
    if not os.path.isfile(USERS_FILE):
        return {"version": 1, "users": [], "invites": []}
    with open(USERS_FILE, encoding="utf-8") as f:
        data = json.load(f)
    if "users" not in data or not isinstance(data["users"], list):
        data["users"] = []
    if "invites" not in data or not isinstance(data["invites"], list):
        data["invites"] = []
    return data


def save_registry(data: dict):
    os.makedirs(DATA_ROOT, exist_ok=True)
    lock_path = USERS_FILE + ".lock"
    lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    _chown_ubuntu(lock_path)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        tmp = f"{USERS_FILE}.tmp.{os.getpid()}"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.write("\n")
        _chown_ubuntu(tmp)
        os.replace(tmp, USERS_FILE)
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        finally:
            os.close(lock_fd)


def find_user(data: dict, key: str) -> dict | None:
    k = key.strip().lower()
    for u in data["users"]:
        if u.get("id", "").lower() == k or u.get("username", "").lower() == k:
            return u
    return None


def cmd_list(args):
    data = load_registry()
    users = data["users"]
    if not users:
        print("暂无已注册账号。")
        return
    header = f"{'ID/账号':<14} {'名称':<12} {'角色':<8} {'工具模式':<8} {'密码':<6} {'状态':<6} {'空间':<10} {'访问码'}"
    print(header)
    print("-" * (len(header) + 18))
    for u in users:
        uid = u["id"]
        status = "停用" if u.get("disabled") else "正常"
        has_pw = "已设" if u.get("password_hash") else "未设"
        tok = u["token"] if args.show_tokens else mask_token(u["token"])
        sz = fmt_size(dir_size(os.path.join(USERS_DIR, uid)))
        print(f"{uid:<14} {u.get('name', uid):<12} {u.get('role', 'member'):<8} {u.get('tools_mode', 'safe'):<8} {has_pw:<6} {status:<6} {sz:<10} {tok}")


def cmd_add(args):
    uid = args.id.strip().lower()
    if not USER_ID_RE.match(uid):
        sys.exit("错误：账号 ID 仅支持 2-32 位字母、数字、下划线或短横线，且需以字母或数字开头。")
    data = load_registry()
    if find_user(data, uid):
        sys.exit(f"错误：账号 {uid} 已存在。")
    tok = (args.token or "").strip() or gen_token()
    if any(u.get("token") == tok for u in data["users"]):
        sys.exit("错误：该访问码已被其他账号占用。")

    pw = args.password
    if pw is not None:
        if len(pw) < 6:
            sys.exit("错误：密码长度至少为 6 位。")
        pw_hash = hash_password(pw)
    else:
        pw_hash = ""

    role = args.role
    tools_mode = args.tools or ("full" if role == "admin" else "safe")
    user_dir = os.path.join(USERS_DIR, uid)
    os.makedirs(os.path.join(user_dir, "workspaces", "_staging"), exist_ok=True)
    _chown_ubuntu(USERS_DIR)
    _chown_ubuntu(user_dir, recursive=True)

    entry = {
        "id": uid,
        "username": uid,
        "name": (args.name or uid).strip(),
        "role": role,
        "tools_mode": tools_mode,
        "token": tok,
        "password_hash": pw_hash,
        "cwd": user_dir,
        "disabled": False,
        "created_at": time.time(),
    }
    data["users"].append(entry)
    save_registry(data)
    print(f"已创建账号：{uid}（名称={entry['name']}，角色={role}，tools_mode={tools_mode}）")
    if pw_hash:
        print("登录密码：已设置（App 直接用账号 + 密码登录即可）")
    else:
        print("登录密码：未设置（可运行 xuyu-user passwd 设置，或先用访问码登录）")
    print(f"备用访问码：{tok}")


def cmd_passwd(args):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    pw = args.password
    if pw is None:
        pw = getpass.getpass(f"为账号 {u['id']} 输入新密码（至少 6 位）：")
        pw2 = getpass.getpass("再次输入新密码：")
        if pw != pw2:
            sys.exit("错误：两次输入的密码不一致。")
    if len(pw) < 6:
        sys.exit("错误：密码长度至少为 6 位。")
    u["password_hash"] = hash_password(pw)
    if args.rotate_token:
        u["token"] = gen_token()
    save_registry(data)
    print(f"已更新账号 {u['id']} 的登录密码（立即生效）。")
    if args.rotate_token:
        print(f"已同步轮换访问码（旧设备将自动下线）：{u['token']}")


def cmd_invite(args):
    data = load_registry()
    code = (args.code or "").strip().upper() or gen_invite_code()
    if any(inv.get("code", "").upper() == code for inv in data["invites"]):
        sys.exit(f"错误：邀请码 {code} 已存在。")
    inv = {
        "code": code,
        "role": args.role,
        "tools_mode": args.tools or ("full" if args.role == "admin" else "safe"),
        "max_uses": max(1, int(args.max_uses)),
        "used": 0,
        "note": (args.note or "").strip(),
        "created_at": time.time(),
    }
    data["invites"].append(inv)
    save_registry(data)
    print(f"已生成注册邀请码：{code}（可用 {inv['max_uses']} 次，角色={inv['role']}，tools_mode={inv['tools_mode']}）")


def cmd_invites(args):
    data = load_registry()
    invs = data["invites"]
    if not invs:
        print("暂无邀请码。可运行 xuyu-user invite 生成。")
        return
    header = f"{'邀请码':<14} {'角色':<8} {'工具模式':<8} {'已用/上限':<10} {'备注'}"
    print(header)
    print("-" * (len(header) + 12))
    for inv in invs:
        usage = f"{inv.get('used', 0)}/{inv.get('max_uses', 1)}"
        print(f"{inv.get('code', ''):<14} {inv.get('role', 'member'):<8} {inv.get('tools_mode', 'safe'):<8} {usage:<10} {inv.get('note', '')}")


def cmd_revoke_invite(args):
    data = load_registry()
    target = args.code.strip().upper()
    before = len(data["invites"])
    data["invites"] = [inv for inv in data["invites"] if inv.get("code", "").upper() != target]
    if len(data["invites"]) == before:
        sys.exit(f"错误：找不到邀请码 {target}。")
    save_registry(data)
    print(f"已作废邀请码 {target}。")


def cmd_set(args):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    if args.name is not None:
        u["name"] = args.name.strip() or u["id"]
    if args.role is not None:
        u["role"] = args.role
    if args.tools is not None:
        u["tools_mode"] = args.tools
    if args.cwd is not None:
        u["cwd"] = args.cwd.strip()
    save_registry(data)
    print(f"已更新账号 {u['id']}：name={u['name']}, role={u['role']}, tools_mode={u['tools_mode']}, cwd={u.get('cwd')}")


def cmd_rotate(args):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    tok = (args.token or "").strip() or gen_token()
    if any(x.get("id") != u["id"] and x.get("token") == tok for x in data["users"]):
        sys.exit("错误：该访问码已被其他账号占用。")
    u["token"] = tok
    save_registry(data)
    print(f"已轮换账号 {u['id']} 的访问码（旧登录态立即失效）：{tok}")


def cmd_toggle(args, disable: bool):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    if disable and u["id"] == "admin" and not args.force:
        sys.exit("拒绝停用默认 admin 账号（如确认需要请加 --force）。")
    u["disabled"] = disable
    save_registry(data)
    print(f"账号 {u['id']} 已{'停用' if disable else '启用'}（立即生效）。")


def cmd_delete(args):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    if u["id"] == "admin" and not args.force:
        sys.exit("拒绝删除默认 admin 账号（如确认需要请加 --force）。")
    uid = u["id"]
    data["users"] = [x for x in data["users"] if x.get("id") != uid]
    save_registry(data)
    user_dir = os.path.join(USERS_DIR, uid)
    if args.purge and os.path.isdir(user_dir):
        shutil.rmtree(user_dir)
        print(f"已删除账号 {uid} 并清空目录 {user_dir}。")
    else:
        print(f"已从注册表移除账号 {uid}（数据目录保留在 {user_dir}，加 --purge 可彻底清理）。")


def cmd_info(args):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    uid = u["id"]
    user_dir = os.path.join(USERS_DIR, uid)
    db_path = os.path.join(user_dir, "xuyu.db")
    mem_path = os.path.join(user_dir, "MEMORY.md")
    convs = msgs = files = arts = 0
    if os.path.isfile(db_path):
        conn = sqlite3.connect(db_path)
        convs = conn.execute("SELECT COUNT(*) FROM conversations").fetchone()[0]
        msgs = conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0]
        files = conn.execute("SELECT COUNT(*) FROM files").fetchone()[0]
        arts = conn.execute("SELECT COUNT(*) FROM artifacts").fetchone()[0]
        conn.close()
    mem_sz = os.path.getsize(mem_path) if os.path.isfile(mem_path) else 0
    print(f"ID/账号    : {uid}")
    print(f"名称       : {u.get('name', uid)}")
    print(f"角色       : {u.get('role', 'member')}")
    print(f"工具模式   : {u.get('tools_mode', 'safe')}")
    print(f"登录密码   : {'已设置' if u.get('password_hash') else '未设置（可用 xuyu-user passwd 设置）'}")
    print(f"状态       : {'停用' if u.get('disabled') else '正常'}")
    print(f"访问码     : {u['token'] if args.show_token else mask_token(u['token'])}")
    print(f"独立 cwd   : {u.get('cwd', user_dir)}")
    print(f"数据目录   : {user_dir}（{fmt_size(dir_size(user_dir))}）")
    print(f"统计       : {convs} 个对话 · {msgs} 条消息 · {files} 个文件 · {arts} 个交互产物 · MEMORY.md {fmt_size(mem_sz)}")


def main():
    p = argparse.ArgumentParser(prog="xuyu-user", description="絮语多账号与邀请码管理工具")
    sub = p.add_subparsers(dest="cmd", required=True)

    pl = sub.add_parser("list", help="列出所有账号")
    pl.add_argument("--show-tokens", action="store_true", help="显示完整访问码")
    pl.set_defaults(func=cmd_list)

    pa = sub.add_parser("add", help="创建新账号（可同时设置登录密码）")
    pa.add_argument("id", help="账号/用户名（2-32位字母数字，如 alice）")
    pa.add_argument("--name", help="展示昵称")
    pa.add_argument("--password", help="登录密码（至少 6 位）")
    pa.add_argument("--role", choices=["member", "admin"], default="member")
    pa.add_argument("--tools", choices=["safe", "full"], help="工具权限模式（member 默认 safe，admin 默认 full）")
    pa.add_argument("--token", help="自定义访问码（留空自动生成）")
    pa.set_defaults(func=cmd_add)

    pp = sub.add_parser("passwd", help="设置或重置账号登录密码")
    pp.add_argument("id", help="账号 ID")
    pp.add_argument("--password", help="直接传入新密码（留空交互式输入）")
    pp.add_argument("--rotate-token", action="store_true", help="同时轮换令牌使旧设备下线")
    pp.set_defaults(func=cmd_passwd)

    pinv = sub.add_parser("invite", help="生成注册邀请码")
    pinv.add_argument("--code", help="自定义邀请码（留空自动生成）")
    pinv.add_argument("--max-uses", type=int, default=1, help="最大可用次数（默认 1）")
    pinv.add_argument("--role", choices=["member", "admin"], default="member")
    pinv.add_argument("--tools", choices=["safe", "full"], help="注册账号默认权限模式")
    pinv.add_argument("--note", help="备注（例如给谁用）")
    pinv.set_defaults(func=cmd_invite)

    pinvs = sub.add_parser("invites", help="列出所有邀请码")
    pinvs.set_defaults(func=cmd_invites)

    prinv = sub.add_parser("revoke-invite", help="作废某个邀请码")
    prinv.add_argument("code")
    prinv.set_defaults(func=cmd_revoke_invite)

    ps = sub.add_parser("set", help="修改账号名称、角色或工具模式")
    ps.add_argument("id")
    ps.add_argument("--name")
    ps.add_argument("--role", choices=["member", "admin"])
    ps.add_argument("--tools", choices=["safe", "full"])
    ps.add_argument("--cwd")
    ps.set_defaults(func=cmd_set)

    pr = sub.add_parser("rotate", help="重置/轮换账号访问码（踢掉旧设备）")
    pr.add_argument("id")
    pr.add_argument("--token", help="指定新访问码（留空自动生成）")
    pr.set_defaults(func=cmd_rotate)

    pd = sub.add_parser("disable", help="停用账号")
    pd.add_argument("id")
    pd.add_argument("--force", action="store_true")
    pd.set_defaults(func=lambda a: cmd_toggle(a, True))

    pe = sub.add_parser("enable", help="重新启用账号")
    pe.add_argument("id")
    pe.add_argument("--force", action="store_true")
    pe.set_defaults(func=lambda a: cmd_toggle(a, False))

    pdel = sub.add_parser("delete", help="删除账号")
    pdel.add_argument("id")
    pdel.add_argument("--purge", action="store_true", help="同时删除该用户的全部数据目录")
    pdel.add_argument("--force", action="store_true")
    pdel.set_defaults(func=cmd_delete)

    pi = sub.add_parser("info", help="查看账号详情与用量统计")
    pi.add_argument("id")
    pi.add_argument("--show-token", action="store_true")
    pi.set_defaults(func=cmd_info)

    args = p.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
