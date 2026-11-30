# 15 · 内核源码导读

> 目标不是读完百万行 C++，而是建立"哪块代码管哪件事"的地图，能带着问题进去、带着答案出来。

## 1. 仓库与构建概览

```bash
git clone --recursive https://github.com/ClickHouse/ClickHouse.git
# 巨大（含子模块数 GB）。只读源码可以 GitHub 网页 + 本导读。
# 构建：clang + cmake + ninja，官方文档 docs/developer/build 有完整指引
# （本仓库遵守"不编译"约定，这里只给路线不执行）
```

语言：现代 C++（26.x 用 clang-21+），几乎不用异常做控制流之外的花活，模板重但结构清晰。

## 2. 源码地图（src/ 一级目录）

| 目录 | 职责 | 对应教程章节 |
|---|---|---|
| `Parsers/` | SQL → AST（手写递归下降） | 06 |
| `Analyzer/` | 新查询树：名字/类型解析、优化 passes | 07 |
| `Planner/` `Processors/` | QueryPlan → 执行流水线 | 07 |
| `Interpreters/` | 各类语句的执行入口（InterpreterSelectQuery 等） | 全部 |
| `Storages/MergeTree/` | ★ 本教程内核篇的全部实现 | 04/05/07 |
| `Storages/` | 其他引擎（Kafka/Distributed/S3...） | 05/09/11 |
| `Columns/` `DataTypes/` | 列内存表示 / 类型系统 | 03 |
| `Compression/` | Codec 实现 | 03 |
| `Functions/` `AggregateFunctions/` | 标量函数 / 聚合函数与组合器 | 06 |
| `Dictionaries/` | 外部字典 | 06 |
| `Common/` | 内存跟踪、线程池、HashTable（聚合的心脏） | 12 |
| `Coordination/` | ClickHouse Keeper（Raft） | 10 |
| `Server/` | 协议端点（TCP/HTTP/gRPC）、启动 | 02 |

## 3. 一条 SELECT 的代码旅程（带函数名）

```
TCPHandler::runImpl                      Server/TCPHandler.cpp
 └─ executeQuery                         Interpreters/executeQuery.cpp
     ├─ parseQuery                       Parsers/parseQuery.cpp
     ├─ InterpreterSelectQueryAnalyzer   Interpreters/（analyzer 路径）
     │    ├─ QueryTreePassManager        Analyzer/Passes/（谓词下推等）
     │    └─ Planner                     Planner/Planner.cpp
     └─ QueryPipelineBuilder → Pipeline  Processors/QueryPipelineBuilder.cpp
          └─ executor.execute            Processors/Executors/PipelineExecutor.cpp
               读端：MergeTreeSource / MergeTreeSelectProcessor
                                          Storages/MergeTree/MergeTreeSelectProcessor.cpp
```

读端关键类（04 篇链路的代码化身）：

| 类 | 文件（Storages/MergeTree/） | 干什么 |
|---|---|---|
| `MergeTreeData` | MergeTreeData.cpp | 表本体：part 集合、写入、合并调度 |
| `IMergeTreeDataPart` | IMergeTreeDataPart.cpp | 一个 part 的抽象 |
| `MergeTreeDataSelectExecutor` | 同名 .cpp | 查询入口：算出要读哪些 granule |
| `KeyCondition` | KeyCondition.cpp | ★ 排序键区间分析（WHERE → granule 范围） |
| `MergeTreeIndexGranularity` | 同名 .cpp | granule 划分 |
| `MarkRange` / `IMergeTreeReader` | MergeTreeReaderWide.cpp 等 | 标记 → 物理读 |
| `MergeTreeDataMergerMutator` | 同名 .cpp | 合并与 mutation |
| `ReplicatedMergeTreeQueue` | 同名 .cpp | 复制日志消费（10 篇） |

**读源码建议入口**：`KeyCondition::checkInHyperrectangle`——看懂它就看懂了"为什么 WHERE 包住函数索引失效"。

## 4. 一次 INSERT 与后台合并

```
InterpreterInsertQuery → MergeTreeSink（Processors/）
 └─ MergeTreeDataWriter::writeTempPart      排序、按分区切、写临时 part
 └─ MergeTreeData::renameTempPartAndReplace 原子转正
后台：MergeTreeDataMergerMutator::selectPartsToMerge
 └─ mergePartsToTemporaryPart → 转正，旧 part 延迟删除（old_parts_lifetime 默认 8 分钟）
```

去重：`MergeTreeDeduplicationLog`（本地）/ Replicated 的 Keeper block id 节点。

## 5. 聚合为什么快：两级哈希表

`Common/HashTable/` 是 ClickHouse 性能传说的主角之一：

- 开放寻址、按 key 类型特化（UInt8/16 直接数组寻址、字符串短 key 内联）。
- `Aggregator`（Interpreters/Aggregator.cpp）：线程本地表 → 两级分桶 → 并行 merge。
- 26.8 的自适应并行 GROUP BY 就在 Aggregator 的 merging/splitting 策略融合处。
- 读它配合官方 release call 的 demo（presentations.clickhouse.com 每版都有）。

## 6. 向量化与 SIMD

- `Columns/ColumnVector.h`：POD 列就是 `std::vector<T>` 包装（PaddedPODArray，尾部 padding 允许 SIMD 越界读）。
- 函数实现大量 `#if defined(__SSE2__)` / unroll 模板；`Functions/` 里挑 `FunctionsRound.cpp` 这类简单文件先读。
- Block = `{ColumnWithTypeAndName}` 数组，默认 65505 行（`max_block_size`）。

## 7. 调试与观察手段（不编译也能用）

```sql
-- 每个查询的处理器级耗时（26.x）
SELECT * FROM system.processors_profile_log
WHERE query_id = '...' ORDER BY elapsed_us DESC;

-- 采样火焰图原料
SELECT arrayStringConcat(arrayMap(x -> demangle(addressToSymbol(x)), trace), '\n')
FROM system.trace_log WHERE query_id = '...' AND trace_type = 'Real';
```

配合 `clickhouse-flamegraph` / `chdig`（内置 perfetto 集成）。

## 8. 给想贡献的人

1. 从 `tests/queries/0_stateless/` 的功能测试读起——每个 .sql + .reference 就是一个行为规格。
2. 官方 `docs/development/` 与 CONTRIBUTING；good first issue 标签。
3. 每月的 release call（YouTube/presentations 站）是内核进展最高效的信息源。
4. 中文社区：ClickHouse 官方公众号、Altinity 博客（英文）质量最高。

## 全系列完

回到 [README](../README.md) 的学习路线表查漏；配套实验在 `sql/`，脚本在 `python/`。
