# 13 · TTL 与冷热分层

> 数据生命周期自动化：过期删除、过期降精度、热数据 NVMe / 冷数据 S3。

## 1. 行级 TTL

```sql
CREATE TABLE logs
(
    ts DateTime, level String, msg String
)
ENGINE = MergeTree ORDER BY ts
TTL ts + INTERVAL 90 DAY;               -- 90 天后整行删除

-- 修改
ALTER TABLE logs MODIFY TTL ts + INTERVAL 30 DAY;
-- 立即强制执行（不等后台调度）
ALTER TABLE logs MATERIALIZE TTL;
```

- TTL 在**合并时**执行（后台默认每 4 小时检查一次，`merge_with_ttl_timeout`）。
- 删除按 part 粒度高效执行：整个 part 都过期 → 直接删 part。

## 2. 列级 TTL 与聚合 TTL

```sql
CREATE TABLE metrics
(
    ts DateTime,
    raw Float64 TTL ts + INTERVAL 7 DAY,            -- 7 天后该列值归默认值
    device String
) ENGINE = MergeTree ORDER BY ts;

-- 过期不是删除而是"再聚合"（降精度归档）
CREATE TABLE events (ts DateTime, uid UInt64, cnt UInt64)
ENGINE = MergeTree ORDER BY (toDate(ts), uid)
TTL ts + INTERVAL 30 DAY
    GROUP BY toDate(ts), uid SET cnt = sum(cnt);    -- 30 天后按天+用户压缩
```

## 3. 分区级移动：冷热分层

先定义存储策略（config.d/storage.xml）：

```xml
<clickhouse>
  <storage_configuration>
    <disks>
      <hot>  <path>/var/lib/clickhouse/</path> </hot>
      <cold_s3>
        <type>s3</type>
        <endpoint>https://bucket.s3.region.amazonaws.com/ch/</endpoint>
        <access_key_id from_env="AWS_KEY"/>
        <secret_access_key from_env="AWS_SECRET"/>
      </cold_s3>
    </disks>
    <policies>
      <tiered>
        <volumes>
          <hot><disk>hot</disk></hot>
          <cold><disk>cold_s3</disk></cold>
        </volumes>
      </tiered>
    </policies>
  </storage_configuration>
</clickhouse>
```

```sql
CREATE TABLE events (...)
ENGINE = MergeTree ORDER BY ts
SETTINGS storage_policy = 'tiered'
TTL ts + INTERVAL 7 DAY TO VOLUME 'cold',       -- 7 天后整 part 搬 S3
    ts + INTERVAL 365 DAY DELETE;               -- 一年删

-- 手动搬
ALTER TABLE events MOVE PARTITION '202610' TO VOLUME 'cold';
-- 观察
SELECT name, disk_name, path FROM system.parts WHERE table = 'events' AND active;
```

要点：

- S3 盘上 part 仍是 MergeTree 格式，查询透明（延迟高）；本地磁盘作缓存（`cache` 盘类型包一层）。
- 26.x 对对象存储的删除并行化、预读、userspace page cache 都有大幅优化（26.5 changelog）。
- **零拷贝复制**（shared metadata）在多副本共享 S3 时可用但有已知局限，生产慎用，官方文档有专门警告页。

## 4. 与备份/归档的关系

TTL DELETE 不是归档。要留档：

```sql
-- 过期前导出 Parquet 到 S3
INSERT INTO FUNCTION s3('https://bucket/archive/events_202610.parquet', Parquet)
SELECT * FROM events WHERE toYYYYMM(ts) = 202610;
```

或用 `FREEZE PARTITION`（14 篇备份）。

## 下一篇

[14 运维、监控与备份](14-operations.md)
