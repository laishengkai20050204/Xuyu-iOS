#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$REPO_ROOT/server"
DST="/opt/xuyu-backend"

echo "[1/5] 校验 Python 语法..."
python3 -m py_compile "$SRC"/*.py "$SRC"/engines/*.py "$SRC"/backend/*.py "$SRC"/skills/scripts/*.py

echo "[2/5] 运行隔离回归测试..."
/opt/xuyu-backend/venv/bin/python "$REPO_ROOT/scripts/test_backend.py"

echo "[3/5] 同步代码与内置技能至 $DST（保留 venv）..."
sudo cp "$SRC"/*.py "$DST/"
sudo mkdir -p "$DST/engines" "$DST/backend" "$DST/skills" /var/lib/xuyu/skills
sudo rm -f "$DST"/engines/*.py "$DST"/backend/*.py
sudo cp "$SRC"/engines/*.py "$DST/engines/"
sudo cp "$SRC"/backend/*.py "$DST/backend/"
sudo rm -rf "$DST/skills"
sudo cp -r "$SRC/skills" "$DST/skills"
sudo chown -R ubuntu:ubuntu "$DST"/*.py "$DST/engines" "$DST/backend" "$DST/skills" /var/lib/xuyu/skills
sudo chmod 0644 "$DST"/*.py "$DST"/engines/*.py "$DST"/backend/*.py
sudo chmod 0755 "$DST/xuyu_users.py" "$DST/skills/scripts/office_tool.py"

echo "[4/5] 重启 xuyu-backend.service..."
sudo systemctl restart xuyu-backend.service

echo "[5/5] 健康检查..."
for i in $(seq 1 15); do
    if out="$(curl -sf http://127.0.0.1:8095/health)"; then
        echo "$out"
        echo "部署完成（耗时 ${i}s）。"
        exit 0
    fi
    sleep 1
done
echo "健康检查超时！请检查 journalctl -u xuyu-backend" >&2
exit 1
