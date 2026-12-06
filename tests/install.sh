#!/usr/bin/env bash
# Tests for scripts/install.sh (REQ-20261114-41).
#
# The installer copies the maki plugin tree and merges the two files a user may
# already own (init.lua, plugin.toml) without overwriting what is there. These
# cases run against throwaway targets, so no real ~/.config/maki is touched.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL="$ROOT/scripts/install.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

ok() {
  echo "ok[$*]"
}

[[ -x "$INSTALL" ]] || fail "scripts/install.sh is missing or not executable"

# 1. Fresh install -----------------------------------------------------------

TARGET="$TMP/fresh"
MAKI_CONFIG_DIR="$TARGET" "$INSTALL" >/dev/null
[[ -f "$TARGET/lua/metronome/state.lua" ]] || fail "the lua tree was not copied"
[[ -f "$TARGET/lua/metronome/ui/panel.lua" ]] || fail "nested lua files were not copied"
[[ -f "$TARGET/init.lua" ]] || fail "init.lua was not created"
grep -q "metronome" "$TARGET/init.lua" || fail "init.lua does not load metronome"
grep -q "managed by scripts/install.sh" "$TARGET/init.lua" || fail "init.lua has no managed block"
[[ -f "$TARGET/plugin.toml" ]] || fail "plugin.toml was not created"
grep -q '^fs_read = true' "$TARGET/plugin.toml" || fail "plugin.toml is missing fs_read"
grep -q '^run = true' "$TARGET/plugin.toml" || fail "plugin.toml is missing run"
ok fresh

# The binary and the skill: what makes a fresh session enough. The binary is a
# stub here, so the test proves the placement and the executable bit without a
# cargo build; the real build is scripts/test-engine.sh's job.
PREFIX_DIR="$TMP/prefix"
VIBE="$TMP/vibe"
STUB="$TMP/metronome-stub"
printf '#!/bin/sh\necho stub\n' > "$STUB"
chmod +x "$STUB"
PREFIX="$PREFIX_DIR" VIBE_DIR="$VIBE" MAKI_CONFIG_DIR="$TARGET" "$INSTALL" --binary "$STUB" >/dev/null
[[ -x "$PREFIX_DIR/bin/metronome" ]] || fail "the engine binary was not installed"
[[ -f "$TARGET/skills/metronome-engine/SKILL.md" ]] || fail "the skill was not installed for maki"
[[ -f "$VIBE/skills/metronome-engine/SKILL.md" ]] || fail "the skill was not installed for vibe"
grep -q '^name: metronome-engine$' "$VIBE/skills/metronome-engine/SKILL.md" \
  || fail "the installed skill does not name itself"
ok engine-and-skill

# A retired module left by an older install is removed: a stale copy is a second
# implementation of a rule the engine now owns.
mkdir -p "$TARGET/lua/metronome"
printf 'return {} -- the old diff\n' > "$TARGET/lua/metronome/converge.lua"
PREFIX="$PREFIX_DIR" VIBE_DIR="$VIBE" MAKI_CONFIG_DIR="$TARGET" "$INSTALL" --binary "$STUB" >/dev/null
[[ ! -f "$TARGET/lua/metronome/converge.lua" ]] || fail "a retired module survived the install"
ok retired-module

# --no-engine leaves the maki plugin alone and installs neither binary nor skill.
PREFIX_DIR2="$TMP/prefix2"
PREFIX="$PREFIX_DIR2" VIBE_DIR="$TMP/vibe2" MAKI_CONFIG_DIR="$TARGET" "$INSTALL" --no-engine >/dev/null
[[ ! -e "$PREFIX_DIR2/bin/metronome" ]] || fail "--no-engine installed a binary"
[[ ! -e "$TMP/vibe2/skills" ]] || fail "--no-engine installed a skill"
ok no-engine

# 2. Existing init.lua is merged, not overwritten ----------------------------

TARGET="$TMP/merge-init"
mkdir -p "$TARGET"
printf -- '-- user code\nprint("hi")\n' > "$TARGET/init.lua"
MAKI_CONFIG_DIR="$TARGET" "$INSTALL" >/dev/null
grep -q 'user code' "$TARGET/init.lua" || fail "the user init.lua was overwritten"
grep -q 'print("hi")' "$TARGET/init.lua" || fail "the user init.lua lost a line"
grep -q 'managed by scripts/install.sh' "$TARGET/init.lua" || fail "the managed block was not added"

# A second run must replace the block, not append a second one.
MAKI_CONFIG_DIR="$TARGET" "$INSTALL" >/dev/null
count="$(grep -c 'managed by scripts/install.sh' "$TARGET/init.lua")"
[[ "$count" == "1" ]] || fail "the managed block was duplicated ($count)"
ok merge-init

# 3. Existing plugin.toml is merged, not overwritten -------------------------

TARGET="$TMP/merge-toml"
mkdir -p "$TARGET"
cat > "$TARGET/plugin.toml" <<'EOF'
[permissions]
fs_read = false
run = true

