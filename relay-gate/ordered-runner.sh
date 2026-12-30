#!/usr/bin/env bash
# 試作: 検証側(background)を、ジョブ定義の順に動かす slot runner。GREEN_RUNNER に割り当てる。
# job-order.csv(job_id,after)で前のジョブを引き、同じ引数の直前の実行の検証側が終わるまで待ってから、標準の slot runner に渡す。
#   前が成功: 動かす / 前が失敗・時間切れ: 動かさずに終了コード 75 で終える(古い入力での誤った「差分あり」を防ぐ)
#   前の実行が無い: 動かす(単独で起動した場合)
# foreground と、やり直し(--execution-spec)では待たない。
# 設定は job-order.env の STANDARD_RUNNER(標準の slot runner)と WAIT_LIMIT_SEC(待つ上限)、ORDER_BY(observed で実績からの順番も使う)
# ORDER_BY=observed: 自分の本番が始まる前に本番が終わっていた実行すべての検証側を待つ。前が失敗していても動かし、待った結果を predecessors.txt に残す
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
if [ "$mode" != background ] || [ "$restored" = true ]; then
  exec "$standard" "${args[@]}"
fi

runs="$RELAY_GATE_ARTIFACT_ROOT/facade"
if [ "$(settings ORDER_BY)" = observed ]; then
  production=blue
  [ "$role" = green ] || production=green
  began="$runs/$run_id/$production/started-at.txt"
  oldest="$(date -d '24 hours ago' +%Y%m%dT%H%M%S)"
  # 待つ相手は最初に決める。始まりより新しくない終わりを「先に終わっていた」とする
  pending=()
  for candidate in "$runs"/*/"$production"/exitcode.txt; do
    candidate_run="${candidate#"$runs/"}" && candidate_run="${candidate_run%%/*}"
    [[ "$candidate_run" != "$run_id" && ! "$candidate_run" < "$oldest" ]] || continue
    [ "$candidate" -nt "$began" ] || pending+=("$candidate_run")
  done
  observed_deadline=$((SECONDS + ${limit:-3600}))
  report=""
  for candidate_run in ${pending[@]+"${pending[@]}"}; do
    back="$runs/$candidate_run/$role"
    # 本番の直後は、検証側のディレクトリがまだ無いことがある。少し待っても無ければ、検証側の無い実行とみなす
    grace=$((SECONDS + 5))
    while [ ! -d "$back" ] && [ "$SECONDS" -lt "$grace" ] && [ -z "$(find "$runs/$candidate_run/$production/exitcode.txt" -mmin +1)" ]; do sleep 0.2; done
    [ -d "$back" ] || continue
    state=timeout
    while :; do
      if [ -e "$back/exitcode.txt" ]; then state="exit_code=$(cat "$back/exitcode.txt")" && break; fi
      if [ -e "$back/aborted.txt" ]; then state=aborted && break; fi
      if [ -e "$back/skipped.txt" ]; then state=skipped && break; fi
      [ "$SECONDS" -lt "$observed_deadline" ] || break
      sleep 0.2
    done
    report+="run_id=$candidate_run $state"$'\n'
  done
  mkdir -p "$runs/$run_id/$role"
  printf '%s' "$report" >"$runs/$run_id/$role/predecessors.txt"
fi
[ -n "$after" ] || exec "$standard" "${args[@]}"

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
