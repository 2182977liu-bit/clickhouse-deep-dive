# 04 · MergeTree 存储引擎内幕

> 全教程最核心的一篇。理解 part、granule、稀疏索引、合并这四件事，ClickHouse 的一切行为都能解释。

## 1. 写入路径：一次 INSERT 发生了什么

```
INSERT ──► 数据按 ORDER BY 排序
       ──► 写成一个新 part 目录（不可变！）
       ──► fsync 落盘
       ──► 立即可查
后台   ──► 合并线程不断把小 part 合成大 part（LSM 思想）
```

关键设计：**part 一旦写成就不可变**。没有原地更新，没有 B+ 树的页分裂，写入是纯顺序 I/O。代价是"改数据"必须走重写（mutation），以及后台合并消耗资源。

每次 INSERT 至少产生一个 part（每个涉及的分区一个）。**这就是"不要高频小写入"的根本原因**：每秒 100 次单行 INSERT = 每秒 100 个 part，合并线程被淹没，最终报 `Too many parts`。

## 2. part 里面长什么样

```sql
CREATE TABLE visits (uid UInt32, url String, ts DateTime)
ENGINE = MergeTree ORDER BY (uid, ts);
INSERT INTO visits SELECT number % 1000, concat('u', toString(number)), now() FROM numbers(100000);
```

磁盘上（Wide 格式，默认）：

```
202611_1_1_0/            part 名：分区ID_最小块号_最大块号_合并层级
├── uid.bin              uid 列的压缩数据
├── uid.mrk2             uid 列的标记文件（granule → 物理偏移）
├── url.bin / url.mrk2
├── ts.bin  / ts.mrk2
├── primary.idx          稀疏主键索引
├── columns.txt          列清单
├── count.txt            行数
├── default_compression_codec.txt
├── checksums.txt
└── serialization.json
```

- **每列两个文件**：`.bin`（压缩数据块）+ `.mrk2`（标记）。
- 小 part 会用 **Compact 格式**（所有列挤在一个 `data.bin`），由 `min_bytes_for_wide_part` / `min_rows_for_wide_part` 控制。
- part 名的块号区间记录它的"血统"：`_1_1_0` 与 `_2_2_0` 合并成 `_1_2_1`。

```sql
-- 亲眼看
SELECT name, part_type, rows, marks, partition
FROM system.parts WHERE table = 'visits' AND active;
```

## 3. granule 与稀疏索引（必须彻底搞懂）

数据按 `ORDER BY` 排好序后，每 **8192 行**（`index_granularity`）划为一个 **granule**（颗粒）。

`primary.idx` 只记录**每个 granule 第一行的排序键值**：

```
granule 0: (uid=0,   ts=...)   ← 记入索引
granule 1: (uid=8,   ts=...)   ← 记入索引
granule 2: (uid=17,  ts=...)   ← 记入索引
...
```

1 亿行的表，索引只有约 12207 个条目，**常驻内存，几 MB 而已**。

查询 `WHERE uid = 500` 的流程：

1. 在稀疏索引上二分，找到"可能包含 500"的 granule 区间（比如 granule 58–61）
2. 通过 `.mrk2` 找到这些 granule 在 `.bin` 里的压缩块偏移和块内偏移
3. **只解压这几个块**，块内逐行过滤

三个推论：

- **主键查询也要读至少一个 granule（8192 行）**，所以点查不如 B+ 树——这是设计取舍，不是缺陷。
- **过滤条件必须命中排序键前缀才走索引**。`ORDER BY (uid, ts)` 时 `WHERE ts = ...` 不带 uid 用不上主键索引（但 26.x 对键列的 minmax 分析等优化能帮一部分）。
- **granule 是 I/O 与并行调度的最小单位**，`SELECT` 的并行度按 granule 范围切分。

## 4. 分区（PARTITION BY）不是索引

```sql
PARTITION BY toYYYYMM(ts)
```

分区的第一作用是**数据管理单位**：

- `WHERE toYYYYMM(ts) = 202611` → 直接排除其他分区的**所有 part**（分区裁剪，比 granule 裁剪更粗但更狠）
- `ALTER TABLE ... DROP PARTITION '202611'` → 秒删整月数据（对比 DELETE mutation）
- TTL、冷热分层、`ATTACH/DETACH` 都以分区为单位

**红线**：分区基数要小（几百~几千个）。按天分区存三年 = 1000+ 分区尚可；按 user_id 分区 = 灾难（每个分区一堆小 part，合并只在分区内进行，part 数爆炸）。**大多数表按月分区足够，甚至可以不分区。**

## 5. 合并（Merge）：后台的心脏

后台线程池持续选择同分区的相邻 part 合并：

- 合并 = 多路归并排序（保持 ORDER BY 序）+ 应用引擎语义（去重/求和/折叠）
- 合并时才真正执行 ReplacingMergeTree 的去重等逻辑 → **"最终一致"语义的来源**
- `OPTIMIZE TABLE ... FINAL` 强制合并到每分区一个 part（实验用，生产慎用，代价巨大）

观察与控制：

```sql
SELECT * FROM system.merges;                      -- 正在合并什么
SELECT * FROM system.part_log WHERE event_type = 'MergeParts' ORDER BY event_time DESC LIMIT 5;

-- 实验时暂停合并，观察 part 原始状态
SYSTEM STOP MERGES visits;
-- ... 做实验 ...
SYSTEM START MERGES visits;
```

关键 MergeTree 设置：

| 设置 | 默认 | 含义 |
|---|---|---|
| `parts_to_delay_insert` | 1000 | 分区内活跃 part 超此值，写入被限速 |
| `parts_to_throw_insert` | 3000 | 超此值直接报错 Too many parts |
| `max_bytes_to_merge_at_max_space_in_pool` | 150 GB | 单个合并结果的上限 |
| `index_granularity` | 8192 | granule 行数 |
| `index_granularity_bytes` | 10 MB | 自适应 granule（大行提前切） |

## 6. Wide 读取的完整链路（把前面串起来）

```
SELECT uid, url FROM visits WHERE uid BETWEEN 100 AND 200

分区裁剪 ──► 选中相关分区的 part
主键索引 ──► 每个 part 二分 primary.idx，选出 granule 范围
标记文件 ──► uid.mrk2 / url.mrk2 定位压缩块
读列文件 ──► 只读 uid.bin、url.bin 的相关块（ts 列根本不碰）
解压过滤 ──► 块内精确过滤，输出 block 给上层流水线
```

这条链路的每一步都在 `EXPLAIN indexes = 1` 里可见（见 07 篇）。

## 7. 动手实验

`sql/03_mergetree_lab.sql` 带你：

1. 停合并 → 连续小 INSERT → 看 part 数量增长
2. 开合并 → 看 part 数收敛、part 名的块号区间变化
3. 对比 granule 裁剪前后 `read_rows` 的差异
4. 用 `system.parts_columns` 看每列文件

## 下一篇

[05 表引擎全家族](05-engines.md)
