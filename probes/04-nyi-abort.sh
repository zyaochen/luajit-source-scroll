#!/usr/bin/env bash
set -Eeuo pipefail
command -v luajit >/dev/null 2>&1 || { echo "SKIP: luajit not found"; exit 0; }
luajit -jv -e '
  local t = {a = 1, b = 2, c = 3}
  local s = 0
  for i = 1, 200 do
    for _, v in next, t do s = s + v end
  end
  print("s =", s)
'
