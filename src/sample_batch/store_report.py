"""SALES030 店舗別帳票: 日次売上から、店舗ごとの帳票(CP932・CRLF)を作る。後続の帳票システムへ渡す想定"""
from .common import read_csv


def main(job):
    sales = read_csv(job.result_dir / "SALES020/daily_sales.csv")
    stores = read_csv(job.in_dir / "master/stores.csv")
    job.begin()
    count = 0
    for code, name in stores:
        rows = [row for row in sales if row[0] == code]
        if not rows:
            continue
        lines = ["日次売上報告", f"業務日付 {job.date}", f"店舗 {code} {name}"]
        lines += [",".join(row[1:]) for row in rows]
        lines.append(f"合計,{sum(int(r[2]) for r in rows)},{sum(int(r[3]) for r in rows)}")
        with open(job.work / f"report_{code}.txt", "w", encoding="cp932", newline="\r\n") as f:
            f.writelines(line + "\n" for line in lines)
        count += 1
    job.commit()
    print(f"店舗別帳票 業務日付={job.date} 帳票={count}件")
