# Services-Deployment

集群服务部署管理工具：Windows/Linux 管理端 + openEuler aarch64 节点集群。

通过 WebUI 或 REST API（供 AI Agent 调用）在集群节点上远程**部署 / 启动 / 停止 / 重启**服务，
日志始终保存在节点侧并按启动时间归档，支持从管理端**实时查看**。

```
┌───────────────┐   HTTP/WS    ┌─────────────────────┐    SSH/SFTP    ┌──────────────────┐
│  管理端 PC     │ ───────────► │  Backend (本项目)    │ ─────────────► │  集群节点          │
│  • 浏览器WebUI │              │  FastAPI + asyncssh │                │  openEuler aarch64│
│  • Agent      │              │  REST API + WS      │                │  零依赖：仅 bash   │
└───────────────┘              └─────────────────────┘                └──────────────────┘
```

节点侧**无需安装任何 agent**，所有操作经 SSH 完成（要求已配置免密登录）。

## 背景

Mooncake 转移引擎的全链路验证（编译 → 镜像构建 → 分发 → k8s 部署 → 压测）需要操作
多台 openEuler aarch64 节点上的服务：下发脚本、控制启停、追日志、盯指标。这些操作
过去依赖手工 SSH 到各节点执行——步骤重复、易错、无法追溯，出了问题只能逐台翻日志。

本项目把这套流程收敛为一个**以节点侧为事实源**的部署管理工具：

- **节点零依赖**：不在节点上安装任何 agent 或运行时，控制面全部经 SSH + bash 完成。
  这既是部署门槛的约束（最小系统即可纳管），也是可靠性的来源——节点上没有会
  腐烂、需要单独升级的常驻组件
- **日志留在节点**：服务日志按启动批次归档在节点 workspace 内，管理端只做实时
  流式转发与按需回读，不存副本；事实源唯一，排查不依赖管理端状态
- **人机同口**：WebUI 与 AI Agent 使用同一套 REST API（OpenAPI 自描述），人工操作
  与自动化脚本对系统行为完全等价，Agent 不需要特权接口
- **状态可调和**：管理端崩溃/重启后不丢失事实——实例状态由「注册表记录 + 节点
  探活」调和得出；持久化数据损坏或缺失时，可从节点现状恢复大部分状态

## 系统约束与边界

**环境约束**

- 管理端 Python ≥ 3.10，依赖见 `requirements.txt`（FastAPI + asyncssh）
- 管理端对全部节点需 SSH **免密**登录（密钥无口令，或使用 ssh-agent）
- 节点侧仅需 bash 与 coreutils（`nohup` / `setsid` / `kill` / `mkdir` 等）
- 端口监控基于 `ss -tulnp`：SSH 用户为 root 时可见全部占用进程；普通用户只能看到
  自己的进程，可为节点配置 `sudo: true` 经 `sudo -n ss` 提权获取完整信息

**安全边界**

- WebUI / REST API **无鉴权**，仅适用于可信局域网，请勿暴露到公网
- 远程命令由白名单字符集校验后的配置值经 `shlex.quote` 组装；不接受任意命令字符串
- `workspace` 仅允许绝对路径或 `~/` 前缀路径（字符集限于字母数字与 `._-`）

**功能边界（本系统不是什么）**

- 不是调度器：服务以独立进程组运行，**节点重启后不会自动拉起**；长驻服务的自愈
  属于服务自身或其基础设施（如 k8s）的职责
- 不做启动成功性判定：启动 = `nohup` 派发成功拿到 PID；服务自身的成败由退出码与
  探活状态表达（run-to-completion 任务与常驻服务语义不同，见 DESIGN.md）
- 不是日志采集系统：日志归档永久保留在节点上，管理端不存档、不轮转；需要清理时
  自行删除节点 `logs/` 下的历史批次目录
- 不管理节点上的软件包 / 系统配置：只管理 `services/` 中定义的服务部署物

## 快速开始

### 1. 安装依赖（管理端）

```bash
pip install -r requirements.txt
```

### 2. 配置集群

复制样例并按实际环境修改：

```bash
cp cluster.example.json cluster.json   # Windows: copy cluster.example.json cluster.json
```

`cluster.json` 内容：

```json
{
  "defaults": {
    "username": "root",
    "port": 22,
    "private_key": "~/.ssh/id_rsa",
    "connect_timeout": 10
  },
  "nodes": [
    { "name": "node1", "ip": "192.168.1.11" },
    { "name": "node2", "ip": "192.168.1.12", "port": 2222, "username": "openeuler" }
  ]
}
```

- `defaults` 提供全局默认值，节点内同名字段可覆盖（`name` / `ip` 必填）
- `private_key` 指向管理端私钥文件；若不存在则回退到 ssh-agent / 默认密钥
- `sudo`（默认 false）：普通用户部署时，端口监控等特权操作经 `sudo -n` 提权；节点级可覆盖
- 热重载：WebUI「集群节点」页可确认后重载 `cluster.json`（失败时保留上一份有效配置）

### 3. 启动后端

```bash
python -m webui.backend.main --host 127.0.0.1 --port 8310
```

- 打开 `http://127.0.0.1:8310`（WebUI）或 `http://127.0.0.1:8310/docs`（OpenAPI 文档）
- 需要局域网其他机器（如 Windows PC 的浏览器 / Agent）访问时，改用 `--host 0.0.0.0`
- `--host` / `--port` 也可经环境变量 `HOST` / `PORT` 指定（命令行参数优先）
- 已内置优雅关闭超时（5s）：开着日志/监控页面时 Ctrl+C 也能可靠退出
- 仓库附带构建好的 WebUI（`webui/backend/static/`）；如需修改前端：
  `cd webui/web && npm install && npm run build`（开发调试：`npm run dev`，Vite 代理到 `localhost:8310`）

