#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$REPO_ROOT/server"
DST="/opt/xuyu-backend"

echo "[1/4] 校验 Python 语法..."
python3 -m py_compile "$SRC/xuyu_backend.py" "$SRC/xuyu_users.py" "$SRC"/engines/*.py

echo "[2/4] 同步代码至 $DST（保留 venv）..."
sudo cp "$SRC/xuyu_backend.py" "$SRC/xuyu_users.py" "$DST/"
sudo mkdir -p "$DST/engines"
sudo rm -f "$DST"/engines/*.py
sudo cp "$SRC"/engines/*.py "$DST/engines/"
sudo chown ubuntu:ubuntu "$DST/xuyu_backend.py" "$DST/xuyu_users.py" "$DST"/engines/*.py
sudo chmod 0644 "$DST/xuyu_backend.py" "$DST"/engines/*.py
sudo chmod 0755 "$DST/xuyu_users.py"

echo "[3/4] 重启 xuyu-backend.service..."
sudo systemctl restart xuyu-backend.service

echo "[4/4] 健康检查..."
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
