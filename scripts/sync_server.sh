#!/usr/bin/env bash
set -euo pipefail

SRC="${1:-/opt/xuyu-backend}"
DST="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/server"

rsync -a --delete \
  --exclude='__pycache__' \
  --exclude='*.pyc' \
  --exclude='.git' \
  --exclude='models' \
  --exclude='office-node' \
  --exclude='venv' \
  --exclude='*.db*' \
  "$SRC/" "$DST/"

if grep -rn "sk-ws-" "$DST" >/dev/null 2>&1; then
  echo "ERROR: DashScope secret leak detected in $DST" >&2
  exit 1
fi

python3 -B - "$DST" <<'PY'
import ast, os, sys
root = sys.argv[1]
count = 0
for dp, _, fns in os.walk(root):
    for fn in fns:
        if fn.endswith(".py"):
            p = os.path.join(dp, fn)
            ast.parse(open(p, encoding="utf-8").read(), filename=p)
            count += 1
print(f"OK: synced and AST-verified {count} Python files in {root}")
PY
