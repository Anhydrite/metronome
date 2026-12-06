#!/usr/bin/env bash
# install.sh — Install the Metronome maki plugin.
#
# Usage:
#   ./scripts/install.sh [--dry-run] [--force] [--help]
#
# Target:
#   $MAKI_CONFIG_DIR, else $XDG_CONFIG_HOME/maki, else ~/.config/maki.
#
# What it does:
#   - copies maki/lua/ into <target>/lua/, updating the plugin modules;
#   - merges maki/init.lua into <target>/init.lua inside a managed block,
#     preserving any code the user already has;
#   - merges the permissions of maki/plugin.toml into <target>/plugin.toml,
#     preserving existing keys, values and sections. A key the user already
#     set is never overwritten; a key set to false is left alone with a warning;
#   - removes the modules this version retired (converge, checks, recover,
#     implement, pipeline): a stale copy is a second implementation;
#   - installs the `metronome` binary into <prefix>/bin and the skill into
#     <target>/skills/metronome-engine and <vibe>/skills/metronome-engine, so a
#     fresh maki or vibe session is enough to drive the repository.
#
# --force replaces init.lua and plugin.toml instead of merging them. The lua
# modules are always updated, because they are the plugin itself.
#
# Whatever the engine needs and the machine lacks -- git, curl, python3
# (+jsonschema), jq, tmux, a C toolchain, and Rust when cargo is missing -- is
# installed by default with the machine's own package manager, then rustup. Set
# INSTALL_DEPS=false to only be told what is missing (CI does), and --dry-run
# always stops at the advice.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/maki"
TARGET="${MAKI_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/maki}"
BEGIN_MARK="-- >>> metronome (managed by scripts/install.sh) >>>"
END_MARK="-- <<< metronome <<<"

DRY_RUN=false
FORCE=false
NO_ENGINE=false
BINARY=""

usage() {
  cat <<EOF
Usage: $0 [--dry-run] [--force] [--help]

  --dry-run   Print what would change; write nothing.
  --force     Replace init.lua and plugin.toml instead of merging them.
  --no-engine Skip the metronome binary and the skill (plugin only).
  --binary PATH  Copy PATH as <prefix>/bin/metronome instead of building.
  --help      Show this help.

Environment:
  MAKI_CONFIG_DIR   Target directory (default: \$XDG_CONFIG_HOME/maki or ~/.config/maki)
  VIBE_DIR          Vibe home (default: ~/.vibe); the skill goes to its skills/
  PREFIX            Where the binary goes (default: ~/.local, so ~/.local/bin)
  SKIP_BUILD        true: install the existing engine/target/release/metronome
  INSTALL_DEPS      false: only name the missing dependencies, install nothing
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --force|-f) FORCE=true ;;
    --no-engine) NO_ENGINE=true ;;
    --binary)
      shift
      BINARY="${1:-}"
      [[ -n "$BINARY" ]] || { echo "error: --binary needs a path" >&2; exit 2; }
      ;;
    --help|-h) usage; exit 0 ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

log() {
  echo "  $*"
}

# Merge the source init.lua into the destination inside a managed block. The
# block is replaced on a rerun, never duplicated, and code outside it is kept.
merge_init() {
  local src="$1" dest="$2"

  if [[ "$FORCE" == true || ! -f "$dest" ]]; then
    if [[ "$DRY_RUN" == true ]]; then
      log "would write $dest"
      return
    fi
    mkdir -p "$(dirname "$dest")"
    {
      echo "$BEGIN_MARK"
      cat "$src"
      echo "$END_MARK"
    } > "$dest"
    return
  fi

  if [[ "$DRY_RUN" == true ]]; then
    log "would merge $src into $dest"
    return
  fi

  local tmp="$dest.metronome.$$"
  local in_block=false
  local found=false
  : > "$tmp"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == "$BEGIN_MARK" ]]; then
      found=true
      in_block=true
      {
        echo "$BEGIN_MARK"
        cat "$src"
        echo "$END_MARK"
      } >> "$tmp"
      continue
    fi
    if [[ "$in_block" == true ]]; then
      if [[ "$line" == "$END_MARK" ]]; then
        in_block=false
      fi
      continue
    fi
    printf '%s\n' "$line" >> "$tmp"
  done < "$dest"

  if [[ "$found" == false ]]; then
    {
      echo ""
      echo "$BEGIN_MARK"
      cat "$src"
      echo "$END_MARK"
    } >> "$tmp"
  fi
  mv "$tmp" "$dest"
}

