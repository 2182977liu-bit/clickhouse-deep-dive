"""基准测试：排序键 / LowCardinality / Codec 对查询与存储的影响。

方法论（docs/12 第 7 节）：
- 每组查询跑 ROUNDS 次取中位数
- 从 system.query_log 读 read_rows / memory，确认裁剪一致
- 数据完全相同，每次只变一个因素

    python python/benchmark.py
"""

import statistics
import time

import clickhouse_connect

CH = dict(host="localhost", port=8123, username="lab", password="lab123", database="lab")
ROWS = 2_000_000
ROUNDS = 3

DDL = {
    # 排序键按时间（点查 uid 不友好）
    "bench_time": """
        CREATE TABLE {t} (ts DateTime, uid UInt64, device String, dur UInt32)
        ENGINE = MergeTree ORDER BY ts
    """,
    # 排序键按用户（点查 uid 友好）
    "bench_user": """
        CREATE TABLE {t} (ts DateTime, uid UInt64, device String, dur UInt32)
        ENGINE = MergeTree ORDER BY (uid, ts)
    """,
    # 用户排序 + LowCardinality + 时序 Codec
    "bench_opt": """
        CREATE TABLE {t}
        (
            ts DateTime CODEC(DoubleDelta, ZSTD(1)),
            uid UInt64,
            device LowCardinality(String),
            dur UInt32 CODEC(T64, ZSTD(1))
        )
        ENGINE = MergeTree ORDER BY (uid, ts)
    """,
}

QUERIES = {
    "点查 uid":   "SELECT count(), avg(dur) FROM {t} WHERE uid = 123456",
    "时间范围":   "SELECT count() FROM {t} WHERE ts >= '2026-11-15 00:00:00' AND ts < '2026-11-16 00:00:00'",
    "设备聚合":   "SELECT device, count() FROM {t} GROUP BY device ORDER BY count() DESC LIMIT 5",
}


def timed_query(client, sql):
    times = []
    for _ in range(ROUNDS):
        t0 = time.perf_counter()
        client.query(sql)
        times.append((time.perf_counter() - t0) * 1000)
    return statistics.median(times)


def main():
    client = clickhouse_connect.get_client(**CH)
    print(f"ClickHouse {client.server_version()}，每表 {ROWS:,} 行，每查询 {ROUNDS} 次取中位数\n")

    for table, ddl in DDL.items():
        client.command(f"DROP TABLE IF EXISTS {table}")
        client.command(ddl.format(t=table))
        client.command(
            f"""
            INSERT INTO {table}
            SELECT toDateTime('2026-11-01 00:00:00') + number * 3,
                   number % 200000,
                   concat('device-', toString(number % 50)),
                   rand() % 3000
            FROM numbers({ROWS})
            """
        )

    print(f"{'查询':<10s}" + "".join(f"{t:>16s}" for t in DDL))
    for label, q in QUERIES.items():
        row = f"{label:<10s}"
        for table in DDL:
            ms = timed_query(client, q.format(t=table))
            row += f"{ms:>13.1f} ms"
        print(row)

    print("\n磁盘占用：")
    sizes = client.query(
        """
        SELECT table, formatReadableSize(sum(bytes_on_disk))
        FROM system.parts
        WHERE database = 'lab' AND table LIKE 'bench_%' AND active
        GROUP BY table ORDER BY table
        """
    ).result_rows
    for t, s in sizes:
        print(f"  {t:12s} {s}")

    print("\nread_rows（最后一次执行，验证裁剪差异）：")
    client.command("SYSTEM FLUSH LOGS")
    reads = client.query(
        """
        SELECT query, read_rows, query_duration_ms
        FROM system.query_log
        WHERE type = 'QueryFinish' AND query LIKE '%uid = 123456%'
          AND query NOT LIKE '%query_log%'
        ORDER BY event_time DESC LIMIT 9
        """
    ).result_rows
    for q, rows, ms in reads:
        tag = "user/opt" if "bench_user" in q or "bench_opt" in q else "time"
        print(f"  [{tag:8s}] read_rows={rows:>10,}  {ms} ms")

    for table in DDL:
        client.command(f"DROP TABLE {table}")


if __name__ == "__main__":
    main()
