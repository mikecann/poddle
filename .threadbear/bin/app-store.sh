#!/bin/sh
# Poddle's newest App Store versions as JSON, for its Threadbear plugin. scripts/asc-status.mjs asks
# Apple. On a computer without the key there are none, and
# the panel doesn't show.
script="$(dirname "$0")/../../scripts/asc-status.mjs"
if [ ! -f "$script" ] || ! ls "$HOME"/.config/poddle/AuthKey_*.p8 >/dev/null 2>&1; then
  echo '{"versions":[]}'
  exit 0
fi
exec node "$script" 6825613455
