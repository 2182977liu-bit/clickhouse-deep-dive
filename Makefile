COMPOSE := docker compose
CLIENT := $(COMPOSE) exec -T ch clickhouse-client --user lab --password lab123
CLUSTER_CLIENT := $(COMPOSE) exec -T ch04 clickhouse-client --user lab --password lab123

.PHONY: help up down cluster-up cluster-down client sql-% bench batch async clean

help:                 ## 列出命令
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

up:                   ## 启动单机
	$(COMPOSE) up -d ch

down:                 ## 停止单机（保留数据）
	$(COMPOSE) down

cluster-up:           ## 启动 2x2 集群 + Keeper
	$(COMPOSE) --profile cluster up -d

cluster-down:         ## 停止全部
	$(COMPOSE) --profile cluster down

client:               ## 进入交互式客户端
	$(COMPOSE) exec ch clickhouse-client --user lab --password lab123 --database lab

sql-%:                ## 跑实验：make sql-01_basics
	$(CLIENT) --multiquery < sql/$*.sql

cluster-lab:          ## 跑集群实验
	$(CLUSTER_CLIENT) --multiquery < sql/08_cluster_lab.sql

batch:                ## Python 批量写入示例
	python python/batch_insert.py

async:                ## Python async_insert 示例
	python python/async_insert_demo.py

bench:                ## Python 基准测试
	python python/benchmark.py

clean:                ## 停止并删除所有数据卷（危险）
	$(COMPOSE) --profile cluster down -v
