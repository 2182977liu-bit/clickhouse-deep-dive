# 02 · 安装与基本操作

> 目标：跑起单机环境，会用三种客户端，理解服务端的基本结构。

## 1. 用本仓库的 Docker 环境（推荐）

```bash
docker compose up -d          # 启动单机 ch-single
docker compose ps             # healthy 后继续
```

镜像 `clickhouse/clickhouse-server:26.11`。环境变量创建了库 `lab`、用户 `lab/lab123`。

## 2. 三种连接方式

### clickhouse-client（Native TCP，端口 9000）

```bash
docker compose exec ch clickhouse-client --user lab --password lab123 --database lab
```

常用参数：

```bash
clickhouse-client -q "SELECT version()"          # 单条查询
clickhouse-client --multiquery < sql/01_basics.sql  # 跑脚本（分号分隔）
clickhouse-client --format JSONEachRow -q "..."  # 输出格式
clickhouse-client --progress                     # 进度条
```

### HTTP 接口（端口 8123）

```bash
curl -u lab:lab123 'http://localhost:8123/' -d 'SELECT version()'
curl -u lab:lab123 'http://localhost:8123/?database=lab&query=SELECT%201'
```

HTTP 适合脚本、BI 工具、任何语言。**大结果集用 HTTP 流式返回，内存友好。**

### Play UI（浏览器）

打开 `http://localhost:8123/play`，输入账号密码即可写 SQL。适合快速探索。

## 3. 第一批查询

```sql
SELECT version();
SELECT now(), today(), timezone();

-- numbers 表函数：生成 0..N-1，做实验造数据神器
SELECT number FROM numbers(10);

-- 造一百万行聚合，感受速度
SELECT count(), avg(number), sum(number) FROM numbers(1000000);

-- 看看系统里有什么库
SHOW DATABASES;

-- 系统库 system 是运维金矿（后面章节反复用到）
SHOW TABLES FROM system;
```

## 4. 建第一张表

```sql
CREATE TABLE lab.hello
(
    id    UInt64,
    name  String,
    ts    DateTime DEFAULT now()
)
ENGINE = MergeTree
ORDER BY id;

INSERT INTO lab.hello (id, name) VALUES (1, 'a'), (2, 'b');
SELECT * FROM lab.hello;

-- 每张 MergeTree 表都能看它的物理构成
SELECT name, rows, bytes_on_disk, formatReadableSize(bytes_on_disk)
FROM system.parts
WHERE table = 'hello' AND active;
```

`ORDER BY id` 就是这张表的主键（排序键）。**ClickHouse 的主键不是唯一约束**，允许重复，它只决定数据的物理排序和稀疏索引。这是新手第一个要扭转的观念。

## 5. 服务端目录结构

容器内 `/var/lib/clickhouse/`：

```
data/<db>/<table>/       每张表一个目录，里面是 part 目录
store/                   Atomic 库的表按 UUID 存放（默认）
metadata/                建表语句 .sql
metadata_dropped/        删除表的元数据（延迟清理）
tmp/                     写入/合并的临时目录
```

配置文件：

```
/etc/clickhouse-server/config.xml      服务端主配置（端口、路径、集群）
/etc/clickhouse-server/users.xml       用户、profile、配额
/etc/clickhouse-server/config.d/*.xml  覆盖片段（推荐只加片段不改主文件）
/etc/clickhouse-server/users.d/*.xml
```

## 6. 必知的几个系统表

| 表 | 用途 |
|---|---|
| `system.parts` | 每个数据 part 的行数、大小、分区、活跃状态 |
| `system.query_log` | 每条查询的耗时、读写行数、内存峰值 |
| `system.merges` | 正在进行的后台合并 |
| `system.mutations` | ALTER UPDATE/DELETE 的进度 |
| `system.replicas` | 副本延迟与队列 |
| `system.settings` | 当前会话所有设置 |
| `system.metrics` / `system.events` | 实时指标 / 累计计数器 |

```sql
-- 刚才那条查询花了多少资源？
SELECT query, query_duration_ms, read_rows,
       formatReadableSize(read_bytes) AS read,
       formatReadableSize(memory_usage) AS mem
FROM system.query_log
WHERE type = 'QueryFinish'
ORDER BY event_time DESC
LIMIT 5;
```

## 7. 其他安装方式（了解即可）

```bash
# 官方一键脚本（Linux/macOS，单二进制）
curl https://clickhouse.com/ | sh
./clickhouse server      # 前台启动
./clickhouse client      # 另开终端连接

# Debian/Ubuntu apt 源安装
# 详见 https://clickhouse.com/docs/install
```

单二进制同时是 server、client、local（无服务端直接查文件）：

```bash
./clickhouse local -q "SELECT * FROM file('data.csv') LIMIT 5"
```

`clickhouse-local` 是排查 CSV/Parquet 文件的利器，不需要起服务。

## 动手

跑 `sql/01_basics.sql`：

```bash
docker compose exec -T ch clickhouse-client --user lab --password lab123 --multiquery < sql/01_basics.sql
```

## 下一篇

[03 数据类型详解](03-data-types.md)
