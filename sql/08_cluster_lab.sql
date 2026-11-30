-- 08_cluster_lab.sql · 配套 docs/10、11
-- 需要集群环境：docker compose --profile cluster up -d
-- 在 ch04 上跑：docker compose exec -T ch04 clickhouse-client --user lab --password lab123 --multiquery < sql/08_cluster_lab.sql

SELECT '== 集群拓扑 ==';
SELECT cluster, shard_num, replica_num, host_name
FROM system.clusters WHERE cluster = 'lab_cluster';

SELECT '== 建本地 Replicated 表 + Distributed 路由表 ==';
DROP TABLE IF EXISTS lab.events ON CLUSTER lab_cluster;
DROP TABLE IF EXISTS lab.events_local ON CLUSTER lab_cluster;

CREATE TABLE lab.events_local ON CLUSTER lab_cluster
(
    ts DateTime, uid UInt64, event String
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/events_local', '{replica}')
PARTITION BY toYYYYMM(ts)
ORDER BY (ts, uid);

CREATE TABLE lab.events ON CLUSTER lab_cluster AS lab.events_local
ENGINE = Distributed(lab_cluster, lab, events_local, cityHash64(uid));

SELECT '== 通过 Distributed 写 100 万行（按 uid 哈希分片）==';
INSERT INTO lab.events
SELECT toDateTime('2026-11-30 00:00:00') + number, number % 50000, 'e'
FROM numbers(1000000)
SETTINGS distributed_foreground_insert = 1;   -- 同步写，实验里立刻可查

SELECT '== 数据怎么分布的：每个节点的本地行数 ==';
SELECT hostName() AS host, count() AS rows
FROM clusterAllReplicas('lab_cluster', lab.events_local)
GROUP BY host ORDER BY host;
-- 预期：ch01≈ch02（同分片副本），ch03≈ch04，两组各约 50 万

SELECT '== 副本复制验证：ch01 与 ch02 应一致 ==';
SELECT hostName(), sum(rows)
FROM clusterAllReplicas('lab_cluster', system.parts)
WHERE database = 'lab' AND table = 'events_local' AND active
GROUP BY hostName() ORDER BY hostName();

SELECT '== 副本延迟 ==';
SELECT hostName(), table, absolute_delay, queue_size
FROM clusterAllReplicas('lab_cluster', system.replicas)
WHERE table = 'events_local';

SELECT '== 分布式聚合：分片各算各的，发起节点合并 ==';
SELECT uniqCombined(uid) AS uv, count() AS total FROM lab.events;
-- uv ≈ 50000（近似去重跨分片仍正确）

SELECT '== 同一 uid 永远同分片（colocation）==';
SELECT _shard_num, count() FROM lab.events WHERE uid = 42 GROUP BY _shard_num;
-- 预期只出现一个 _shard_num

SELECT '== 幂等写入跨副本也成立：同批重放 ==';
INSERT INTO lab.events SELECT toDateTime('2026-11-01 00:00:00'), number, 'dup' FROM numbers(1000);
INSERT INTO lab.events SELECT toDateTime('2026-11-01 00:00:00'), number, 'dup' FROM numbers(1000);
SELECT count() FROM lab.events WHERE ts = toDateTime('2026-11-01 00:00:00');
-- 预期 1000

SELECT '== 动手（脚本外）：杀一个副本再查，服务不中断 ==';
-- docker stop ch01
-- docker compose exec ch04 clickhouse-client --user lab --password lab123 -q "SELECT count() FROM lab.events"
-- docker start ch01
-- 恢复后：SYSTEM SYNC REPLICA lab.events_local;  在 ch01 上执行

DROP TABLE lab.events ON CLUSTER lab_cluster;
DROP TABLE lab.events_local ON CLUSTER lab_cluster;
