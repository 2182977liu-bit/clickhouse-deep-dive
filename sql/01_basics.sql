-- 01_basics.sql · 配套 docs/02
-- 运行：docker compose exec -T ch clickhouse-client --user lab --password lab123 --multiquery < sql/01_basics.sql

SELECT '== 版本与时间 ==';
SELECT version(), now(), timezone();

SELECT '== numbers 造数据 + 百万行聚合 ==';
SELECT count(), avg(number), sum(number) FROM numbers(1000000);

SELECT '== 建第一张表 ==';
DROP TABLE IF EXISTS lab.hello;
CREATE TABLE lab.hello
(
    id   UInt64,
    name String,
    ts   DateTime DEFAULT now()
)
ENGINE = MergeTree
ORDER BY id;

INSERT INTO lab.hello (id, name) VALUES (1, 'a'), (2, 'b'), (3, 'c');
SELECT * FROM lab.hello ORDER BY id;

SELECT '== 主键允许重复（不是唯一约束）==';
INSERT INTO lab.hello (id, name) VALUES (1, 'dup');
SELECT id, count() FROM lab.hello GROUP BY id ORDER BY id;

SELECT '== 看物理 part ==';
SELECT name, rows, formatReadableSize(bytes_on_disk) AS size
FROM system.parts
WHERE database = 'lab' AND table = 'hello' AND active;

SELECT '== 刚才的查询消耗（需要 log_queries=1）==';
SYSTEM FLUSH LOGS;
SELECT query, query_duration_ms, read_rows,
       formatReadableSize(memory_usage) AS mem
FROM system.query_log
WHERE type = 'QueryFinish' AND query LIKE '%numbers(1000000)%'
ORDER BY event_time DESC LIMIT 1;

DROP TABLE lab.hello;
