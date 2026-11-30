# 14 · 运维、监控与备份

> 上线不是终点。这篇覆盖日常巡检、监控指标、备份恢复、升级纪律与安全基线。

## 1. 日常巡检 SQL（贴进你的 cron）

```sql
-- 集群健康一页纸
SELECT * FROM system.errors WHERE value > 0 ORDER BY value DESC;      -- 报错计数
SELECT count(), max(absolute_delay) FROM system.replicas;             -- 副本延迟
SELECT count() FROM system.merges;                                    -- 合并进行中
SELECT count() FROM system.mutations WHERE NOT is_done;               -- 卡住的 mutation
SELECT count() FROM system.distribution_queue;                        -- 分布式写积压
SELECT database, table, sum(rows), formatReadableSize(sum(bytes_on_disk))
FROM system.parts WHERE active GROUP BY database, table
ORDER BY sum(bytes_on_disk) DESC LIMIT 10;                            -- 容量 Top10
SELECT formatReadableSize(total_space - free_space), total_space FROM system.disks;
```

## 2. 监控体系

- **Prometheus**：config 开 `<prometheus>` 段，暴露 `/metrics`（system.metrics/events/asynchronous_metrics 全量导出）。
- **Grafana**：官方 dashboard 模板（ClickHouse 官方仓库 docker/grafana 有现成 JSON）。
- **可视化 TUI**：`chdig`（官方维护的 top 式监控，26.x 持续更新）。
- 关键告警项：`ReadonlyReplica`、`ReplicasMaxAbsoluteDelay`、`PartsLockHold`、磁盘水位、`MemoryTracking`、Query 失败率、Keeper `zk_outstanding_requests`。

```sql
-- 系统表自身也占空间，记得给它们设 TTL（默认 30 天，可改）
SELECT table, formatReadableSize(sum(bytes_on_disk))
FROM system.parts WHERE database = 'system' AND active
GROUP BY table ORDER BY sum(bytes_on_disk) DESC;
```

## 3. 备份与恢复

### FREEZE（内置硬链接快照）

```sql
ALTER TABLE events FREEZE;                       -- 全表
ALTER TABLE events FREEZE PARTITION '202611';    -- 单分区
-- 生成在 /var/lib/clickhouse/shadow/N/（硬链接，秒级、不占额外空间直到原 part 变化）
-- 把 shadow 目录 rsync 到备份机即可

-- 恢复：把 part 目录放进目标表 detached/ 然后
ALTER TABLE events ATTACH PARTITION '202611';
```

### clickhouse-backup（社区标准工具）

```bash
clickhouse-backup create b1                 # 封装 FREEZE + 元数据
clickhouse-backup upload b1                 # 推 S3/GCS/Azure
clickhouse-backup download b1 && clickhouse-backup restore b1
```

支持增量（按 part）、Replicated 表恢复映射、Keeper 元数据。**演练恢复比备份本身更重要**——定期在隔离环境恢复验证。

### 逻辑导出（小表/跨版本迁移）

```bash
clickhouse-client -q "SELECT * FROM t FORMAT Native" > t.native
```

## 4. 升级纪律

1. 读目标版本 changelog 的 **Backward Incompatible Change**（例：26.2 默认开启全路径插入去重；26.1 移除 DEFLATE_QPL/ZSTD_QAT 编码器——用了它们的旧数据必须先转码再升级）。
2. **副本逐台滚动**：摘流量 → 升级 → 追平（`SYSTEM SYNC REPLICA`）→ 下一台。
3. 跨多个大版本升级走 LTS 跳板（如 25.3 → 25.8 → 26.3 → 26.8），别一步跨两年。
4. 降级窗口有限：新格式 part 旧版本读不了，升级前备份。
5. `compatibility` 设置可把行为默认值钉在旧版本（如 `SET compatibility='26.2'`），给业务代码留缓冲。

## 5. 安全基线

```xml
<!-- users.d：网络白名单 + 强密码 -->
<networks><ip>10.0.0.0/8</ip></networks>
<password_sha256_hex>...</password_sha256_hex>
```

```sql
-- RBAC：最小权限
CREATE ROLE analyst;
GRANT SELECT ON lab.* TO analyst;
CREATE USER bi IDENTIFIED WITH sha256_password BY '...';
GRANT analyst TO bi;

-- 行级策略
CREATE ROW POLICY tenant_iso ON lab.events
    USING tenant_id = 42 TO bi;

-- 审计：query_log 就是审计日志（保留期调长 + 导出）
```

- **8123/9000 永不对公网裸奔**；TLS（`https_port`/`tcp_port_secure`）+ 白名单。25.11 起支持 ACME 自动证书。
- 默认用户 default 生产必须设密码或禁用。
- 备份文件同样含数据，S3 桶策略与加密同等对待。

## 6. 故障处置速查

| 故障 | 动作 |
|---|---|
| 磁盘满（写不进） | 先 `DROP PARTITION` 过期数据/临时表；清理 system 日志表旧分区；扩盘 |
| 查询 OOM | max_memory_usage 限额 + 外部聚合；找 query_log 里 memory_usage 最大的查询 |
| Too many parts | 09 篇处置顺序 |
| 副本只读 | Keeper 连通性 → SYSTEM RESTORE REPLICA |
| mutation 卡死 | system.mutations 看 latest_fail_reason → KILL MUTATION → 重发或改分区操作 |
| 启动失败元数据损坏 | 从 metadata/*.sql 恢复建表 + shadow 备份 ATTACH；force_restore_data 标记 |

## 下一篇

[15 内核源码导读](15-internals-source.md) —— 最后一站。