[custom]
foo = "bar"
EOF
MAKI_CONFIG_DIR="$TARGET" "$INSTALL" >/dev/null
grep -q '^fs_read = false' "$TARGET/plugin.toml" || fail "fs_read was overwritten"
grep -q '^run = true' "$TARGET/plugin.toml" || fail "run was lost"
grep -q '^fs_write = true' "$TARGET/plugin.toml" || fail "a missing permission was not added"
grep -q '^\[custom\]' "$TARGET/plugin.toml" || fail "the custom section was lost"
grep -q '^foo = "bar"' "$TARGET/plugin.toml" || fail "the custom key was lost"
ok merge-toml

# 4. A plugin.toml without a permissions section gets one --------------------

TARGET="$TMP/no-perm"
mkdir -p "$TARGET"
printf '[custom]\nfoo = "bar"\n' > "$TARGET/plugin.toml"
MAKI_CONFIG_DIR="$TARGET" "$INSTALL" >/dev/null
grep -q '^\[permissions\]' "$TARGET/plugin.toml" || fail "the permissions section was not added"
grep -q '^fs_read = true' "$TARGET/plugin.toml" || fail "the added permissions are empty"
grep -q '^\[custom\]' "$TARGET/plugin.toml" || fail "the custom section was lost"
ok no-perm

# 5. Dry run writes nothing --------------------------------------------------

TARGET="$TMP/dry"
MAKI_CONFIG_DIR="$TARGET" "$INSTALL" --dry-run >/dev/null
[[ ! -e "$TARGET/lua" ]] || fail "the dry run copied the lua tree"
[[ ! -e "$TARGET/init.lua" ]] || fail "the dry run wrote init.lua"
[[ ! -e "$TARGET/plugin.toml" ]] || fail "the dry run wrote plugin.toml"
ok dry-run

# 6. Help and bad usage ------------------------------------------------------

"$INSTALL" --help >/dev/null || fail "--help failed"
if "$INSTALL" --nonsense >/dev/null 2>&1; then
  fail "an unknown option was accepted"
fi
ok help

# 7. Dependencies -------------------------------------------------------------
#
# Installing what is missing is the default. INSTALL_DEPS=false is the escape
# hatch CI uses: the installer then names the gaps and refuses only when the
# engine cannot be built (cargo absent). A caller who brings a binary needs no
# Rust, and --dry-run never touches the machine.

"$INSTALL" --help | grep -q -- '--install-deps' && fail "--install-deps is gone: installing is the default"

# A PATH without cargo and without the engine's build tools: the advice appears,
# and the run refuses rather than installing the plugin and pretending.
BARE="$TMP/bin"
mkdir -p "$BARE"
for tool in bash sh env dirname pwd cat cp chmod mkdir rm grep sed tr mv date; do
  [[ -x "$(command -v "$tool" 2>/dev/null || true)" ]] && ln -sf "$(command -v "$tool")" "$BARE/$tool"
done
if PATH="$BARE" INSTALL_DEPS=false "$INSTALL" --dry-run >"$TMP/nodeps.out" 2>&1; then
  fail "the installer accepted a checkout it cannot build"
fi
grep -q 'missing:.*cargo' "$TMP/nodeps.out" || fail "the missing dependency was not named"
grep -q 'INSTALL_DEPS=false' "$TMP/nodeps.out" || fail "the way out was not named"
# --binary is the way out for a machine without Rust: no cargo needed, no refusal.
PATH="$BARE" INSTALL_DEPS=false "$INSTALL" --dry-run --binary "$STUB" >"$TMP/binary.out" 2>&1 \
  || fail "--binary was refused on a machine without cargo"
grep -q 'would install' "$TMP/binary.out" || fail "--binary did not plan the install"
# A fake apt-get proves the default path calls the machine's package manager
# rather than only advising. The fake records the call and installs nothing.
FAKEBIN="$TMP/fakebin"
mkdir -p "$FAKEBIN"
printf '#!/bin/sh\necho "$@" >> "%s/apt.log"\nexit 0\n' "$TMP" > "$FAKEBIN/apt-get"
chmod +x "$FAKEBIN/apt-get"
for tool in bash sh env dirname pwd cat cp chmod mkdir rm grep sed tr mv date; do
  [[ -x "$(command -v "$tool" 2>/dev/null || true)" ]] && ln -sf "$(command -v "$tool")" "$FAKEBIN/$tool"
done
AUTO_PREFIX="$TMP/auto-prefix"
AUTO_VIBE="$TMP/auto-vibe"
AUTO_TARGET="$TMP/auto-target"
PATH="$FAKEBIN" PREFIX="$AUTO_PREFIX" VIBE_DIR="$AUTO_VIBE" MAKI_CONFIG_DIR="$AUTO_TARGET" \
  "$INSTALL" --dry-run --binary "$STUB" >/dev/null 2>&1 || true
# --dry-run stops at the advice, so nothing is installed; without it the fake is called.
PATH="$FAKEBIN" PREFIX="$AUTO_PREFIX" VIBE_DIR="$AUTO_VIBE" MAKI_CONFIG_DIR="$AUTO_TARGET" \
  "$INSTALL" --binary "$STUB" >"$TMP/auto.out" 2>&1 || true
[[ -f "$TMP/apt.log" ]] || fail "the installer did not install a missing dependency by default"
grep -q 'install' "$TMP/apt.log" || fail "the package manager was called without an install"
ok dependencies

echo "PASS"
