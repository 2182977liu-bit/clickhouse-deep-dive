"""批量写入示例：100 万行，10 万行一批。

对比三种写法：
1. insert 列式批量（推荐）
2. 逐行 insert（反面教材，仅演示 1000 行，别跑百万）
3. INSERT SELECT 服务端生成（最快，数据在服务器侧造）

运行前提：docker compose up -d
    pip install -r python/requirements.txt
    python python/batch_insert.py
"""

import time

import clickhouse_connect

CH = dict(host="localhost", port=8123, username="lab", password="lab123", database="lab")
ROWS = 1_000_000
BATCH = 100_000


def setup(client):
    client.command("DROP TABLE IF EXISTS bench_write")
    client.command(
        """
        CREATE TABLE bench_write
        (
            ts DateTime CODEC(DoubleDelta, ZSTD(1)),
            uid UInt64,
            event LowCardinality(String),
            value Float64 CODEC(Gorilla, ZSTD(1))
        )
        ENGINE = MergeTree ORDER BY (uid, ts)
        """
    )


def batch_insert(client):
    """列式批量：把每批数据组织成"列的列表"，走 Native 协议，开销最小。"""
    t0 = time.perf_counter()
    base = 1_764_460_800  # 2025-11-30 00:00:00 UTC 附近，仅示意
    events = ["view", "cart", "order", "pay"]
    for start in range(0, ROWS, BATCH):
        n = min(BATCH, ROWS - start)
        cols = [
            [base + start + i for i in range(n)],          # ts（int 时间戳可直接写）
            [(start + i) % 50_000 for i in range(n)],      # uid
            [events[(start + i) % 4] for i in range(n)],   # event
            [((start + i) % 1000) / 10 for i in range(n)], # value
        ]
        client.insert(
            "bench_write",
            cols,
            column_names=["ts", "uid", "event", "value"],
            column_oriented=True,   # 关键：按列传，免去行转列
        )
    dt = time.perf_counter() - t0
    print(f"批量写入 {ROWS:,} 行 / {BATCH:,} 每批: {dt:.2f}s, {ROWS/dt:,.0f} 行/秒")


def server_side_insert(client):
    """INSERT SELECT：数据不出服务器，网络零传输。"""
    client.command("TRUNCATE TABLE bench_write")
    t0 = time.perf_counter()
    client.command(
        f"""
        INSERT INTO bench_write
        SELECT
            toDateTime('2026-11-30 00:00:00') + number,
            number % 50000,
            ['view','cart','order','pay'][1 + number % 4],
            (number % 1000) / 10
        FROM numbers({ROWS})
        """
    )
    dt = time.perf_counter() - t0
    print(f"INSERT SELECT {ROWS:,} 行: {dt:.2f}s, {ROWS/dt:,.0f} 行/秒")


def show_storage(client):
    rows = client.query(
        """
        SELECT column,
               formatReadableSize(sum(column_data_compressed_bytes)) AS compressed
        FROM system.parts_columns
        WHERE database = 'lab' AND table = 'bench_write' AND active
        GROUP BY column ORDER BY sum(column_data_compressed_bytes) DESC
        """
    ).result_rows
    print("各列压缩后大小：")
    for col, size in rows:
        print(f"  {col:8s} {size}")


def main():
    client = clickhouse_connect.get_client(**CH)
    print("server:", client.server_version())
    setup(client)
    batch_insert(client)
    show_storage(client)
    server_side_insert(client)
    client.command("DROP TABLE bench_write")


if __name__ == "__main__":
    main()
