"""SALES020 日次売上集計: 店舗と商品分類ごとに、数量と値引後の金額を集計する"""
from collections import defaultdict

from .common import read_csv


def net_amount(quantity, price, discount):
    """値引後の金額。明細ごとに円未満を四捨五入する"""
    return (quantity * price * (100 - discount) + 50) // 100


def main(job):
    orders = read_csv(job.import_dir / "SALES010/orders.csv", header=False)
    category = {row[0]: row[2] for row in read_csv(job.in_dir / "master/products.csv")}
    job.begin()
    totals = defaultdict(lambda: [0, 0])
    for _, store, product, quantity, price, discount in orders:
        total = totals[store, category[product]]
        total[0] += int(quantity)
        total[1] += net_amount(int(quantity), int(price), int(discount))
    rows = sorted((*key, *total) for key, total in totals.items())
    job.write_csv("daily_sales.csv", [("store_code", "category", "quantity", "amount"), *rows])
    job.commit()
    print(f"日次売上集計 業務日付={job.date} 売上合計={sum(row[3] for row in rows)}円")
