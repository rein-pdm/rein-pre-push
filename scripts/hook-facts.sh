#!/usr/bin/env bash
# Print JSON evidence for the pre-push gates. The model judges it.
# Usage: scripts/hook-facts.sh <repo-path> [--measure]
# --measure runs the hook once in a temporary clone of the default branch.
# It never pushes. Any error goes into the JSON as "error", with exit code 1.
# PRE_PUSH_HOOK_LIMIT: seconds before the measured hook run is killed.
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true

# Lines that are shell plumbing, not checks. Best effort.
SHELL_NOISE='^[[:space:]]*(#|$|printf|echo|export|set |if[ ]|then|else|elif|fi([[:space:]]|$)|do$|done|for |while |case |esac|\{|\}|exit|return|cd |[A-Za-z_][A-Za-z0-9_]*=)'
# Hints for the facts. Matched against the hook text.
PARALLEL_RE='(^|[^&])&[[:space:]]*$|^[[:space:]]*wait([[:space:]]|$)|xargs -P|concurrently|run-p([[:space:]]|$)|npm-run-all|parallel:[[:space:]]*true'
BUDGET_RE='(^|[^0-9])600([^0-9]|$)|10 ?min'
CLOCK_RE='date \+%s|SECONDS|EPOCHREALTIME'
SCOPE_RE='git diff|--name-only|--changed|--related|\.\.\.HEAD'
STEP_TIME_RE='[0-9]+(\.[0-9]+)? ?(ms|s|sec|seconds)([^a-zA-Z]|$)'

# Print the path of the lefthook config, or nothing.
lefthook_file() {
  local f
  for f in lefthook.yml lefthook.yaml .lefthook.yml .lefthook.yaml; do
    if [ -f "$f" ]; then echo "$f"; return 0; fi
  done
  return 0
}

# Print the hook system the repo uses, or none.
detect_system() {
  if [ -f .husky/pre-push ]; then
    echo husky
  elif [ -n "$(lefthook_file)" ]; then
    echo lefthook
  elif [ -f .githooks/pre-push ]; then
    echo githooks
  elif jq -e '."simple-git-hooks"' package.json >/dev/null 2>&1; then
    echo simple-git-hooks
  else
    echo none
  fi
}

# Print the file that defines the hook for a system, or nothing.
hook_file() {
  case "$1" in
    husky) echo .husky/pre-push ;;
    githooks) echo .githooks/pre-push ;;
    lefthook) lefthook_file ;;
    simple-git-hooks) echo package.json ;;
    *) true ;;
  esac
}

# Print the text that defines the hook.
hook_text() {
  local file
  file="$(hook_file "$1")"
  case "$1" in
    simple-git-hooks)
      jq -r '.["simple-git-hooks"]["pre-push"] // empty' package.json ;;
    *) if [ -n "$file" ] && [ -f "$file" ]; then cat "$file"; fi ;;
  esac
}

# Read hook text on stdin. Print one step per line, best effort.
hook_steps() {
  case "$1" in
    lefthook) sed -nE 's/^[[:space:]]*run:[[:space:]]*//p' ;;
    simple-git-hooks) cat ;;
    # Drop a printf prefix, so a piped check such as xargs still counts.
    *) sed -E 's/^[[:space:]]*printf .*\| *//' | grep -vE "$SHELL_NOISE" \
      || true ;;
  esac
}

# Print the steps as a JSON array.
steps_json() {
  { hook_text "$1" | hook_steps "$1" || true; } \
    | jq -R 'select(. != "")' | jq -sc .
}

# Print true or false: does the text match the extended regex?
flag() {
  if grep -qE -- "$2" <<<"$1"; then echo true; else echo false; fi
}

# Print the default branch name of a repo.
default_branch() {
  local ref
  ref="$(git -C "$1" symbolic-ref --quiet --short refs/remotes/origin/HEAD \
    || true)"
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
  else
    git -C "$1" rev-parse --abbrev-ref HEAD
  fi
}

# Install the repo's dependencies in a clone, when a lockfile is present.
install_deps() {
  if [ -f "$1/pnpm-lock.yaml" ]; then
    (cd "$1" && pnpm install --frozen-lockfile)
  elif [ -f "$1/yarn.lock" ]; then
    (cd "$1" && yarn install --frozen-lockfile)
  elif [ -f "$1/package-lock.json" ]; then
    (cd "$1" && npm ci)
  fi
}

# Run the hook of a system in the current folder, as a pre-push run does.
run_hook() {
  case "$1" in
    husky) sh .husky/pre-push origin "$2" </dev/null ;;
    githooks) sh .githooks/pre-push origin "$2" </dev/null ;;
    lefthook) lefthook run pre-push ;;
    simple-git-hooks) sh .git/hooks/pre-push origin "$2" </dev/null ;;
  esac
}

# Kill a process and its children, recursively. A hook may start a child in
# its own group (setpgrp), which a group kill alone would miss.
kill_tree() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
  kill -KILL "$1" 2>/dev/null || true
}

