#!/usr/bin/env bash
set -Eeuo pipefail
command -v luajit >/dev/null 2>&1 || { echo "SKIP: luajit not found"; exit 0; }
luajit -jv -e '
  local s = 0
  for i = 1, 10000 do s = s + i * 2 end
  print("sum =", s)
'
