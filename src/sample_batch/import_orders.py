"""SALES010 受注取込: 受注 CSV を検査し、正しい行と、はじいた行に分ける"""
import re
import sys

from .common import read_csv


def reject_reason(row, seen, stores, products):
    if len(row) != 6:
        return "column count"
    order_id, store, product, quantity, price, discount = row
    if order_id in seen:
        return "duplicate order_id"
    seen.add(order_id)
    if store not in stores:
        return "unknown store"
    if product not in products:
        return "unknown product"
    if not re.fullmatch(r"[1-9][0-9]*", quantity):
        return "invalid quantity"
    if not re.fullmatch(r"[0-9]+", price):
        return "invalid unit price"
    if not re.fullmatch(r"[0-9]|[1-9][0-9]|100", discount):
        return "invalid discount"
    return None


def main(job):
    orders = read_csv(job.in_dir / job.date / "orders.csv")
    stores = {row[0] for row in read_csv(job.in_dir / "master/stores.csv")}
    products = {row[0] for row in read_csv(job.in_dir / "master/products.csv")}
    job.begin()
    accepted, rejected, seen = [], [], set()
    for number, row in enumerate(orders, start=2):
        reason = reject_reason(row, seen, stores, products)
        if reason:
            rejected.append((number, reason))
        else:
            accepted.append(row)
    job.write_csv("orders.csv", sorted(accepted))
    job.write_csv("rejects.csv", rejected)
    job.commit()
    print(f"受注取込 業務日付={job.date} 取込={len(accepted)}件 除外={len(rejected)}件")
    if rejected:
        print(f"WARN rejected={len(rejected)}", file=sys.stderr)
