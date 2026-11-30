-- 02_types.sql · 配套 docs/03
-- 同一份 100 万行时序数据写进 4 种编码组合，实测每列字节数

SELECT '== 建 4 张同构不同编码的表 ==';
DROP TABLE IF EXISTS lab.m_plain;
DROP TABLE IF EXISTS lab.m_delta;
DROP TABLE IF EXISTS lab.m_gorilla;
DROP TABLE IF EXISTS lab.m_lc;

-- 基线：默认 LZ4
CREATE TABLE lab.m_plain
(
    ts DateTime, value Float64, device String, id UInt64
) ENGINE = MergeTree ORDER BY ts;

-- 时序经典：DoubleDelta + Gorilla + ZSTD
CREATE TABLE lab.m_delta
(
    ts DateTime CODEC(DoubleDelta, ZSTD(1)),
    value Float64 CODEC(Gorilla, ZSTD(1)),
    device String CODEC(ZSTD(1)),
    id UInt64 CODEC(Delta, ZSTD(1))
) ENGINE = MergeTree ORDER BY ts;

-- 只换通用压缩等级
CREATE TABLE lab.m_gorilla
(
    ts DateTime CODEC(DoubleDelta, LZ4),
    value Float64 CODEC(Gorilla, LZ4),
    device String,
    id UInt64 CODEC(T64, LZ4)
) ENGINE = MergeTree ORDER BY ts;

-- LowCardinality 字典编码（device 只有 50 种取值）
CREATE TABLE lab.m_lc
(
    ts DateTime CODEC(DoubleDelta, ZSTD(1)),
    value Float64 CODEC(Gorilla, ZSTD(1)),
    device LowCardinality(String) CODEC(ZSTD(1)),
    id UInt64 CODEC(Delta, ZSTD(1))
) ENGINE = MergeTree ORDER BY ts;

SELECT '== 写入相同数据（每秒一条匀速递增 ts，缓变 value）==';
INSERT INTO lab.m_plain
SELECT
    toDateTime('2026-01-01 00:00:00') + number,          -- 匀速递增
    20 + sin(number / 1000) * 2 + rand() % 100 / 1000,   -- 缓变浮点
    concat('device-', toString(number % 50)),            -- 50 种设备
    number
FROM numbers(1000000);

INSERT INTO lab.m_delta   SELECT * FROM lab.m_plain;
INSERT INTO lab.m_gorilla SELECT * FROM lab.m_plain;
INSERT INTO lab.m_lc      SELECT * FROM lab.m_plain;

SELECT '== 表级对比：谁最小 ==';
SELECT table,
       formatReadableSize(sum(bytes_on_disk)) AS on_disk,
       sum(rows) AS rows
FROM system.parts
WHERE database = 'lab' AND table LIKE 'm_%' AND active
GROUP BY table ORDER BY sum(bytes_on_disk);

SELECT '== 列级对比：编码收益在哪一列 ==';
SELECT table, column,
       formatReadableSize(sum(column_data_compressed_bytes))   AS compressed,
       formatReadableSize(sum(column_data_uncompressed_bytes)) AS raw,
       round(sum(column_data_uncompressed_bytes)
           / greatest(sum(column_data_compressed_bytes), 1), 1) AS ratio
FROM system.parts_columns
WHERE database = 'lab' AND table IN ('m_plain', 'm_delta', 'm_lc') AND active
GROUP BY table, column
ORDER BY column, table;

SELECT '== LowCardinality 聚合速度（各跑一遍看 query_log）==';
SELECT device, count() FROM lab.m_plain GROUP BY device ORDER BY count() DESC LIMIT 3;
SELECT device, count() FROM lab.m_lc    GROUP BY device ORDER BY count() DESC LIMIT 3;

-- 清理（想保留数据做后续实验就注释掉）
DROP TABLE lab.m_plain; DROP TABLE lab.m_delta;
DROP TABLE lab.m_gorilla; DROP TABLE lab.m_lc;
