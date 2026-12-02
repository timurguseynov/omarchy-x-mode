#!/usr/bin/env bash
# Build the hyprbars plugin into this directory. Building only: the installed
# copy (~/.local/share/hyprbars/x-mode-hyprbars.so) is written by install.sh,
# and only after it has unloaded the plugin it replaces.
#
# That split is not tidiness. Hyprland maps the .so into its own address space
# and runs the plugin's code in place, so writing over the file (or deleting it)
# while the plugin is loaded pulls the pages out from under the running
# compositor: the next call into the plugin lands in memory that is no longer
# there, and the whole session dies -- a session-wide crash from a file copy.
# install.sh therefore unloads first and copies while nothing maps the file.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

# Hyprland headers are provided by hyprpm's cache.
HEADERS="$(ls -d /var/cache/hyprpm/*/headersRoot 2>/dev/null | head -n1 || true)"
if [[ -z ${HEADERS} ]]; then
  echo "hyprpm headers not found. Run 'hyprpm update' first." >&2
  exit 1
fi

# What we build against, said out loud. The version inside headersRoot's
# hyprland.pc is a label of the snapshot hyprpm took, not the ABI: this session
# proves it -- the cache says 0.56.2 while the plugin it builds loads into
# 0.57.2, in the nest and in the session. So a mismatch is a warning to read, not
# a refusal: refusing here would have blocked the only header set the patched
# hyprbars compiles against at all (the distribution's /usr/include/hyprland has
# moved Window.hpp and no EventManager.hpp/KeybindManager.hpp).
BUILT_AGAINST="$(PKG_CONFIG_PATH="${HEADERS}/share/pkgconfig" pkg-config --modversion hyprland 2>/dev/null || echo unknown)"
RUNNING="$(hyprctl version 2>/dev/null | sed -n '1s/^Hyprland \([0-9.]*\).*/\1/p')"
echo "==> building hyprbars"
echo "    headers: $HEADERS ($BUILT_AGAINST)"
[[ -n ${RUNNING:-} ]] && echo "    running: $RUNNING"
if [[ -n ${RUNNING:-} && ${BUILT_AGAINST} != "${RUNNING}"* && ${BUILT_AGAINST} != unknown ]]; then
  echo "    note: the header label ($BUILT_AGAINST) is not the running version ($RUNNING)." >&2
  echo "          It is a snapshot label; the ABI is what decides, and the nest is" >&2
  echo "          where a load is proven. If the plugin is refused at load, that is" >&2
  echo "          the place to look, not this line." >&2
fi
make -C "$HERE" clean
# -j: the Makefile has one object per source now, so the five translate units
# compile side by side. JOBS overrides it for a machine that is busy already.
PKG_CONFIG_PATH="${HEADERS}/share/pkgconfig" make -C "$HERE" -j"${JOBS:-$(nproc)}" all
echo "==> built ${HERE}/hyprbars.so"
