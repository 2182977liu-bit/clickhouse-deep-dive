-- 04_engines_lab.sql · 配套 docs/05
-- 同一份"更新流"在三种引擎下的行为差异

SELECT '== 造一份用户资料更新流：uid=1 改了 3 次名 ==';
DROP TABLE IF EXISTS lab.p_mt;
DROP TABLE IF EXISTS lab.p_replacing;
DROP TABLE IF EXISTS lab.p_summing;

CREATE TABLE lab.p_mt (uid UInt64, name String, version UInt64)
ENGINE = MergeTree ORDER BY uid;

CREATE TABLE lab.p_replacing (uid UInt64, name String, version UInt64)
ENGINE = ReplacingMergeTree(version) ORDER BY uid;

CREATE TABLE lab.p_summing (day Date, page String, hits UInt64)
ENGINE = SummingMergeTree ORDER BY (day, page);

INSERT INTO lab.p_mt VALUES (1, 'v1', 1), (1, 'v2', 2), (1, 'v3', 3), (2, 'a', 1);
INSERT INTO lab.p_replacing VALUES (1, 'v1', 1), (1, 'v2', 2), (1, 'v3', 3), (2, 'a', 1);

SELECT '== MergeTree：3 行都在（无去重语义）==';
SELECT * FROM lab.p_mt WHERE uid = 1 ORDER BY version;

SELECT '== Replacing 未合并时：普通 SELECT 仍可能多行 ==';
SELECT * FROM lab.p_replacing WHERE uid = 1 ORDER BY version;

SELECT '== FINAL：读时归并，只剩 version 最大行 ==';
SELECT * FROM lab.p_replacing FINAL WHERE uid = 1;

SELECT '== argMax 写法：不依赖 FINAL 的正确结果 ==';
SELECT uid, argMax(name, version) AS name
FROM lab.p_replacing GROUP BY uid ORDER BY uid;

SELECT '== 强制合并后：普通 SELECT 也只剩一行 ==';
OPTIMIZE TABLE lab.p_replacing FINAL;
SELECT * FROM lab.p_replacing WHERE uid = 1;

SELECT '== Summing：同键数值列合并时相加 ==';
INSERT INTO lab.p_summing VALUES ('2026-11-30', 'home', 10);
INSERT INTO lab.p_summing VALUES ('2026-11-30', 'home', 5);
INSERT INTO lab.p_summing VALUES ('2026-11-30', 'home', 7);
SELECT '未合并，查询必须自己 GROUP BY:';
SELECT day, page, sum(hits) FROM lab.p_summing GROUP BY day, page;
OPTIMIZE TABLE lab.p_summing FINAL;
SELECT '合并后物理只剩一行:';
SELECT * FROM lab.p_summing;

SELECT '== Aggregating：-State/-Merge 组合器 ==';
DROP TABLE IF EXISTS lab.agg_demo;
CREATE TABLE lab.agg_demo
(
    day Date,
    uv AggregateFunction(uniq, UInt64)
) ENGINE = AggregatingMergeTree ORDER BY day;

INSERT INTO lab.agg_demo SELECT today(), uniqState(number) FROM numbers(1000);
INSERT INTO lab.agg_demo SELECT today(), uniqState(number + 500) FROM numbers(1000);
-- 两批有 500 个重叠 id，正确 uv = 1500
SELECT day, uniqMerge(uv) AS uv FROM lab.agg_demo GROUP BY day;

DROP TABLE lab.p_mt; DROP TABLE lab.p_replacing;
DROP TABLE lab.p_summing; DROP TABLE lab.agg_demo;
