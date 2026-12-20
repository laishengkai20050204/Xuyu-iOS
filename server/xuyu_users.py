#!/usr/bin/env python3
"""絮语多账号命令行管理工具（xuyu-user）。

直接管理 /var/lib/xuyu/users.json 与各用户独立目录，后端自动热加载，无需重启服务。

常用示例：
  xuyu-user list [--show-tokens]
  xuyu-user add alice --name 爱丽丝 --tools safe
  xuyu-user set alice --tools full --name 爱丽丝Pro
  xuyu-user rotate alice
  xuyu-user disable alice
  xuyu-user enable alice
  xuyu-user info alice
  xuyu-user delete alice [--purge]
"""
from __future__ import annotations

import argparse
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
USER_ID_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$")
ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"


def gen_token() -> str:
    return "-".join("".join(secrets.choice(ALPHABET) for _ in range(4)) for _ in range(4))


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
        return {"version": 1, "users": []}
    with open(USERS_FILE, encoding="utf-8") as f:
        data = json.load(f)
    if "users" not in data or not isinstance(data["users"], list):
        data["users"] = []
    return data


def save_registry(data: dict):
    os.makedirs(DATA_ROOT, exist_ok=True)
    tmp = USERS_FILE + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write("\n")
    _chown_ubuntu(tmp)
    os.replace(tmp, USERS_FILE)


def find_user(data: dict, uid: str) -> dict | None:
    for u in data["users"]:
        if u.get("id") == uid:
            return u
    return None


def cmd_list(args):
    data = load_registry()
    users = data["users"]
    if not users:
        print("暂无已注册账号。")
        return
    header = f"{'ID':<14} {'名称':<12} {'角色':<8} {'工具模式':<8} {'状态':<8} {'空间':<10} {'访问码'}"
    print(header)
    print("-" * len(header) + "------------")
    for u in users:
        uid = u["id"]
        status = "停用" if u.get("disabled") else "正常"
        tok = u["token"] if args.show_tokens else mask_token(u["token"])
        sz = fmt_size(dir_size(os.path.join(USERS_DIR, uid)))
        print(f"{uid:<14} {u.get('name', uid):<12} {u.get('role', 'member'):<8} {u.get('tools_mode', 'safe'):<8} {status:<8} {sz:<10} {tok}")


def cmd_add(args):
    uid = args.id.strip()
    if not USER_ID_RE.match(uid):
        sys.exit("错误：账号 ID 仅支持 1-32 位字母、数字、下划线或短横线，且需以字母或数字开头。")
    data = load_registry()
    if find_user(data, uid):
        sys.exit(f"错误：账号 {uid} 已存在。")
    tok = (args.token or "").strip() or gen_token()
    if any(u.get("token") == tok for u in data["users"]):
        sys.exit("错误：该访问码已被其他账号占用。")

    role = args.role
    tools_mode = args.tools or ("full" if role == "admin" else "safe")
    user_dir = os.path.join(USERS_DIR, uid)
    os.makedirs(os.path.join(user_dir, "workspaces", "_staging"), exist_ok=True)
    _chown_ubuntu(USERS_DIR)
    _chown_ubuntu(user_dir, recursive=True)

    entry = {
        "id": uid,
        "name": (args.name or uid).strip(),
        "role": role,
        "tools_mode": tools_mode,
        "token": tok,
        "cwd": user_dir,
        "disabled": False,
        "created_at": time.time(),
    }
    data["users"].append(entry)
    save_registry(data)
    print(f"已创建账号：{uid}（名称={entry['name']}，角色={role}，tools_mode={tools_mode}）")
    print(f"访问码（填到絮语 App 设置中即可生效，无需重启后端）：{tok}")


