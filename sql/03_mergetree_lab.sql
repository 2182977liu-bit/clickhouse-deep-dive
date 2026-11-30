-- 03_mergetree_lab.sql · 配套 docs/04
-- 亲眼观察：part 生成 → 合并收敛 → 稀疏索引裁剪

SELECT '== 建表并暂停后台合并 ==';
DROP TABLE IF EXISTS lab.visits;
CREATE TABLE lab.visits
(
    uid UInt32, url String, ts DateTime
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (uid, ts)
SETTINGS index_granularity = 8192;

SYSTEM STOP MERGES lab.visits;

SELECT '== 连续 10 次小 INSERT → 应看到 10 个 part ==';
INSERT INTO lab.visits SELECT number % 1000, 'u1', now() FROM numbers(1000);
INSERT INTO lab.visits SELECT number % 1000, 'u2', now() FROM numbers(1000);
INSERT INTO lab.visits SELECT number % 1000, 'u3', now() FROM numbers(1000);
INSERT INTO lab.visits SELECT number % 1000, 'u4', now() FROM numbers(1000);
INSERT INTO lab.visits SELECT number % 1000, 'u5', now() FROM numbers(1000);
INSERT INTO lab.visits SELECT number % 1000, 'u6', now() FROM numbers(1000);
INSERT INTO lab.visits SELECT number % 1000, 'u7', now() FROM numbers(1000);
INSERT INTO lab.visits SELECT number % 1000, 'u8', now() FROM numbers(1000);
INSERT INTO lab.visits SELECT number % 1000, 'u9', now() FROM numbers(1000);
INSERT INTO lab.visits SELECT number % 1000, 'u10', now() FROM numbers(1000);

SELECT name, part_type, rows, marks
FROM system.parts
WHERE database = 'lab' AND table = 'visits' AND active
ORDER BY name;
-- 预期：10 行；小 part 是 Compact 格式

SELECT '== 恢复合并，等几秒后 part 收敛 ==';
SYSTEM START MERGES lab.visits;
SELECT sleep(3);   -- 给后台一点时间；不够就再查一次
SELECT name, rows, level
FROM system.parts
WHERE database = 'lab' AND table = 'visits' AND active
ORDER BY name;
-- 预期：part 数变少；名字形如 202611_1_10_1（块号 1..10 合并，level=1）

SELECT '== 稀疏索引裁剪：命中排序键前缀 ==';
EXPLAIN indexes = 1
SELECT count() FROM lab.visits WHERE uid = 500;
-- 看输出中 Granules: x/y —— x 远小于 y

SELECT '== 不带前缀的过滤（对比 Granules 几乎不裁）==';
EXPLAIN indexes = 1
SELECT count() FROM lab.visits WHERE url = 'u5';

SELECT '== 分区裁剪 ==';
EXPLAIN indexes = 1
SELECT count() FROM lab.visits WHERE toYYYYMM(ts) = 202001;
-- 预期 Parts: 0/N

SELECT '== 每列的物理文件 ==';
SELECT column, formatReadableSize(sum(column_data_compressed_bytes)) AS size
FROM system.parts_columns
WHERE database = 'lab' AND table = 'visits' AND active
GROUP BY column;

SELECT '== OPTIMIZE FINAL：强制合并到每分区一个 part（实验用）==';
OPTIMIZE TABLE lab.visits FINAL;
SELECT name, rows FROM system.parts
WHERE database = 'lab' AND table = 'visits' AND active;

DROP TABLE lab.visits;
