#!/usr/bin/env bash
set -Eeuo pipefail
command -v luajit >/dev/null 2>&1 || { echo "SKIP: luajit not found"; exit 0; }
luajit -e '
  local ffi = require("ffi")
  ffi.cdef[[ struct pkt { uint8_t tag; uint64_t ts; uint32_t len; }; ]]
  print("sizeof(struct pkt) =", ffi.sizeof("struct pkt"))
  print("offset(ts)         =", ffi.offsetof("struct pkt", "ts"))
  print("offset(len)        =", ffi.offsetof("struct pkt", "len"))
'