### 4. 定义服务并创建实例

每个服务一个目录 `services/<服务名>/`，最小可用字段：

```json
{
  "name": "etcd",                             // 必须与目录名一致
  "description": "etcd 集群",
  "nodes": ["node4"],                         // 目标节点白名单：空/缺省 = 全部节点
  "workspace": "/data/services/etcd",         // 必填：各节点部署根目录（所有节点同一路径）
  "start": {
    "script": "start.sh",                     // 服务目录内相对路径
    "log": "etcd.log"                         // 日志文件名（存入 logs/<run_id>/ 下）
  },
  "variables": { "ETCD_PORT": "2379" }        // 默认环境变量，创建实例时可覆盖
}
```

- 完整字段说明（stop / deploy / allow_duplicate_start / hidden）见 `services/example/`
  模板内的 README 与注释
- 新建服务：WebUI「服务管理 → 新建服务」输入名称（自动克隆 example 模板），或手动
  复制 example 目录；`POST /api/services/reload` 全量重扫
- 在服务页「创建实例」（勾选节点、按需覆盖变量，可选立即启动）后，每个 (服务, 节点)
  成为一个**实例**，拥有固定 run_id 与日志目录；实例是后续启动 / 停止 / 重启 / 删除的
  操作单位

首次使用建议从 `services/example/` 克隆一个测试服务，跑通「创建 → 启动 → 看日志 →
停止 → 删除」闭环，再编写正式服务。

## 使用入口

**WebUI 页面**

| 页面 | 功能 |
|---|---|
| 集群节点 | 节点列表、SSH 连通性测试（并发上限 5、结果聚合）、每节点端口监控（监听端口/占用进程/过滤）、端口查询（多节点占用对照）、配置热重载（需确认） |
| 服务管理 | 服务列表（新建=克隆 example 模板）→ 服务子页面：配置编辑（写回 service.json，编辑中禁止操作）、创建实例（变量覆盖表单按服务本地记忆）、实例表（行内启动/重启/停止/删除 + 日志、批量操作） |
| 运行实例 | 全部服务实例总表：多选批量启动/重启/停止/删除，状态含退出码，10s 静默自动刷新；服务配置已删除的实例标注「配置缺失」仍可停止/删除 |
| 日志查看 | 多标签实时日志：每个标签独立会话（服务+节点+批次），WebSocket `tail -F`、多节点合并下载快照、搜索（防抖/高亮/跳转/仅匹配行）、断线自动重连（3s 退避，可关）；标签配置本地持久化 |
| 监控指令 | watch 式指标监视：任意命令 + 间隔 + 多节点，可保存为命名监控项（命令/间隔/节点，所有浏览器共享），整屏替换刷新并保留最近 500 帧历史可逐帧回看；断线自动重连（可关，连续失败暂停） |
| 任务历史 | 任务列表按服务/动作/状态筛选（条件写入 URL）+ 分页，展开查看每个节点子任务结果（PID / run_id / 错误 / 耗时）；任务结束成功/失败均发通知（刷新页面不丢失） |

**REST API（Agent 同口）**：WebUI 与外部脚本/Agent 使用同一套 API，FastAPI 自动生成
OpenAPI 文档（`/docs`）。常用入口（`BASE=http://<管理端>:8310`）：

```bash
curl -s $BASE/api/cluster/nodes                     # 节点列表
curl -s $BASE/api/services                          # 服务定义（模板服务不显示）
curl -s -X POST $BASE/api/tasks -H 'Content-Type: application/json' \
  -d '{"service":"etcd","action":"create","nodes":["node4"],
       "variables":{"ETCD_PORT":"2379"},"auto_start":true}'   # 创建并启动
curl -s $BASE/api/tasks/<task_id>                   # 任务结果（各节点子任务详情）
curl -s $BASE/api/instances                         # 实例与探活状态
curl -s "$BASE/api/logs/services/etcd/nodes/node4/content?run_id=latest&tail=200"  # 读最新日志
websocat "$BASE/api/logs/ws/logs?service=etcd&nodes=node4&run_id=latest"           # 实时日志流
```

任务动作：`deploy`（仅下发文件）/ `create` / `start` / `stop` / `restart` / `delete` /
`clean`（服务级清理）——各动作的状态机门禁语义与实例生命周期详见 `DESIGN.md`。

## 文档导航

| 文档 | 内容 |
|---|---|
| `DESIGN.md` | 系统架构设计说明书：分层架构、各层职责与实现、关键机制、可测性与正确性保障 |
| `docs/UI-DESIGN.md` | UI 设计改进记录：界面交互类需求的背景、方案取舍与实现状态 |
| `services/example/` | service.json 全字段说明与服务模板示例 |
| `webui/backend` docstrings | 各模块职责的一手说明（与 DESIGN.md 分层一一对应） |

## 项目结构

```
├── cluster.json          # 集群配置（唯一真源；cluster.example.json 为模板）
├── services/             # 服务定义（service.json + 脚本）
├── webui/
│   ├── backend/          # FastAPI 后端（config / ssh / deployer / executor / instances / tasks / …）
│   │   └── static/       # 前端构建产物（后端直接托管）
│   ├── web/              # Vue3 + Element Plus 前端源码
│   └── tests/            # 单元测试（pytest）
└── data/                 # 运行时状态（instances.json / tasks.json / …，自动生成）
```

## 测试

```bash
python -m pytest webui/tests -q
```

覆盖配置校验、远程命令构建、实例状态机调和、任务生命周期、清理防护、端口与监控
解析；测试分层与验证策略详见 `DESIGN.md`。
