#!/usr/bin/env bash
# 確認スクリプトが共有する補助(lib.sh の後に読み込む)
failed=0
ok() { if eval "$2"; then echo "OK  $1"; else echo "NG  $1"; failed=1; fi; }
latest() { ls "$WORK/var/facade" | grep -- "-$1-" | sort | tail -n 1; }
# 業務ジョブを動かす。結果は status / elapsed / run(この起動でできた実行)
job() {
  local s=$SECONDS before
  before="$(ls "$WORK/var/facade" 2>/dev/null)"
  "$INSTALL/facade/bin/relay-gate.sh" "$@" >/dev/null 2>&1
  status=$?
  elapsed=$((SECONDS - s))
  run="$(comm -13 <(echo "$before") <(ls "$WORK/var/facade") | grep -- "-$1-" | tail -n 1)"
}
side=green
back() { echo "$WORK/var/facade/$1/$side"; }
file() { cat "$(back "$1")/$2" 2>/dev/null; }
wait_file() { local i; for i in {1..300}; do [ ! -e "$(back "$1")/$2" ] || return 0; sleep 0.2; done; return 1; }
compare() {
  local i
  sleep 1
  for i in {1..20}; do "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-worker.sh" --once >/dev/null 2>&1; done
  "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-result.sh" --run-id "$1" --show-output 2>&1
}
rerun() { "$INSTALL/ops/bin/background-rerun.sh" --source-run-id "$1" --role green 2>/dev/null | sed -n 's/^run_id=//p'; }