# Merge the source permissions into the destination TOML. Existing keys are
# preserved, including explicit false values; missing keys are inserted at the
# end of the [permissions] section, or in a new section when there is none.
merge_toml() {
  local src="$1" dest="$2"

  if [[ "$FORCE" == true || ! -f "$dest" ]]; then
    if [[ "$DRY_RUN" == true ]]; then
      log "would write $dest"
      return
    fi
    mkdir -p "$(dirname "$dest")"
    cp "$src" "$dest"
    return
  fi

  if [[ "$DRY_RUN" == true ]]; then
    log "would merge permissions into $dest"
    return
  fi

  local keys=()
  local in_perm=false
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^\[([^]]+)\] ]]; then
      if [[ "${BASH_REMATCH[1]}" == "permissions" ]]; then
        in_perm=true
      else
        in_perm=false
      fi
      continue
    fi
    if [[ "$in_perm" == true && "$line" =~ ^[[:space:]]*([A-Za-z0-9_]+)[[:space:]]*=[[:space:]]*true[[:space:]]*$ ]]; then
      keys+=("${BASH_REMATCH[1]}")
    fi
  done < "$src"

  local missing=()
  local key
  for key in "${keys[@]}"; do
    if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$dest"; then
      if grep -qE "^[[:space:]]*${key}[[:space:]]*=[[:space:]]*false" "$dest"; then
        echo "  ! $key is false in $dest; leaving it untouched" >&2
      fi
    else
      missing+=("$key")
    fi
  done

  if [[ ${#missing[@]} -eq 0 ]]; then
    return
  fi

  if grep -qE '^\[permissions\]' "$dest"; then
    local tmp="$dest.metronome.$$"
    local inserted=false
    in_perm=false
    : > "$tmp"
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" =~ ^\[([^]]+)\] ]]; then
        if [[ "$in_perm" == true && "$inserted" == false ]]; then
          for key in "${missing[@]}"; do
            echo "$key = true" >> "$tmp"
          done
          inserted=true
        fi
        if [[ "${BASH_REMATCH[1]}" == "permissions" ]]; then
          in_perm=true
        else
          in_perm=false
        fi
        printf '%s\n' "$line" >> "$tmp"
        continue
      fi
      printf '%s\n' "$line" >> "$tmp"
    done < "$dest"
    if [[ "$in_perm" == true && "$inserted" == false ]]; then
      for key in "${missing[@]}"; do
        echo "$key = true" >> "$tmp"
      done
    fi
    mv "$tmp" "$dest"
  else
    {
      echo ""
      echo "[permissions]"
      for key in "${missing[@]}"; do
        echo "$key = true"
      done
    } >> "$dest"
  fi
}

# Validate the payload before touching anything.
[[ -d "$SRC/lua/metronome" ]] || {
  echo "error: missing $SRC/lua/metronome" >&2
  exit 1
}
[[ -f "$SRC/init.lua" ]] || {
  echo "error: missing $SRC/init.lua" >&2
  exit 1
}
[[ -f "$SRC/plugin.toml" ]] || {
  echo "error: missing $SRC/plugin.toml" >&2
  exit 1
}

echo "Metronome installer"
echo "  source: $SRC"
echo "  target: $TARGET"
if [[ "$DRY_RUN" == true ]]; then
  echo "  mode:   dry run"
fi
echo ""

if [[ "$DRY_RUN" == true ]]; then
  log "would copy $SRC/lua/ -> $TARGET/lua/"
else
  mkdir -p "$TARGET/lua"
  cp -R "$SRC/lua/." "$TARGET/lua/"
  log "copied lua modules -> $TARGET/lua/"
fi

merge_init "$SRC/init.lua" "$TARGET/init.lua"
merge_toml "$SRC/plugin.toml" "$TARGET/plugin.toml"

# A module this version no longer ships must not survive an upgrade: a copy of the
# old `converge.lua` next to the engine would be a second implementation of the
# same rule, and the one nobody reads wins.
for retired in converge checks recover implement pipeline; do
  stale="$TARGET/lua/metronome/$retired.lua"
  if [[ -f "$stale" ]]; then
    if [[ "$DRY_RUN" == true ]]; then
      log "would remove retired $stale"
    else
      rm -f "$stale"
      log "removed retired $stale"
    fi
  fi
done

# Everything the engine and the skill need, in one place. `missing` collects the
# program names a caller would notice, so the advice is actionable rather than a
# wall of checks.
missing_deps() {
  local name
  for name in "$@"; do
    command -v "$name" >/dev/null 2>&1 || echo "$name"
  done
}

package_manager() {
  local pm
  for pm in apt-get dnf apk pacman zypper brew; do
    command -v "$pm" >/dev/null 2>&1 && { echo "$pm"; return; }
  done
  echo ""
}

# Install a dependency set with the machine's own package manager. Only ever
# called when something is missing and the caller did not opt out.
install_system_deps() {
  local pm
  pm="$(package_manager)"
  if [[ -z "$pm" ]]; then
    echo "error: no supported package manager (apt-get, dnf, apk, pacman, zypper, brew)" >&2
    return 1
  fi
  if [[ "$DRY_RUN" == true ]]; then
    log "would install system dependencies with $pm"
    return 0
  fi
  log "installing system dependencies with $pm"
  case "$pm" in
    apt-get)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq && apt-get install -y -qq git curl ca-certificates build-essential python3 python3-jsonschema jq tmux
      ;;
    dnf) dnf install -y git curl ca-certificates gcc gcc-c++ make python3 python3-jsonschema jq tmux ;;
    apk) apk add --no-cache git curl ca-certificates build-base python3 py3-jsonschema jq tmux ;;
    pacman) pacman -Sy --noconfirm --needed git curl ca-certificates base-devel python3 python-jsonschema jq tmux ;;
    zypper) zypper --non-interactive install git curl ca-certificates gcc gcc-c++ make python3 python3-jsonschema jq tmux ;;
    brew) brew install git curl python@3 jq tmux rust ;;
  esac
}