# Run a command in its own process group and kill the group after a limit.
# macOS has no timeout(1). A killed run exits 137.
run_limited() {
  local limit="$1" pid watch code=0
  shift
  set -m
  "$@" &
  pid=$!
  (sleep "$limit" && kill_tree "$pid"; kill -KILL -- "-$pid") >/dev/null 2>&1 &
  watch=$!
  trap 'kill_tree "$pid"; kill -KILL -- "-$pid" "-$watch" 2>/dev/null; exit 130' INT TERM HUP
  set +m
  wait "$pid" || code=$?
  trap - INT TERM HUP
  kill -KILL -- "-$watch" 2>/dev/null || true
  return "$code"
}

# Print the lines of a log that look like step times, as a JSON array.
timing_lines() {
  { grep -E -- "$STEP_TIME_RE" "$1" || true; } | head -n 40 \
    | jq -R . | jq -sc .
}

# Print the last 20 lines of a log as a JSON string.
log_tail() {
  tail -n 20 "$1" | jq -Rs .
}

# Time one run of the hook in a clean clone of the default branch.
time_hook() {
  local repo="$1" system="$2" tmp branch start end code=0 iexit=0
  if ! [[ "${PRE_PUSH_HOOK_LIMIT:-1800}" =~ ^[0-9]+$ ]]; then
    echo "PRE_PUSH_HOOK_LIMIT must be a whole number of seconds, got: $PRE_PUSH_HOOK_LIMIT" >&2
    return 1
  fi
  if [ "$system" = none ]; then
    jq -n '{error: "no pre-push hook found"}'
    return 0
  fi
  tmp="$(mktemp -d)"
  trap "rm -rf '$tmp'" EXIT
  branch="$(default_branch "$repo")"
  git clone --quiet --local --branch "$branch" "$repo" "$tmp/clone" \
    || { echo "clone of $branch failed" >&2; return 1; }
  git -C "$tmp/clone" submodule update --init >"$tmp/sub.log" 2>&1 \
    || { echo "submodule update failed:" >&2; cat "$tmp/sub.log" >&2; return 1; }
  install_deps "$tmp/clone" >"$tmp/install.log" 2>&1 || iexit=$?
  start="$(date +%s)"
  cd "$tmp/clone" || return 1
  run_limited "${PRE_PUSH_HOOK_LIMIT:-1800}" run_hook "$system" "$repo" \
    >"$tmp/hook.log" 2>&1 || code=$?
  cd "$repo" || return 1
  end="$(date +%s)"
  jq -n --arg branch "$branch" --argjson total "$((end - start))" \
    --argjson code "$code" --argjson iexit "$iexit" \
    --argjson lines "$(timing_lines "$tmp/hook.log")" \
    --argjson tail "$(log_tail "$tmp/hook.log")" \
    '{branch: $branch, total_seconds: $total, hook_exit_code: $code,
      install_exit_code: $iexit, timing_lines: $lines, log_tail: $tail}'
}

# Print the evidence object for one repo.
build() {
  local repo mode="${2:-}" system text parallel timing scoped measure=null
  # errexit is off in this call (it runs in an if), so check each step.
  repo="$(cd "$1" 2>/dev/null && pwd)" \
    || { echo "not a directory: $1" >&2; return 1; }
  git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || { echo "not a git repo: $repo" >&2; return 1; }
  if [ -n "$mode" ] && [ "$mode" != --measure ]; then
    echo "unknown option: $mode" >&2
    return 1
  fi
  cd "$repo" || return 1
  system="$(detect_system)"
  text="$(hook_text "$system" || true)"
  parallel="$(flag "$text" "$PARALLEL_RE")"
  scoped="$(flag "$text" "$SCOPE_RE")"
  timing=false
  if grep -qE -- "$BUDGET_RE" <<<"$text" \
    && grep -qE -- "$CLOCK_RE" <<<"$text"; then timing=true; fi
  if [ "$mode" = --measure ]; then
    measure="$(time_hook "$repo" "$system")" || return 1
  fi
  jq -n --arg repo "$repo" --arg system "$system" \
    --arg files "$(hook_file "$system")" \
    --argjson steps "$(steps_json "$system")" \
    --argjson parallel "$parallel" --argjson timing "$timing" \
    --argjson scoped "$scoped" --argjson measure "$measure" \
    '{repo: $repo, hook_system: $system,
      hook_files: ($files | split("\n") | map(select(. != ""))),
      steps: $steps, parallel_hint: $parallel,
      timing_guard_hint: $timing, changed_files_hint: $scoped,
      measure: $measure, error: null}'
}

main() {
  local err json
  if [ $# -lt 1 ]; then
    jq -n '{error: "usage: hook-facts.sh <repo-path> [--measure]"}'
    return 1
  fi
  err="$(mktemp)"
  local code=0
  if json="$(build "$@" 2>"$err")"; then
    echo "$json"
  else
    jq -n --arg e "$(cat "$err")" \
      '{error: (if $e == "" then "hook-facts failed" else $e end)}'
    code=1
  fi
  rm -f "$err"
  return "$code"
}

main "$@"
