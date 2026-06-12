#!/usr/bin/env bash
#===============================================================================
# import_skill.sh — Import AI Agent Skills (SKILL.md) for Claude Code,
#                   GitHub Copilot, or OpenAI Codex.
#
# Usage:
#   import_skill.sh -a claude|copilot|codex [-e personal|project] [-f] [-t] \
#                   [-n custom-name] <source>
#
#   <source> can be:
#     - a directory containing SKILL.md          (single skill)
#     - a directory containing skill subfolders  (bulk import)
#     - a single .md file                        (wrapped into <name>/SKILL.md)
#     - a git URL (https://... or git@...)       (cloned to temp, then imported)
#
# Options:
#   -a   Target agent: claude | copilot | codex            (required)
#   -e   Environment:  personal (default) | project
#   -n   Override skill name (single-skill import only)
#   -f   Force overwrite if a different skill with the same name exists
#   -t   Smoke-test: run a minimal headless prompt against the agent CLI
#   -h   Show help
#
# Destination mapping:
#   agent    personal              project
#   claude   ~/.claude/skills      ./.claude/skills
#   copilot  ~/.copilot/skills     ./.github/skills
#   codex    ~/.codex/skills       ./.agents/skills
#===============================================================================

set -euo pipefail

#--------------------------------- logging ------------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[0;31m'; C_GRN=$'\033[0;32m'; C_YLW=$'\033[0;33m'
  C_BLU=$'\033[0;34m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_RST=""
fi
log_info()  { echo "${C_BLU}[INFO]${C_RST}  $*"; }
log_ok()    { echo "${C_GRN}[ OK ]${C_RST}  $*"; }
log_warn()  { echo "${C_YLW}[WARN]${C_RST}  $*" >&2; }
log_error() { echo "${C_RED}[FAIL]${C_RST}  $*" >&2; }
die()       { log_error "$*"; exit 1; }

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

#--------------------------------- args ---------------------------------------
AGENT=""
ENVIRONMENT="personal"
FORCE=0
SMOKE_TEST=0
CUSTOM_NAME=""

while getopts ":a:e:n:fth" opt; do
  case "$opt" in
    a) AGENT="$OPTARG" ;;
    e) ENVIRONMENT="$OPTARG" ;;
    n) CUSTOM_NAME="$OPTARG" ;;
    f) FORCE=1 ;;
    t) SMOKE_TEST=1 ;;
    h) usage 0 ;;
    :) die "Option -$OPTARG requires an argument (use -h for help)" ;;
    *) die "Unknown option: -$OPTARG (use -h for help)" ;;
  esac
done
shift $((OPTIND - 1))

[[ $# -ge 1 ]] || die "Missing <source> argument (use -h for help)"
SOURCE="$1"

case "$AGENT" in
  claude|copilot|codex) ;;
  "") die "-a is required: claude | copilot | codex" ;;
  *)  die "Invalid agent '$AGENT'. Allowed: claude | copilot | codex" ;;
esac

case "$ENVIRONMENT" in
  personal|project) ;;
  *) die "Invalid environment '$ENVIRONMENT'. Allowed: personal | project" ;;
esac

#--------------------------- destination resolution ---------------------------
resolve_dest_root() {
  local agent="$1" env="$2"
  if [[ "$env" == "personal" ]]; then
    case "$agent" in
      claude)  echo "$HOME/.claude/skills" ;;
      copilot) echo "$HOME/.copilot/skills" ;;
      codex)   echo "$HOME/.codex/skills" ;;
    esac
  else
    # Project scope: anchor to the git repo root if we're inside one,
    # otherwise use the current working directory.
    local root
    root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
    case "$agent" in
      claude)  echo "$root/.claude/skills" ;;
      copilot) echo "$root/.github/skills" ;;
      codex)   echo "$root/.agents/skills" ;;
    esac
  fi
}

DEST_ROOT="$(resolve_dest_root "$AGENT" "$ENVIRONMENT")"

#------------------------------ source handling -------------------------------
TMP_DIR=""
cleanup() {
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
  return 0
}
trap cleanup EXIT

