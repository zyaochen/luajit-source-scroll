#!/usr/bin/env bash
set -Eeuo pipefail
command -v luajit >/dev/null 2>&1 || { echo "SKIP: luajit not found"; exit 0; }
luajit -v
luajit -e '
  local on = {jit.status()}
  print("jit.version =", jit.version, "arch =", jit.arch)
  print("jit.status  =", table.concat({tostring(on[1]), select(2, unpack(on))}, ", "))
'
