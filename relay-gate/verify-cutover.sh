#!/usr/bin/env bash
# 切り替えの通し確認。feature-flag.env だけを書き換えて、fore 単独 → 並行稼働 → back を本番 → back 単独 → 切り戻し と進める。
# setup.sh で作った環境で動かす
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/checks.sh"
jobs=(SALES010 SALES020 SALES030)
others() { find "$WORK/config" "$INSTALL/facade/bin/relay-gate.env" -type f ! -name feature-flag.env -exec cat {} + | cksum; }
before="$(others)"

# 3 本のジョブを順に動かし、本番の結果を確かめる
# 引数: 本番の出力先(fore | back)
production() {
  local id out="$1"
  rm -rf "$WORK/data/fore/$DATE" "$WORK/data/back/$DATE"
  runs=()
  for id in "${jobs[@]}"; do
    job "$id" "$DATE"
    runs+=("$run")
    ok "$id: 本番の終了コード 0" '[ "$status" = 0 ]'
  done
  ok "本番($1)の出力が期待値と同じ" 'diff -r "$BACK_REPO/test/expected" "$WORK/data/$out/$DATE" >/dev/null'
  probe="$("$INSTALL/facade/bin/relay-gate.sh" PROBE_OK 2>/dev/null)"
  ok "本番として動くのは $1" '[[ "$probe" == "$out probe start"* ]]'
}

# 検証側の終わりを待ち、速報と確報の一致を確かめる
verification() {
  local index result worker
  wait_file "${runs[2]}" exitcode.txt
  for index in 0 1 2; do
    result="$(compare "${runs[index]}")"
    ok "${jobs[index]}: 速報比較が一致" '[[ "$result" == *"match: $DATE/${jobs[index]}"* ]]'
  done
  while sleep 1; do "$INSTALL/final-crosscheck/bin/final-crosscheck-worker.sh" --once; done >/dev/null 2>&1 &
  worker=$!
  result="$("$INSTALL/final-crosscheck/bin/final-crosscheck-runner.sh" 2>&1)"
  status=$?
  kill "$worker" && wait "$worker" 2>/dev/null
  ok "確報比較が一致で終了コード 0" '[ "$status" = 0 ] && [[ "$result" == *"match: ." ]]'
}

# 引数: 起動しないはずの slot(blue | green)
not_started() { local slot="$1"; ok "$slot は起動しない" '[ ! -e "$WORK/var/facade/${runs[2]}/$slot/started-at.txt" ]'; }

echo "## 1. fore 単独(relay-gate を入れた直後)"
use_flags foreground off off
production fore
not_started green

echo "## 2. 並行稼働(fore が本番、back が検証)"
use_flags foreground background background
side=green
production fore
verification

echo "## 3. 切り替え(back が本番、fore が検証)"
use_flags background foreground background
side=blue
production back
verification

echo "## 4. back 単独(fore を外す)"
use_flags off foreground off
production back
not_started blue

echo "## 5. 切り戻し(並行稼働へ戻す)"
use_flags foreground background background
side=green
production fore
verification

ok "書き換えたのは feature-flag.env だけ" '[ "$(others)" = "$before" ]'
echo "$MODE failed=$failed"
exit "$failed"
