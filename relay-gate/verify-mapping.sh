#!/usr/bin/env bash
# fore と back でジョブの流れや粒度が違うときの確認。ジョブスケジューラは fore のジョブ(SALES010 → SALES020 → SALES030)を
# 起動するので、back の側はジョブマップの対応付けで合わせる。setup.sh で作った環境で動かす
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/checks.sh"
map="$WORK/config/green-job-map.csv"
back_dir="$WORK/impl/back/bin"
[ "$MODE" != podman ] || back_dir=/opt/sample-batch/back/bin
# 対応付け用のスクリプトは、どの形でも実行先から見える data/ の下に置く(比較の対象の外)
dir="$WORK/data/mapping"
mkdir -p "$dir"
cp "$map" "$WORK/green-job-map.orig"
use_back v1.1.0
use_flags foreground background background

# 引数: 名前 本文
script() { printf '#!/bin/sh\n%s\n' "$2" >"$dir/$1" && chmod 755 "$dir/$1"; }
# back のジョブの実行先を差し替える
# 引数: JOB_ID 元のスクリプト名 差し替え先
remap() { sed -i "/^$1,/s|$back_dir/$2|$dir/$3|" "$map"; }
reset() { cp "$WORK/green-job-map.orig" "$map"; rm -rf "$WORK/data/fore/$DATE" "$WORK/data/back/$DATE"; }

# 3 本を順に動かし、速報と確報が一致するかを確かめる
all_match() {
  local id index=0 result worker
  runs=()
  for id in SALES010 SALES020 SALES030; do
    job "$id" "$DATE"
    runs+=("$run")
    ok "$id: 本番の終了コード 0" '[ "$status" = 0 ]'
  done
  wait_file "${runs[2]}" exitcode.txt
  for id in SALES010 SALES020 SALES030; do
    result="$(compare "${runs[index]}")"
    ok "$id: 速報比較が一致" '[[ "$result" == *"match: $DATE/$id"* ]]'
    index=$((index + 1))
  done
  while sleep 1; do "$INSTALL/final-crosscheck/bin/final-crosscheck-worker.sh" --once; done >/dev/null 2>&1 &
  worker=$!
  result="$("$INSTALL/final-crosscheck/bin/final-crosscheck-runner.sh" 2>&1)"
  status=$?
  kill "$worker" && wait "$worker" 2>/dev/null
  ok "確報比較が一致" '[ "$status" = 0 ]'
}

echo "## 1. back では取込と集計が 1 つの処理(SALES010 に両方を割り当て、SALES020 は何もしない)"
reset
script merged.sh "\"$back_dir/import_orders\" \"\$@\" && exec \"$back_dir/daily_sales\" \"\$@\""
script noop.sh 'exit 0'
remap SALES010 import_orders merged.sh
remap SALES020 daily_sales noop.sh
all_match

echo "## 2. back では集計の前に追加の処理が要る(SALES020 に、追加の処理と集計を続けて割り当てる)"
reset
script with_extra.sh "date >\"$dir/prepared\" && exec \"$back_dir/daily_sales\" \"\$@\""
remap SALES020 daily_sales with_extra.sh
all_match
ok "追加の処理が動いた" '[ -s "$dir/prepared" ]'

echo "## 3. back に対応する処理が無いジョブを、ジョブマップに書かない"
reset
sed -i '/^SALES020,/d' "$map"
job SALES010 "$DATE"
job SALES020 "$DATE"
ok "本番の終了コード 0" '[ "$status" = 0 ]'
wait_file "$run" exitcode.txt
ok "back は設定エラー(終了コード 2)で終わる" '[ "$(file "$run" exitcode.txt)" = 2 ]'
patrol="$("$INSTALL/ops/bin/hang-detector.sh" 2>&1)"
ok "見回りが毎回、異常として知らせる(書かないのは勧めない)" '[[ "$patrol" == *"$run"* ]]'
result="$(compare "$run")"
ok "速報比較は行われない" '[[ "$result" == *"request not found"* ]]'

reset
echo "$MODE failed=$failed"
exit "$failed"
