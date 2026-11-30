# 03 · 数据类型详解

> 类型选择直接决定存储大小和查询速度。这一篇讲常用类型 + 三个"性能开关"：LowCardinality、Codec、Nullable 的代价。

## 1. 数值类型

| 类型 | 范围/说明 |
|---|---|
| `Int8/16/32/64/128/256` | 有符号整数 |
| `UInt8/16/32/64/128/256` | 无符号整数。**能无符号就无符号**，范围翻倍 |
| `Float32/64` | 浮点。金额不要用 |
| `Decimal(P,S)` / `Decimal32/64/128/256` | 定点数，金额用它 |
| `Bool` | 1 字节 |

原则：**用满足业务的最小类型**。`UInt8` 存年龄比 `Int64` 省 8 倍空间，压缩后差距仍在。

## 2. 字符串

- `String`：无长度限制，替代 VARCHAR/TEXT/BLOB。
- `FixedString(N)`：定长，适合哈希值、定长编码；不足补 `\0`。

没有"VARCHAR(255) 更省空间"的说法——`String` 按实际长度存。

## 3. 时间类型

| 类型 | 精度/范围 |
|---|---|
| `Date` | 天，1970–2149 |
| `Date32` | 天，1900–2299 |
| `DateTime` | 秒，1970–2106，带时区语义 |
| `DateTime64(N)` | 10^-N 秒（N≤9），毫秒用 `DateTime64(3)` |

要点：

- `DateTime('Asia/Shanghai')` 时区存在**列元数据**里，存储始终是 UTC 时间戳。
- 时间列几乎总是排序键的一部分，配合 `Delta`/`DoubleDelta` 编码压缩率极高。

## 4. LowCardinality：字典编码开关

```sql
CREATE TABLE t
(
    country LowCardinality(String),   -- 取值几百~几万种
    url     String                    -- 取值上亿种，不要 LowCardinality
) ENGINE = MergeTree ORDER BY country;
```

原理：列内建字典，数据只存字典下标（UInt8/16/32）。收益：

- 存储缩小（重复字符串只存一份）
- **GROUP BY / 过滤直接在字典下标上算**，字符串比较变整数比较

经验阈值：**不同取值 < 10 万** 时考虑用；超过后字典维护开销反而拖慢。状态、国家、渠道、机型是典型受益列。

## 5. Nullable 的代价

```sql
x Nullable(UInt32)
```

`Nullable(T)` = T 的数据文件 + 一个 UInt8 的 null 掩码文件。代价：额外存储、额外 I/O、部分优化失效。

**ClickHouse 惯例：用哨兵值代替 NULL**（0、空串、1970-01-01），确实需要三值逻辑才用 Nullable。聚合函数默认忽略 NULL，但 `sum` 对全 NULL 返回 NULL 而不是 0，业务侧注意。

## 6. 复合类型

```sql
-- 数组：一列多值，日志标签、购物车
tags Array(String)
SELECT arrayJoin(tags) FROM t;          -- 展开成多行
SELECT arrayFilter(x -> x != '', tags) FROM t;

-- Map：稀疏 KV（26.3+ 默认桶化序列化，单 key 读取快）
attrs Map(String, String)
SELECT attrs['os'] FROM t;

-- Tuple：定长异构组合
point Tuple(Float64, Float64)

-- Enum：字典的建表期版本，改动要 ALTER
status Enum8('new' = 1, 'paid' = 2, 'done' = 3)

-- JSON（24.8+ 生产可用的新 JSON 类型，动态子列）
payload JSON
SELECT payload.user.id FROM t;   -- 路径自动成为子列，列存！

-- Variant / Dynamic：异构类型列
v Variant(UInt64, String)
```

新 `JSON` 类型会把高频路径物化成真正的子列（各自独立压缩），低频路径进共享结构。**半结构化日志首选它**，不再需要"全存 String 再 JSONExtract"。

## 7. Codec：列级压缩编码

```sql
CREATE TABLE metrics
(
    ts    DateTime CODEC(DoubleDelta, ZSTD(1)),
    value Float64 CODEC(Gorilla, LZ4),
    id    UInt64 CODEC(T64, ZSTD(3)),
    label String CODEC(ZSTD(6))
) ENGINE = MergeTree ORDER BY ts;
```

Codec 是两段式：**先做"数据变换"，再做通用压缩**。

| 变换编码 | 适用 | 原理 |
|---|---|---|
| `Delta` | 递增数值（时间戳、自增 id） | 存相邻差值 |
| `DoubleDelta` | 匀速递增（固定频率采集） | 差值的差值，常量序列几乎零成本 |
| `Gorilla` | 缓变浮点（监控指标） | XOR 前值，Facebook Gorilla 论文 |
| `T64` | 取值集中在小范围的整数 | 位裁剪 |
| `FPC` | 浮点序列 | 预测编码 |

| 通用压缩 | 特点 |
|---|---|
| `LZ4`（默认） | 快，压缩比一般 |
| `ZSTD(n)` | n=1..22，越大越慢越小；冷数据用 3–6 |

**默认 LZ4 已经够好**；时序表用 `DoubleDelta+ZSTD` / `Gorilla+ZSTD` 常见再省 2–5 倍。用 `sql/02_types.sql` 里的实验实测对比。

## 8. 查看每列的真实存储

```sql
SELECT column,
       formatReadableSize(sum(column_data_compressed_bytes))   AS compressed,
       formatReadableSize(sum(column_data_uncompressed_bytes)) AS uncompressed,
       round(sum(column_data_uncompressed_bytes) / sum(column_data_compressed_bytes), 1) AS ratio
FROM system.parts_columns
WHERE table = 'metrics' AND active
GROUP BY column ORDER BY sum(column_data_compressed_bytes) DESC;
```

这条 SQL 值得背下来——**所有类型/编码优化最终都用它验证**。

## 动手

`sql/02_types.sql`：同一份数据写进不同编码的表，对比 `parts_columns` 的真实字节数。

## 下一篇

[04 MergeTree 存储引擎内幕](04-mergetree-storage.md) —— 进入内核。
