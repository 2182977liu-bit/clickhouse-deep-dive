# 12 · 性能调优

> 调优顺序：先建模（排序键/类型/预聚合），再查询（裁剪/SQL），最后才是参数。90% 的慢查询死在前两步。

## 1. 诊断工具箱（按使用顺序）

```sql
-- ① 这条查询读了多少？（读得多 = 裁剪失败）
SELECT query_duration_ms, read_rows, formatReadableSize(read_bytes),
       formatReadableSize(memory_usage), result_rows
FROM system.query_log
WHERE query_id = '...' AND type = 'QueryFinish';

-- ② 裁剪切在哪一级失效？
EXPLAIN indexes = 1 SELECT ...;

-- ③ 时间花在哪个算子？
EXPLAIN PIPELINE SELECT ...;
-- 运行时火焰图：
SET query_profiler_real_time_period_ns = 10000000;
SELECT ... ;  -- 然后查 system.trace_log 生成火焰图（配合 flamegraph.pl）

-- ④ 慢查询排行榜
SELECT normalized_query_hash, any(query), count(), avg(query_duration_ms)
FROM system.query_log WHERE type = 'QueryFinish' AND event_date = today()
GROUP BY normalized_query_hash ORDER BY avg(query_duration_ms) * count() DESC LIMIT 10;
```

`read_rows` 远大于 `result_rows` 几个数量级 → 建模问题；两者接近但依然慢 → 看 CPU/内存/并发。

## 2. 建模层优化（收益最大）

| 手段 | 章节 | 典型收益 |
|---|---|---|
| 排序键匹配查询模式 | 07 | 读量降 10–1000 倍 |
| LowCardinality | 03 | 低基数列存储/聚合大幅加速 |
| Codec（时序 DoubleDelta/Gorilla） | 03 | 再省 2–5 倍存储 |
| 预聚合 MV | 08 | 查询从扫亿行变扫千行 |
| Projection 补第二排序 | 07 | 特定查询免全扫 |
| 宽表化替代 JOIN | 06 | 消除运行时 JOIN |

## 3. 查询层优化

```sql
-- 只取需要的列（列存下 SELECT * 是重罪）
-- PREWHERE：先读过滤列，命中后再读其余列（常自动优化，可手动强制）
SELECT url, duration FROM hits PREWHERE uid = 42 WHERE duration > 100;

-- 谓词别包函数（包住键列 = 索引失效；26.2 对 ifNull/coalesce 等已有豁免优化）
WHERE toDate(ts) = '2026-11-30'      -- ✗ 慢
WHERE ts >= '2026-11-30 00:00:00' AND ts < '2026-12-01 00:00:00'  -- ✓

-- 近似代替精确
uniqCombined(uid)   -- 代替 uniqExact，内存 O(1)
quantile(0.99)(x)   -- 代替 quantileExact

-- 大 IN 集合：用临时表/字典替代字面量长列表
-- LIMIT BY 代替窗口去重
-- 避免 SELECT ... FINAL 全表扫（先 WHERE 缩小范围再 FINAL）
```

## 4. 内存与溢写

```sql
-- 单查询内存上限（超限报错而不是 OOM 杀进程）
SET max_memory_usage = 10000000000;          -- 10 GB
-- 服务端总上限：config max_server_memory_usage（默认物理内存 90%）

-- 聚合/排序超限自动落盘（外部聚合）
SET max_bytes_before_external_group_by = 4000000000;
SET max_bytes_before_external_sort = 4000000000;
-- 26.5：JOIN 右表超内存一半自动转 grace hash join（默认开启）

-- 两级聚合阈值（调大让并行哈希聚合更晚切换，小 key 场景更快）
SET group_by_two_level_threshold = 100000;
```

## 5. 并发与资源隔离

```sql
SET max_threads = 8;               -- 单查询并行度（高并发场景调小，单查询独占调大）
SET max_concurrent_queries = 100;  -- 服务端并发上限（config）

-- 工作负载调度（24.x+）：给不同业务分 CPU/IO 权重
CREATE WORKLOAD analytics SETTINGS max_io_requests = 1000;
CREATE WORKLOAD ingestion SETTINGS max_io_requests = 200;
-- 查询带 SETTINGS workload = 'analytics'

-- 配额与限流：users.xml quotas / settings profiles
```

## 6. 硬件与系统层

- **CPU**：核多比频高有用（向量化+并行）。AVX2/512 有 SIMD 加速。
- **内存**：聚合哈希表、mark cache、字典都吃内存；64 GB 起步的分析机不奢侈。
- **磁盘**：NVMe 显著加速合并与冷查询；ClickHouse 对顺序读友好，HDD 也能跑冷数据层。
- **文件系统**：ext4/XFS；禁用 atime（noatime）。
- **关 swap、透明大页设 madvise**；`ulimit nofile` 拉大（compose 已设）。
- 单机多盘可用 JBOD 存储策略（`storage_configuration`），不必 RAID。

## 7. 基准测试方法（跑 python/benchmark.py 前必读）

1. **冷/热分开测**：`SYSTEM DROP MARK CACHE; SYSTEM DROP UNCOMPRESSED CACHE;` + 重启清 page cache 才是冷数据。
2. 每组跑 3+ 次取中位数；`query_log` 记录 read_rows 确认裁剪一致。
3. 对比编码/排序键时**数据与查询完全相同**，只变一个因素。
4. `clickhouse-benchmark` 工具做并发压测：
   ```bash
   clickhouse-benchmark -c 4 -i 100 <<< "SELECT ..."
   ```

## 8. 一张速查表：症状 → 药方

| 症状 | 第一反应 |
|---|---|
| read_rows 巨大 | EXPLAIN indexes=1 → 排序键/分区/跳数索引 |
| 内存爆 | 近似函数 / 外部聚合 / 减 GROUP BY key 基数 |
| CPU 单核满 | max_threads、看 PIPELINE 是否单线程算子（如某些 LIMIT 前的全局排序） |
| 写入 Too many parts | 攒批 / async_insert / 分区键过细 |
| 合并吃满 IO | background_pool_size、合并限速、错峰 |
| p99 抖动 | 大查询挤占 → workload / 并发限额 / 读写分离副本 |

## 动手

`sql/09_tuning_lab.sql` + `python/benchmark.py`：亲手测出 Codec、LowCardinality、排序键的差距。

## 下一篇

[13 TTL 与冷热分层](13-ttl-and-tiering.md)