install_rust() {
  if command -v cargo >/dev/null 2>&1; then
    return 0
  fi
  if [[ "$DRY_RUN" == true ]]; then
    log "would install Rust with rustup"
    return 0
  fi
  log "installing Rust with rustup (cargo is missing)"
  if ! command -v curl >/dev/null 2>&1; then
    echo "error: curl is missing too; install curl first" >&2
    return 1
  fi
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
    | sh -s -- -y --profile minimal --default-toolchain stable
  # The toolchain lands in ~/.cargo, which this shell has not read yet.
  # shellcheck disable=SC1091
  [[ -f "$HOME/.cargo/env" ]] && . "$HOME/.cargo/env"
  command -v cargo >/dev/null 2>&1
}

ensure_deps() {
  local need="git python3"
  # The engine cannot be built without Rust; a caller who brings a binary does
  # not need it, and neither does --no-engine.
  [[ "$NO_ENGINE" == true || -n "$BINARY" ]] || need="$need cargo"
  local missing
  missing="$(missing_deps $need tmux jq | tr '\n' ' ')"
  missing="${missing% }"

  if [[ -z "$missing" ]]; then
    return 0
  fi

  # Installing what is missing is the default; --dry-run and INSTALL_DEPS=false
  # stop at the advice, so a rehearsal never touches the machine and CI can test
  # the message.
  if [[ "$DRY_RUN" != true && "${INSTALL_DEPS:-true}" != false ]]; then
    install_system_deps || return 1
    if [[ "$need" == *cargo* ]] && ! install_rust; then
      echo "error: Rust could not be installed; pass --binary PATH or install cargo by hand" >&2
      return 1
    fi
    return 0
  fi
  log "missing: $missing"
  if [[ "$need" == *cargo* ]] && ! command -v cargo >/dev/null 2>&1; then
    log "cargo is required to build the engine (or pass --binary PATH)"
  fi
  log "run without --dry-run to install them (INSTALL_DEPS=false opts out)"
  # tmux and jq are for the pipeline at run time, not to build it: say so and go
  # on rather than refusing the plugin install because a runtime tool is absent.
  for name in $missing; do
    [[ "$name" == cargo ]] && return 1
  done
  return 0
}

