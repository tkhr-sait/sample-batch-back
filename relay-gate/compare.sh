#!/usr/bin/env bash
# 比較ツール(relay-gate の速報・確報から起動される)。成果物のディレクトリを新旧で突き合わせる
#   速報: compare.sh --job JOB_ID 業務日付     確報: compare.sh --full
# 終了コード: 0 一致 / 3 差分あり / 6 比較できない。比較元は COMPARE_DATA_DIR の fore/ と back/
set -uo pipefail
data="${COMPARE_DATA_DIR:?}"
if [ "${1:-}" = --full ]; then
  target=.
elif [ "${1:-}" = --job ] && [ $# -ge 2 ]; then
  # 動作確認用のジョブは業務データを出さない
  [[ "$2" != PROBE* ]] || { echo "skip: $2 has no output"; exit 0; }
  [ $# -ge 3 ] || { echo "error: business date is missing" >&2; exit 6; }
  target="$3/${2%_SLOW}"
else
  echo "error: usage: compare.sh --job JOB_ID DATE | --full" >&2
  exit 6
fi
for side in fore back; do
  [ -d "$data/$side/$target" ] || { echo "error: output not found: $side/$target" >&2; exit 6; }
done
# 書きかけの出力(.tmp)は比べない
result="$(cd "$data" && LC_ALL=C diff -r -u -x '*.tmp' "fore/$target" "back/$target")"
case $? in
  0) echo "match: $target" ;;
  1)
    # 帳票は CP932 なので、UTF-8 に直して出す
    while IFS= read -r line; do
      if ! printf '%s\n' "$line" | iconv -f UTF-8 -t UTF-8 2>/dev/null; then
        printf '%s\n' "$line" | iconv -c -f CP932 -t UTF-8
      fi
    done <<<"$result"
    exit 3
    ;;
  *) exit 6 ;;
esac
