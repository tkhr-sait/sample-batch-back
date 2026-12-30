#!/usr/bin/env bash
# 試作: 検証側(background)を、ジョブ定義の順に動かす slot runner。GREEN_RUNNER に割り当てる。
# job-order.csv(job_id,after)で前のジョブを引き、同じ引数の直前の実行の検証側が終わるまで待ってから、標準の slot runner に渡す。
#   前が成功: 動かす / 前が失敗・時間切れ: 動かさずに終了コード 75 で終える(古い入力での誤った「差分あり」を防ぐ)
#   前の実行が無い: 動かす(単独で起動した場合)
# foreground と、やり直し(--execution-spec)では待たない。
# 設定は job-order.env の STANDARD_RUNNER(標準の slot runner)と WAIT_LIMIT_SEC(待つ上限)
set -uo pipefail
config="$RELAY_GATE_CONFIG_DIR"
settings() { sed -n "s/^$1=//p" "$config/job-order.env" 2>/dev/null; }
standard="$(settings STANDARD_RUNNER)"
limit="$(settings WAIT_LIMIT_SEC)"
run_id="" job_id="" role="" mode="" restored=false
args=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --) shift && break ;;
    --run-id) run_id="$2" && shift 2 ;;
    --job-id) job_id="$2" && shift 2 ;;
    --role) role="$2" && shift 2 ;;
    --mode) mode="$2" && shift 2 ;;
    --execution-spec) restored=true && shift 2 ;;
    *) break ;;
  esac
done
after="$(awk -F, -v job="$job_id" 'NR > 1 && $1 == job { print $2 }' "$config/job-order.csv" 2>/dev/null)"
if [ "$mode" != background ] || [ "$restored" = true ] || [ -z "$after" ]; then
  exec "$standard" "${args[@]}"
fi

runs="$RELAY_GATE_ARTIFACT_ROOT/facade"
params=""
for value in "$@"; do params+="${params:+, }\"$value\""; done
# 直前の実行: 前のジョブで、引数が同じで、自分より後に始まっていない、いちばん新しい run
previous=""
while IFS= read -r candidate; do
  [[ ! "${candidate%%-*}" > "${run_id%%-*}" ]] || continue
  if grep -qF "\"params\": [$params]" "$runs/$candidate/execution-spec.json" 2>/dev/null; then
    previous="$candidate"
    break
  fi
done < <(cd "$runs" && ls -d *-"$after"-???????? 2>/dev/null | sort -r)
[ -n "$previous" ] || exec "$standard" "${args[@]}"

result="$runs/$previous/$role"
deadline=$((SECONDS + ${limit:-3600}))
reason=""
until [ -e "$result/exitcode.txt" ] || [ -e "$result/aborted.txt" ]; do
  if [ "$SECONDS" -ge "$deadline" ]; then
    reason="timeout"
    break
  fi
  sleep 0.5
done
if [ -z "$reason" ]; then
  code="$(cat "$result/exitcode.txt" 2>/dev/null || echo aborted)"
  [ "$code" != 0 ] || exec "$standard" "${args[@]}"
  reason="exit_code=$code"
fi

# 動かさずに終える。後でやり直せるように、実行先は標準の runner と同じ形で保存しておく
home="$(dirname "$(dirname "$standard")")"
source "$home/lib/runner-resolve.sh"
source "$home/lib/runner-spec.sh"
resolve_execution_target ordered-runner.sh "$run_id" "$job_id" "$role" "$@" || exit "$RUNNER_RESOLVE_EXIT_CODE"
finalize_execution_spec ordered-runner.sh "$run_id" "$job_id" "$role" "$mode" "$@" || exit "$RUNNER_SPEC_EXIT_CODE"
own="$runs/$run_id/$role"
mkdir -p "$own"
: >"$own/stdout.log"
echo "error: skipped because the previous job is not completed job_id=$after run_id=$previous $reason" >"$own/stderr.log"
echo 75 >"$own/exitcode.txt.tmp" && mv "$own/exitcode.txt.tmp" "$own/exitcode.txt"
"$RAPID_CROSSCHECK_RUNNER" "$role-completed" --run-id "$run_id" --job-id "$job_id" --exit-code 75 >/dev/null 2>&1
exit 75