install_engine() {
  local prefix="${PREFIX:-$HOME/.local}"
  local bindir="$prefix/bin"
  local vibe="${VIBE_DIR:-$HOME/.vibe}"
  local skill_src="$ROOT/engine/skill/SKILL.md"

  if [[ "$NO_ENGINE" == true ]]; then
    log "skipping the engine and the skill (--no-engine)"
    return
  fi
  [[ -f "$skill_src" ]] || {
    echo "error: missing $skill_src" >&2
    exit 1
  }

  local source="$BINARY"
  if [[ -n "$source" ]]; then
    [[ -f "$source" ]] || {
      echo "error: $source is not a file" >&2
      exit 1
    }
  else
    source="$ROOT/engine/target/release/metronome"
    if [[ "${SKIP_BUILD:-false}" != true ]]; then
      if [[ "$DRY_RUN" == true ]]; then
        log "would build engine/ with cargo"
      else
        ( cd "$ROOT/engine" && cargo build --quiet --release ) || {
          echo "error: the engine did not build" >&2
          exit 1
        }
      fi
    fi
  fi

  if [[ "$DRY_RUN" == true ]]; then
    log "would install $source -> $bindir/metronome"
  else
    mkdir -p "$bindir"
    # Written beside the target and renamed into place: a running `metronome
    # serve` holds the old inode, and `cp` onto a busy executable fails with
    # "Text file busy". A rename never does, and the running session keeps its
    # own copy until it ends.
    staged="$bindir/.metronome.new.$$"
    cp "$source" "$staged" && chmod +x "$staged" && mv -f "$staged" "$bindir/metronome" || {
      rm -f "$staged"
      echo "error: cannot install $bindir/metronome" >&2
      exit 1
    }
    log "installed binary -> $bindir/metronome"
  fi

  # The skill is what a session reads; both hosts load <home>/skills/<name>/SKILL.md
  # and both are installed, because the point is that either one is enough.
  local dir
  for dir in "$TARGET" "$vibe"; do
    if [[ "$DRY_RUN" == true ]]; then
      log "would install skill -> $dir/skills/metronome-engine/SKILL.md"
      continue
    fi
    mkdir -p "$dir/skills/metronome-engine"
    cp "$skill_src" "$dir/skills/metronome-engine/SKILL.md"
    log "installed skill -> $dir/skills/metronome-engine/SKILL.md"
  done

  case ":$PATH:" in
    *":$bindir:"*) ;;
    *) log "warning: $bindir is not on PATH; add it so the metronome command resolves in a session" ;;
  esac
}

ensure_deps || exit 1

install_engine

echo ""
echo "Done. The skill is installed for maki AND for vibe, and metronome is on PATH:"
echo "  maki : /reload (skills and plugin are read from disk at reload)"
echo "  vibe : open a session in your project; the skill is read on start, /reload also works"
echo "  then : metronome doctor   (in the project: does this checkout have everything?)"
echo "  a running agent keeps its own copy; the new binary is live on the next call."
