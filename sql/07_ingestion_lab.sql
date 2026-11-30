-- 07_ingestion_lab.sql · 配套 docs/09
-- async_insert / 幂等重试 / 轻量删除 / 分区操作

DROP TABLE IF EXISTS lab.ingest;
CREATE TABLE lab.ingest (ts DateTime, uid UInt64, v UInt32)
ENGINE = MergeTree PARTITION BY toYYYYMM(ts) ORDER BY (ts, uid);

SELECT '== async_insert：单行写入由服务端攒批 ==';
SET async_insert = 1, wait_for_async_insert = 1;
INSERT INTO lab.ingest VALUES (now(), 1, 10);
INSERT INTO lab.ingest VALUES (now(), 2, 20);
INSERT INTO lab.ingest VALUES (now(), 3, 30);
SET async_insert = 0;

SELECT * FROM lab.ingest ORDER BY uid;
SELECT * FROM system.asynchronous_insert_log
WHERE table = 'ingest' ORDER BY event_time DESC LIMIT 3;

SELECT '== 幂等：同一批 INSERT 重放不写重（默认 block 去重）==';
INSERT INTO lab.ingest SELECT toDateTime('2026-11-30 00:00:00'), number, number FROM numbers(1000);
INSERT INTO lab.ingest SELECT toDateTime('2026-11-30 00:00:00'), number, number FROM numbers(1000);
SELECT count() FROM lab.ingest WHERE ts = toDateTime('2026-11-30 00:00:00');
-- 预期 1000 而不是 2000（相同批次哈希去重；非 Replicated 表记录在本地）

SELECT '== INSERT SELECT 服务端管道灌 100 万行 ==';
INSERT INTO lab.ingest
SELECT toDateTime('2026-10-01 00:00:00') + number, number % 100000, rand() % 1000
FROM numbers(1000000);

SELECT partition, count() AS parts, sum(rows) AS rows
FROM system.parts WHERE database = 'lab' AND table = 'ingest' AND active
GROUP BY partition ORDER BY partition;

SELECT '== 轻量 DELETE：打标记，合并时物理清除 ==';
DELETE FROM lab.ingest WHERE uid = 42;
SELECT count() FROM lab.ingest WHERE uid = 42;   -- 0

SELECT '== mutation UPDATE：异步重写 part ==';
ALTER TABLE lab.ingest UPDATE v = 0 WHERE uid = 7;
SELECT mutation_id, command, is_done FROM system.mutations
WHERE table = 'ingest' ORDER BY create_time DESC LIMIT 1;

SELECT '== 分区级操作：秒级元数据操作 ==';
ALTER TABLE lab.ingest DETACH PARTITION '202610';
SELECT count() FROM lab.ingest;                    -- 10 月数据"消失"
SELECT partition, rows FROM system.detached_parts WHERE table = 'ingest';
ALTER TABLE lab.ingest ATTACH PARTITION '202610';  -- 回来了
SELECT count() FROM lab.ingest;

ALTER TABLE lab.ingest DROP PARTITION '202610';    -- 真删（对比 mutation 的代价）

DROP TABLE lab.ingest;