is_git_url() {
  [[ "$1" =~ ^(https?://|git@|ssh://).*$ ]]
}

# Populates SRC_PATH with a local path to work with.
SRC_PATH=""
if is_git_url "$SOURCE"; then
  command -v git >/dev/null 2>&1 || die "git is required to import from a repository URL"
  TMP_DIR="$(mktemp -d -t import_skill.XXXXXX)"
  log_info "Cloning repository: $SOURCE"
  git clone --depth 1 --quiet "$SOURCE" "$TMP_DIR/repo" \
    || die "Failed to clone $SOURCE"
  SRC_PATH="$TMP_DIR/repo"
else
  SRC_PATH="$SOURCE"
  [[ -e "$SRC_PATH" ]] || die "Source not found: $SRC_PATH"
fi

#----------------------------- frontmatter utils ------------------------------
# Extract a frontmatter field value from a SKILL.md (first --- ... --- block).
# Tolerates CRLF line endings and a UTF-8 BOM (common for files edited on
# Windows / stored on /mnt/c in WSL).
fm_get() {
  local file="$1" key="$2"
  awk -v key="$key" '
    { sub(/\r$/, "") }                      # strip CR from CRLF
    NR==1 { sub(/^\xef\xbb\xbf/, "") }      # strip UTF-8 BOM
    NR==1 && $0=="---" { in_fm=1; next }
    in_fm && $0=="---" { exit }
    in_fm {
      if ($0 ~ "^" key ":") {
        sub("^" key ":[[:space:]]*", "")
        gsub(/^["'\'']|["'\'']$/, "")
        sub(/[[:space:]]+$/, "")            # trim trailing whitespace
        print
        exit
      }
    }
  ' "$file"
}

has_frontmatter() {
  local first bom=$'\xef\xbb\xbf'
  first="$(head -n 1 "$1" 2>/dev/null | tr -d '\r')"
  first="${first#"$bom"}"
  [[ "$first" == "---" ]]
}

content_hash() {
  # Hash all file contents of a skill dir, path-relative, order-stable.
  ( cd "$1" && find . -type f -print0 | sort -z \
      | xargs -0 sha256sum 2>/dev/null | sha256sum | awk '{print $1}' )
}

#----------------------------- skill validation -------------------------------
validate_skill_dir() {
  local dir="$1" errors=0
  local skill_md="$dir/SKILL.md"

  if [[ ! -f "$skill_md" ]]; then
    log_error "Missing SKILL.md in: $dir"
    return 1
  fi

  if ! has_frontmatter "$skill_md"; then
    log_error "SKILL.md has no YAML frontmatter (must start with ---): $skill_md"
    return 1
  fi

  local name desc
  name="$(fm_get "$skill_md" name)"
  desc="$(fm_get "$skill_md" description)"

  if [[ -z "$name" ]]; then
    log_error "Frontmatter field 'name' is missing or empty: $skill_md"
    errors=1
  elif [[ ! "$name" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    log_error "Invalid 'name: $name' — must be lowercase letters/digits with hyphens"
    errors=1
  fi

  if [[ -z "$desc" ]]; then
    log_error "Frontmatter field 'description' is missing or empty: $skill_md"
    errors=1
  fi

  local dirname
  dirname="$(basename "$dir")"
  if [[ -n "$name" && "$name" != "$dirname" ]]; then
    log_warn "Skill 'name: $name' differs from directory name '$dirname' (recommended to match)"
  fi

  local lines
  lines="$(wc -l < "$skill_md")"
  if (( lines > 500 )); then
    log_warn "SKILL.md is $lines lines (>500). Consider moving details to references/"
  fi

  return $errors
}

#----------------------------- duplicate checks -------------------------------
# Returns 0 = no conflict, 1 = identical duplicate, 2 = name conflict
check_duplicates() {
  local skill_name="$1" src_dir="$2"
  local dest_dir="$DEST_ROOT/$skill_name"

  # 1) Same directory name already installed
  if [[ -d "$dest_dir" ]]; then
    if [[ "$(content_hash "$src_dir")" == "$(content_hash "$dest_dir")" ]]; then
      return 1
    fi
    return 2
  fi

  # 2) Another installed skill declares the same frontmatter name
  if [[ -d "$DEST_ROOT" ]]; then
    local existing
    while IFS= read -r existing; do
      local existing_name
      existing_name="$(fm_get "$existing" name)"
      if [[ "$existing_name" == "$skill_name" ]]; then
        log_warn "Skill name '$skill_name' already declared by: $existing"
        return 2
      fi
    done < <(find "$DEST_ROOT" -mindepth 2 -maxdepth 2 -name SKILL.md 2>/dev/null)
  fi

  return 0
}

#------------------------------- install one ----------------------------------
INSTALLED_SKILLS=()

install_skill() {
  local src_dir="$1"
  local skill_md="$src_dir/SKILL.md"
  local skill_name

  skill_name="$(fm_get "$skill_md" name)"
  [[ -n "$CUSTOM_NAME" ]] && skill_name="$CUSTOM_NAME"
  [[ -n "$skill_name" ]] || skill_name="$(basename "$src_dir")"

  log_info "Importing skill '$skill_name' -> $DEST_ROOT/$skill_name"

  # Pre-install validation of the source
  validate_skill_dir "$src_dir" || die "Source skill failed validation: $src_dir"

  # Duplicate handling
  local dup_status=0
  check_duplicates "$skill_name" "$src_dir" || dup_status=$?
  case "$dup_status" in
    1)
      log_ok "Identical skill '$skill_name' already installed — skipping"
      return 0
      ;;
    2)
      if (( FORCE )); then
        log_warn "Overwriting existing skill '$skill_name' (-f)"
        rm -rf "${DEST_ROOT:?}/$skill_name"
      else
        die "Skill '$skill_name' already exists with different content. Use -f to overwrite."
      fi
      ;;
  esac

  # Copy
  mkdir -p "$DEST_ROOT"
  local dest_dir="$DEST_ROOT/$skill_name"
  mkdir -p "$dest_dir"
  cp -R "$src_dir/." "$dest_dir/"
  rm -rf "$dest_dir/.git" 2>/dev/null || true

  # Post-install validation: structure + content integrity
  validate_skill_dir "$dest_dir" || die "Post-install validation failed: $dest_dir"
  if [[ "$(content_hash "$src_dir")" != "$(content_hash "$dest_dir")" ]]; then
    # .git removal legitimately changes the hash; re-check ignoring that case
    if [[ ! -d "$src_dir/.git" ]]; then
      die "Content hash mismatch after copy: $dest_dir"
    fi
  fi

  log_ok "Installed and validated: $dest_dir"
  INSTALLED_SKILLS+=("$skill_name")
}

#----------------------------- source dispatch --------------------------------
import_from_source() {
  local src="$1"

  if [[ -f "$src" ]]; then
    # Single .md file -> wrap into <name>/SKILL.md
    [[ "$src" == *.md ]] || die "Single-file source must be a .md file: $src"
    local name
    name="$(fm_get "$src" name)"
    [[ -n "$CUSTOM_NAME" ]] && name="$CUSTOM_NAME"
    if [[ -z "$name" ]]; then
      name="$(basename "$src" .md | tr '[:upper:]_ ' '[:lower:]--')"
      log_warn "No 'name' in frontmatter; derived name: $name"
    fi
    [[ -n "$TMP_DIR" ]] || TMP_DIR="$(mktemp -d -t import_skill.XXXXXX)"
    local wrap="$TMP_DIR/wrap/$name"
    mkdir -p "$wrap"
    cp "$src" "$wrap/SKILL.md"
    # If the file had no frontmatter at all, fail clearly in validation
    install_skill "$wrap"
    return
  fi

  [[ -d "$src" ]] || die "Source is neither file nor directory: $src"

  if [[ -f "$src/SKILL.md" ]]; then
    install_skill "$src"
    return
  fi

  # Bulk: find skill subdirectories (any depth, e.g. repo/skills/foo/SKILL.md)
  local found=0 skill_md
  while IFS= read -r skill_md; do
    found=1
    if [[ -n "$CUSTOM_NAME" ]]; then
      die "-n cannot be used with bulk import (multiple skills found)"
    fi
    install_skill "$(dirname "$skill_md")"
  done < <(find "$src" -name SKILL.md -not -path '*/.git/*' | sort)

  (( found )) || die "No SKILL.md found anywhere under: $src"
}

#------------------------------- smoke test -----------------------------------
smoke_test() {
  local skill_name="$1"
  local cli prompt
  prompt="List your available skills. Reply with only 'SKILL FOUND: $skill_name' if a skill named '$skill_name' is available to you, otherwise reply 'SKILL NOT FOUND'."

  case "$AGENT" in
    claude)  cli="claude" ;;
    copilot) cli="copilot" ;;
    codex)   cli="codex" ;;
  esac

  if ! command -v "$cli" >/dev/null 2>&1; then
    log_warn "Smoke test skipped: '$cli' CLI not found in PATH"
    return 0
  fi

  log_info "Smoke test via '$cli' (this consumes tokens)..."
  local output="" status=0
  case "$AGENT" in
    claude)
      output="$($cli -p "$prompt" 2>&1)" || status=$?
      ;;
    codex)
      output="$($cli exec "$prompt" 2>&1)" || status=$?
      ;;
    copilot)
      output="$($cli -p "$prompt" --allow-all-tools 2>&1)" || status=$?
      ;;
  esac

  if (( status != 0 )); then
    log_warn "Smoke test could not complete (CLI exit $status). Verify manually."
    return 0
  fi

  if grep -q "SKILL FOUND: $skill_name" <<< "$output"; then
    log_ok "Smoke test passed: agent sees skill '$skill_name'"
  else
    log_warn "Agent did not confirm skill '$skill_name'. A session restart may be required."
  fi
}

#--------------------------------- summary ------------------------------------
post_install_notes() {
  case "$AGENT" in
    claude)
      log_info "Claude Code: start a new session (or /skills) to pick up new skills"
      ;;
    copilot)
      log_info "Copilot CLI: run '/skills reload', then '/skills info <name>' to verify"
      ;;
    codex)
      log_info "Codex: restart the session; verify with the /skills selector"
      ;;
  esac
}

#---------------------------------- main --------------------------------------
log_info "Agent: $AGENT | Environment: $ENVIRONMENT | Destination: $DEST_ROOT"

import_from_source "$SRC_PATH"

if (( ${#INSTALLED_SKILLS[@]} == 0 )); then
  log_ok "Nothing new to install."
  exit 0
fi

echo
log_ok "Imported ${#INSTALLED_SKILLS[@]} skill(s): ${INSTALLED_SKILLS[*]}"
post_install_notes

if (( SMOKE_TEST )); then
  for s in "${INSTALLED_SKILLS[@]}"; do
    smoke_test "$s"
  done
fi