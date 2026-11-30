"""async_insert 演示：高频单行写入的正确姿势。

单行 INSERT 默认每次生成一个 part（会 Too many parts）。
开启 async_insert 后由服务端攒批，单行写也安全。

    python python/async_insert_demo.py
"""

import time

import clickhouse_connect

CH = dict(host="localhost", port=8123, username="lab", password="lab123", database="lab")
N = 3000


def main():
    client = clickhouse_connect.get_client(**CH)
    client.command("DROP TABLE IF EXISTS async_demo")
    client.command(
        """
        CREATE TABLE async_demo (ts DateTime, uid UInt64, v UInt32)
        ENGINE = MergeTree ORDER BY ts
        """
    )

    settings = {
        "async_insert": 1,
        "wait_for_async_insert": 1,   # 等落盘才返回：可靠优先
    }

    t0 = time.perf_counter()
    for i in range(N):
        client.insert(
            "async_demo",
            [[int(time.time()), i, i % 100]],
            column_names=["ts", "uid", "v"],
            settings=settings,
        )
    dt = time.perf_counter() - t0
    print(f"{N} 次单行 async_insert: {dt:.2f}s ({N/dt:.0f} 次/秒)")

    # 关键观察：3000 次写入只产生了极少数 part
    parts = client.query(
        "SELECT count() FROM system.parts WHERE table = 'async_demo' AND active"
    ).result_rows[0][0]
    rows = client.query("SELECT count() FROM async_demo").result_rows[0][0]
    print(f"行数 = {rows}，活跃 part 数 = {parts}  ← 服务端攒批的效果")

    log = client.query(
        """
        SELECT event_time, status, rows, flush_time
        FROM system.asynchronous_insert_log
        WHERE table = 'async_demo'
        ORDER BY event_time DESC LIMIT 5
        """
    ).result_rows
    print("最近 flush 记录：")
    for r in log:
        print(" ", r)

    client.command("DROP TABLE async_demo")


if __name__ == "__main__":
    main()
