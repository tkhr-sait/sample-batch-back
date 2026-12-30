#!/usr/bin/env bash
# fore の取込が、読んだ入力を片づける(入力の置き場に残さない)ときの確認。back は fore の後から読むことがあるので、
# 同じ場所を読ませると入力が無い。back には入力の複製を読ませる。setup.sh で作った環境で動かす
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/checks.sh"
fore_map="$WORK/config/blue-job-map.csv" back_map="$WORK/config/green-job-map.csv"
input="$WORK/data/in/$DATE/orders.csv"
use_back v1.1.0
use_flags foreground background background
# 入力の複製(本番では、入力を置く側が 2 か所に置く)
rm -rf "$WORK/data/in-copy" "$WORK/data/done"
cp -r "$WORK/data/in" "$WORK/data/in-copy"
# 取込のジョブを写して、入力を片づける取込(SALES010_MOVE)を足す
sed -i /^SALES010_MOVE,/d "$fore_map" "$back_map"
line="$(sed -n "/^SALES010,/{s/^SALES010,/SALES010_MOVE,/;s|]\"|,\"\"--done-dir\"\",\"\"$WORK/data/done\"\"]\"|;p}" "$fore_map")" && echo "$line" >>"$fore_map"
line="$(sed -n '/^SALES010,/{s/^SALES010,/SALES010_MOVE,/;p}' "$back_map")" && echo "$line" >>"$back_map"
# 前の back が遅いだけのジョブ(入力は読まない)
sed -i /^PROBE_HOLD,/d "$fore_map" "$back_map"
line="$(sed -n '/^PROBE_OK,/{s/^PROBE_OK,/PROBE_HOLD,/;p}' "$fore_map")" && echo "$line" >>"$fore_map"
line="$(sed -n '/^PROBE_OK,/{s/^PROBE_OK,/PROBE_HOLD,/;s/"\[\]"/"[""--sleep"",""5""]"/;p}' "$back_map")" && echo "$line" >>"$back_map"
put_input() { rm -rf "$WORK/data/done"; cp "$WORK/data/in-copy/$DATE/orders.csv" "$input"; }

echo "## 1. back も同じ場所を読む(前の back を待つ間に、fore が入力を片づける)"
job PROBE_HOLD x
job SALES010_MOVE "$DATE"; moved="$run"
ok "本番の取込は成功し、入力を片づけた" '[ "$status" = 0 ] && [ ! -e "$input" ] && [ -e "$WORK/data/done/$DATE/orders.csv" ]'
wait_file "$moved" exitcode.txt
ok "back は入力が無く、失敗する(終了コード 1)" '[ "$(file "$moved" exitcode.txt)" = 1 ] && grep -q "input file not found" "$(back "$moved")/stderr.log"'
patrol="$("$INSTALL/ops/bin/hang-detector.sh" 2>&1)"
ok "見回りが back の失敗を知らせる" '[[ "$patrol" == *"kind=background-exec-error run_id=$moved"* ]]'

echo "## 2. back は入力の複製を読む"
put_input
sed -i "/^SALES010_MOVE,/s|$WORK/data/in\"|$WORK/data/in-copy\"|" "$back_map"
job PROBE_HOLD x
job SALES010_MOVE "$DATE"; moved="$run"
ok "本番の取込は成功し、入力を片づけた" '[ "$status" = 0 ] && [ ! -e "$input" ]'
wait_file "$moved" exitcode.txt
ok "back も成功する" '[ "$(file "$moved" exitcode.txt)" = 0 ]'
result="$(compare "$moved")"
ok "速報比較が一致" '[[ "$result" == *"match: $DATE/SALES010"* ]]'
again="$(rerun "$moved")"; wait_file "$again" exitcode.txt
ok "入力が片づいた後でも、back だけをやり直せる" '[ "$(file "$again" exitcode.txt)" = 0 ]'

# 後の確認のために、入力とジョブマップを戻す
put_input
sed -i -e /^SALES010_MOVE,/d -e /^PROBE_HOLD,/d "$fore_map" "$back_map"
echo "$MODE failed=$failed"
exit "$failed"
