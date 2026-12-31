#!/usr/bin/env bash
set -Eeuo pipefail
command -v luajit >/dev/null 2>&1 || { echo "SKIP: luajit not found"; exit 0; }
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/sum.lua" <<'EOF'
local function sum(n)
  local s = 0
  for i = 1, n do s = s + i end
  return s
end
return sum(100)
EOF
luajit -bl "$d/sum.lua"
