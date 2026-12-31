#!/usr/bin/env bash
set -Eeuo pipefail
command -v luajit >/dev/null 2>&1 || { echo "SKIP: luajit not found"; exit 0; }
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/sink.lua" <<'EOF'
collectgarbage("collect")
local b0 = collectgarbage("count")
local s = 0
for i = 1, 500000 do
  local p = {x = i, y = i + 1}
  s = s + p.x + p.y
end
local b1 = collectgarbage("count")
print(string.format("sum=%d kb_delta=%.1f", s, b1 - b0))
EOF
echo "--- JIT ON (Allocation Sinking) ---"
luajit "$d/sink.lua"
echo "--- JIT OFF (-joff) ---"
luajit -joff "$d/sink.lua"
