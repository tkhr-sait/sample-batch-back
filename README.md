# sample-batch-back

relay-gate を試すためのサンプル業務の、新実装(back)です。Python で書いてあります。旧実装は [sample-batch-fore](https://github.com/tkhr-sait/sample-batch-fore) です。架空の業務で、実データは含みません。

## ジョブ

| JOB_ID | コマンド | 内容 |
|---|---|---|
| SALES010 | `bin/import_orders` | 受注 CSV を検査して取り込む |
| SALES020 | `bin/daily_sales` | 店舗と商品分類ごとに売上を集計する |
| SALES030 | `bin/store_report` | 店舗ごとの帳票を作る(CP932・CRLF) |
| PROBE_* | `bin/probe` | 待ち時間と終了コードを指定できる動作確認用 |

引数は `--in <入力> --out <出力> [--import-dir <取込結果>] 業務日付` です。

検証では、次の 2 つの版を使い分けます。

- `v1.0.0`(コミット `ca4af21`): 円未満の丸めを誤っている版です。クロスチェックで見つかることを試すために残しています。`test/run.sh` もこの版では失敗します
- `v1.1.0`(コミット `d42b073`): 旧実装と同じ結果になる版です

業務処理だけの確認は `test/run.sh` です。

## relay-gate での検証

一般ユーザーで動かします。要るものは rootless の Podman、`psql`、`ssh`、`git` です。sample-batch-fore を隣のディレクトリに置きます。

```sh
export RELAY_GATE_SRC=<relay-gate のリポジトリ>
relay-gate/setup.sh podman    # 環境を作る(~/relay-gate-verify/podman)
relay-gate/verify.sh podman   # 場面を順に動かして確かめる(1〜2 分)
```

`podman` のところは次の 3 つから選びます。3 つを同時に動かせます。管理 DB は、どれも PostgreSQL 17 のコンテナです。

| 形 | 業務処理の動かし方 |
|---|---|
| `host` | サーバーで直接動かす |
| `podman` | 新旧別々のイメージを、実行のたびにコンテナで動かす |
| `ssh` | 新旧別々のサーバー(sshd のコンテナ)へ SSH で入って動かす。`~/.ssh/config` の先頭に読み込みの行を 1 行足す |

イメージは手元で作るだけで、どこにも push しません。

後片付け:

```sh
podman rm -f -v sample-batch-db-host sample-batch-db-podman sample-batch-db-ssh fore-server back-server
rm -rf ~/relay-gate-verify
```

## 検証で分かった注意点

relay-gate は back の終わりを待たないので、SALES010 の back が長引くと、SALES020 の back は取込結果が無いか、前回の取込結果のまま動きます。前者は失敗、後者は業務処理が正しくても「差分あり」になります。

避けるには、後続ジョブの back が fore の結果を入力にするように、`green-job-map.csv` の SALES020 の `fixed_params` に `--import-dir <fore の出力先>` を足します。

## 試作: back をジョブ定義の順に動かす

`relay-gate/ordered-runner.sh` は、`job-order.csv`(`job_id,after`)を見て、前のジョブの back が終わってから次の back を動かす runner です。fore は待たせません。前の back が失敗したか、待つ上限を過ぎたときは、動かさずに終了コード 75 で終えます。

```sh
relay-gate/setup.sh podman && relay-gate/verify-order.sh podman   # host でも動く
```

限界: 待っている間の中止と見回りには対応していません。前のジョブは 1 つだけ書けます。

### 順番の定義を書かない形

`job-order.env` に `ORDER_BY=observed` を書くと、本番の実績から順番を決めます。本番が先に終わっていた実行すべての back を待ち、本番で同時に動いていたものは待ちません。前の back が失敗していても動かし、待った相手と結果を `<role>/predecessors.txt` に残します。`job-order.csv` に書いたジョブは、これまでどおり前の back の失敗で止めます。

```sh
relay-gate/setup.sh podman && relay-gate/verify-observed.sh podman   # host でも動く
```

限界: たまたま前後しただけの無関係なジョブも待ちます。relay-gate を通らないジョブは待てません。
