#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "=== Static validation (task root: $ROOT) ==="
for f in task.yaml Dockerfile setup.sh solution.sh grader.py; do
  [[ -f "$f" ]] || { echo "FAIL: missing $f" >&2; exit 1; }
done
bash -n setup.sh
bash -n solution.sh
python3 -c "import ast, pathlib; ast.parse(pathlib.Path('grader.py').read_text())"
echo "OK: required files, shell syntax, grader.py parses (AST only)."
echo "Note: grader.py imports apex_arena at runtime — not validated here."
