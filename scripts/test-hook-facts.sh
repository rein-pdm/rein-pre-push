#!/usr/bin/env bash
# Check the failure paths of hook-facts.sh. Usage: scripts/test-hook-facts.sh
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/hook-facts.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
out=""

fail() { echo "FAIL: $1" >&2; echo "$out" >&2; exit 1; }
repo() {
  git init -q -b main "$1"
  mkdir "$1/.githooks"
  echo "$2" >"$1/.githooks/pre-push"
  git -C "$1" add -A
}
commit() { git -C "$1" -c user.name=t -c user.email=t@t commit -qm t; }

code=0; out="$("$script" "$tmp/missing")" || code=$?
[ "$code" = 1 ] || fail "error must exit 1, got $code"

repo "$tmp/fast" "echo hi"; commit "$tmp/fast"
out="$("$script" "$tmp/fast" --measure)"
[ "$(jq .measure.hook_exit_code <<<"$out")" = 0 ] || fail "want exit 0"

repo "$tmp/slow" "sleep 30"; commit "$tmp/slow"
start=$SECONDS
out="$(PRE_PUSH_HOOK_LIMIT=1 "$script" "$tmp/slow" --measure)"
[ $((SECONDS - start)) -lt 15 ] || fail "hook was not killed"
[ "$(jq .measure.hook_exit_code <<<"$out")" = 137 ] || fail "want exit 137"

repo "$tmp/sub" "true"
printf '[submodule "x"]\n\tpath = x\n\turl = %s\n' "$tmp/nowhere" \
  >"$tmp/sub/.gitmodules"
git -C "$tmp/sub" add .gitmodules
git -C "$tmp/sub" update-index --add --cacheinfo \
  160000,1111111111111111111111111111111111111111,x
commit "$tmp/sub"
code=0; out="$("$script" "$tmp/sub" --measure)" || code=$?
[ "$code" = 1 ] || fail "submodule failure must exit 1, got $code"
grep -q "submodule update failed" <<<"$out" || fail "no sub.log in error"

repo "$tmp/limit" "true"; commit "$tmp/limit"
code=0; out="$(PRE_PUSH_HOOK_LIMIT=abc "$script" "$tmp/limit" --measure 2>&1)" || code=$?
[ "$code" = 1 ] || fail "non-digit limit must exit 1, got $code"
grep -q "PRE_PUSH_HOOK_LIMIT" <<<"$out" || fail "no limit error message"

# A TERM to the run must not leave the hook's sleep behind.
n=$((100000 + RANDOM))
repo "$tmp/orphan" "perl -e 'setpgrp; exec @ARGV' sleep $n"; commit "$tmp/orphan"
perl -e 'setpgrp; exec @ARGV' "$script" "$tmp/orphan" --measure \
  >"$tmp/orphan.out" 2>&1 &
spid=$!
for _ in $(seq 300); do pgrep -qf "^sleep $n\$" && break; sleep 0.1; done
pgrep -qf "^sleep $n\$" || fail "hook sleep never started"
kill -TERM -- "-$spid"
wait "$spid" 2>/dev/null || true
sleep 1
if pgrep -qf "^sleep $n\$"; then
  pkill -KILL -f "^sleep $n\$" || true
  fail "hook sleep $n survived TERM"
fi

# A timeout must also kill a hook child that made its own process group.
n=$((100000 + RANDOM))
repo "$tmp/tgroup" "perl -e 'setpgrp; exec @ARGV' sleep $n"; commit "$tmp/tgroup"
out="$(PRE_PUSH_HOOK_LIMIT=1 "$script" "$tmp/tgroup" --measure)"
sleep 1
if pgrep -qf "^sleep $n\$"; then
  pkill -KILL -f "^sleep $n\$" || true
  fail "timeout left hook sleep $n running"
fi
[ "$(jq .measure.hook_exit_code <<<"$out")" = 137 ] || fail "timeout want exit 137"

echo ok