def cmd_set(args):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    if args.name is not None:
        u["name"] = args.name.strip() or args.id
    if args.role is not None:
        u["role"] = args.role
    if args.tools is not None:
        u["tools_mode"] = args.tools
    if args.cwd is not None:
        u["cwd"] = args.cwd.strip()
    save_registry(data)
    print(f"已更新账号 {args.id}：name={u['name']}, role={u['role']}, tools_mode={u['tools_mode']}, cwd={u.get('cwd')}")


def cmd_rotate(args):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    tok = (args.token or "").strip() or gen_token()
    if any(x.get("id") != args.id and x.get("token") == tok for x in data["users"]):
        sys.exit("错误：该访问码已被其他账号占用。")
    u["token"] = tok
    save_registry(data)
    print(f"已轮换账号 {args.id} 的访问码（立即生效）：{tok}")


def cmd_toggle(args, disable: bool):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    if disable and args.id == "admin" and not args.force:
        sys.exit("拒绝停用默认 admin 账号（如确认需要请加 --force）。")
    u["disabled"] = disable
    save_registry(data)
    print(f"账号 {args.id} 已{'停用' if disable else '启用'}（立即生效）。")


def cmd_delete(args):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    if args.id == "admin" and not args.force:
        sys.exit("拒绝删除默认 admin 账号（如确认需要请加 --force）。")
    data["users"] = [x for x in data["users"] if x.get("id") != args.id]
    save_registry(data)
    user_dir = os.path.join(USERS_DIR, args.id)
    if args.purge and os.path.isdir(user_dir):
        shutil.rmtree(user_dir)
        print(f"已删除账号 {args.id} 并清空目录 {user_dir}。")
    else:
        print(f"已从注册表移除账号 {args.id}（数据目录保留在 {user_dir}，加 --purge 可彻底清理）。")


def cmd_info(args):
    data = load_registry()
    u = find_user(data, args.id)
    if not u:
        sys.exit(f"错误：找不到账号 {args.id}。")
    user_dir = os.path.join(USERS_DIR, args.id)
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
    print(f"ID         : {u['id']}")
    print(f"名称       : {u.get('name', u['id'])}")
    print(f"角色       : {u.get('role', 'member')}")
    print(f"工具模式   : {u.get('tools_mode', 'safe')}")
    print(f"状态       : {'停用' if u.get('disabled') else '正常'}")
    print(f"访问码     : {u['token'] if args.show_token else mask_token(u['token'])}")
    print(f"独立 cwd   : {u.get('cwd', user_dir)}")
    print(f"数据目录   : {user_dir}（{fmt_size(dir_size(user_dir))}）")
    print(f"统计       : {convs} 个对话 · {msgs} 条消息 · {files} 个文件 · {arts} 个交互产物 · MEMORY.md {fmt_size(mem_sz)}")


def main():
    p = argparse.ArgumentParser(prog="xuyu-user", description="絮语多账号管理工具")
    sub = p.add_subparsers(dest="cmd", required=True)

    pl = sub.add_parser("list", help="列出所有账号")
    pl.add_argument("--show-tokens", action="store_true", help="显示完整访问码")
    pl.set_defaults(func=cmd_list)

    pa = sub.add_parser("add", help="创建新账号并生成访问码")
    pa.add_argument("id", help="账号 ID（如 alice、friend1）")
    pa.add_argument("--name", help="展示名称")
    pa.add_argument("--role", choices=["member", "admin"], default="member")
    pa.add_argument("--tools", choices=["safe", "full"], help="工具权限模式（member 默认 safe，admin 默认 full）")
    pa.add_argument("--token", help="自定义访问码（留空自动生成）")
    pa.set_defaults(func=cmd_add)

    ps = sub.add_parser("set", help="修改账号名称、角色或工具模式")
    ps.add_argument("id")
    ps.add_argument("--name")
    ps.add_argument("--role", choices=["member", "admin"])
    ps.add_argument("--tools", choices=["safe", "full"])
    ps.add_argument("--cwd")
    ps.set_defaults(func=cmd_set)

    pr = sub.add_parser("rotate", help="重置/轮换账号访问码")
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
