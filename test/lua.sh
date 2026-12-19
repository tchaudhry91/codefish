#!/usr/bin/env bash
# Headless Lua checks: panel buffer creation, append, socket round-trip.
set -euo pipefail
cd "$(dirname "$0")/.."

nvim --headless -u NONE --cmd "set rtp+=$(pwd)" -c 'luafile test/lua-check.lua' -c 'qa!' 2>&1
