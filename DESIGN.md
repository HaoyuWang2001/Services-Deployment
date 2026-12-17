# Services-Deployment系统架构设计说明书

> 本文档面向维护者，描述系统的分层架构、每层的组织与实现方式、关键机制设计，
> 以及如何通过测试与验证保证系统的可测性与正确性。使用者视角的入门内容见
> `README.md`。

## 1. 总体架构

### 1.1 分层总览

系统是单管理端进程（FastAPI）经 SSH/SFTP 驱动一组无 agent 节点的**命令构建器 +
状态调和器**。后端代码按依赖方向分层（上层依赖下层，禁止反向）：

```
┌─────────────────────────────────────────────────────────────────┐
│ L5 接口层   routers/（cluster/services/instances/logs/monitors/  │
│             tasks 六域 REST + WS）+ main.py 装配                 │
├─────────────────────────────────────────────────────────────────┤
│ L4 任务层   tasks.py（TaskManager：动作编排、并发子任务、        │
│             状态机门禁、快照解析、失败回滚）                      │
├─────────────────────────────────────────────────────────────────┤
│ L3 实例层   instances.py（InstanceRegistry：注册表、状态机、     │
│             探活调和、瞬态收敛）+ deploy_history.py              │
├─────────────────────────────────────────────────────────────────┤
│ L2 执行层   executor.py（远程命令构建 + 执行：启动 wrapper、      │
│             停止管线、探活、清理）— 纯函数构建，可离线单测        │
├─────────────────────────────────────────────────────────────────┤
│ L1 传输层   ssh.py（SSHPool：每节点一条连接、失效重连）           │
│             deployer.py（SFTP 递归下发 + 可执行位）              │
├─────────────────────────────────────────────────────────────────┤
│ L0 配置层   config.py（cluster.json + service.json 加载校验、    │
│             热重载 last-good、ConfigStore 真源）                 │
├─────────────────────────────────────────────────────────────────┤
│ 节点侧契约：workspace 布局 / run/ 标记文件 / logs/<run_id>/ 归档  │
│ （仅 POSIX shell 语义，无任何本系统常驻组件）                     │
└─────────────────────────────────────────────────────────────────┘
```

辅助模块（横切）：`ws_utils.py`（WebSocket 背压/心跳公共逻辑）、`monitors.py`
（监控项持久化）、`context.py` / `deps.py`（FastAPI 依赖注入装配）、`webui/web/`
（Vue3 前端，与 L5 REST/WS 一一对话）。

### 1.2 一次「创建并启动」的完整生命周期

以 `POST /api/tasks {action: create, auto_start: true}` 为例：

1. **L5** `routers/tasks.py` 校验请求体 → `TaskManager.create()`
2. **L0** `ConfigStore` 提供 ServiceConfig 与 Node（白名单校验在此拒绝越界节点）
3. **L4** 生成 task_id / run_id，任务后台执行：对每个目标节点并发 `_run_subtask`
   （同 (服务,节点) 持 `_start_lock` 串行化）
4. **L3** 校验该 (服务,节点) 无既有实例、节点无「运行中的野进程」→
   `InstanceRegistry.create()` 落库（含变量/参数/停止配置三重冻结快照）
5. **L1** `deployer.deploy_service()` SFTP 下发 `deploy.files`（`~` workspace 先解析）
6. **L2** `executor.build_start_command()` 生成节点侧 wrapper：清上次日志 → 写分隔符 →
   `setsid nohup env K=V bash start.sh` 派发，PID + 进程启动 tick 写 pid 文件
7. **L3→L4** 启动成功后更新实例为 running；任务与子任务状态写 `data/tasks.json`
8. 前端经任务通知 + 实例表轮询（10s）观察结果；日志页开 WS 尾随节点日志

此后每次探活由 L3 的 `refresh()` 驱动：`executor.service_status()` 读 pid 文件 +
进程存活 + `exit_code` 文件，`reconcile()` 纯函数算出展示状态。

## 2. 逐层设计

### 2.1 L0 配置层（`config.py`，316 行）

**职责**：唯一真源。加载并校验 `cluster.json` 与 `services/*/service.json`，
对外提供 `ConfigStore`（`node(name)` / `service(name)` / 全量列表 / 热重载）。

**组织**：

- Pydantic 模型两级建模：`NodeSpec`（原始定义，未设字段为 None）→ `Node`
  （合并 defaults 后的完整节点）；服务同理 `ServiceConfig`（start/stop/deploy/
  variables/hidden/allow_duplicate_start）
- **字符集白名单**先于一切：节点/目录/run_id 用 `TOKEN_RE`，相对脚本路径用
  `REL_PATH_RE`，workspace 用 `WORKSPACE_RE`（仅绝对路径或 `~/` 前缀），变量名用
  `ENV_NAME_RE`。白名单保证下游 `shlex.quote` 组装出的命令不可能夹带 shell 元字符
- `CLUSTER_JSON` / `SERVICES_DIR` / `DATA_DIR` 均可经环境变量重定向（测试隔离的关键）
- **热重载 last-good**：重载失败（JSON 损坏/校验不过）保留上一份有效配置并报错，
  管理端不因配置文件手误而瘫痪

**实现要点**：`save_service_json()` 写回 service.json 前做完整校验（脚本文件存在、
字段合法），失败不落盘；`hidden: true` 的模板服务（example）在列表过滤、接口拒绝启动。

### 2.2 L1 传输层（`ssh.py` 112 行 / `deployer.py` 119 行）

**职责**：把「已构建的命令字符串」送到节点执行，把本地文件送到节点。

**组织**：

- `SSHPool`：每节点一条 asyncssh 连接，多路复用 channel；`run()` 执行失败时丢弃
  连接、重连重试一次（连接失效自愈）；`sftp()` 提供上传通道。日志/监控的**流式**
  WS 会话用独立专用连接（与池隔离，池的重建不影响正在观看的日志流，keepalive 15s）
- `deployer.deploy_service()`：按 `deploy.files`（缺省=服务目录全部文件，service.json
  除外）递归 SFTP 上传；`.sh` 或带可执行位的文件自动 chmod 755；`~` 前缀 workspace
  先经远程 `readlink -f` 解析成绝对路径

**实现要点**：节点名/IP/端口来自 L0 校验过的配置，传输层不再校验；上传原子性不
保证（覆盖写），版本一致性由「每次启动前重新 deploy」保证。

### 2.3 L2 执行层（`executor.py`，580 行）

**职责**：系统最核心的一层——**纯函数式命令构建器**。所有节点侧行为都在这里
定义成「构造一条 shell 命令字符串」的函数，构建与执行彻底分离。

**公共面**：`build_start_command()` / `build_create_dirs_command()` /
`build_kill_stop_command()` / `build_stop_script_command()` / `build_status_command()` /
`build_clean_command()` / `build_ports_command()` / `build_monitor_command()`（构建）+
`start_service()` / `stop_service()` / `service_status()` / `deploy_service()`（执行，
经 SSHPool）+ `parse_status()` / `parse_ports()`（解析）。

**组织与实现要点**：

- **启动**（`build_start_command`）：`cd ws && mkdir -p logs/<run_id> run` → 清空上
  一次会话的 exit_code/cleanup_code/日志 → 写「实例启动」分隔符与启动提示行（含
  参数与变量个数，**不含变量值**）→ `setsid nohup env SD_RUN_ID=... K=V... bash -c
  'start.sh; rc=$?; 写 exit_code; [配置了 stop.script 时自然退出后自动执行 stop.sh]'
  >> log 2>&1 &` → PID + `/proc/<pid>/stat` 的启动 tick 写 pid 文件。三重设计意图：
  ① `setsid` 使服务进程树独立进程组，`$!` 即组长，停止时**整组**清除（脚本不 exec
  真实服务也能可靠停止）；② SD_RUN_ID + 变量快照注入，供 stop.sh 精确定位本实例
  启动的资源（如按 token 杀自己的编译进程）；③ 退出码双写（`exit_code` 最近一次 +
  `exit_codes.log` 历史），`tail -F` 式日志在节点侧聚合一切
- **停止管线**（`build_kill_stop_command`，与 stop.sh 严格分工）：指纹校验防误杀 →
  整组 SIGTERM → 轮询等待（stop.timeout 秒）→ SIGKILL → 复验。输出机器可读标记：
  `STOPPED/LEGACY/PIDREUSED/STOPFAIL/NOPIDFILE/NOWS`。**防 PID 复用**：pid 文件存
  (pid, tick)，tick 取自 `/proc/<pid>/stat` 第 20 字段（进程启动时刻）——PID 被复用
  时 tick 必变，宁可拒绝停止也不误杀
- **探活**（`build_status_command` + `parse_status`）：读 pid 文件 + 组存活 + 日志
  目录里的 exit_code + `run/deploy.status` 心跳，产出 running/dead/legacy/reused/
  nopidfile/nows 原始状态；`shlex.quote` 全覆盖，`~/` workspace 不加引号（需展开）
- **服务级清理**（`build_clean_command`）：逐目录三重防护——非本系统目录（无
  `logs//run/` 标记）`SKIP` 拒删；残留 pid 且进程存活 `REFUSE`；不存在 `MISSING`
  视为已清理。每目录输出执行回显，任务详情即清理日志

### 2.4 L3 实例层（`instances.py` 363 行 / `deploy_history.py`）

**职责**：管理「实例」——(服务, 节点) 粒度的运行记录；把注册表持久状态与节点
探活事实**调和**成对用户展示的单一状态。

**组织**：

- `Instance` 记录三类冻结快照：`variables`（默认+覆盖合并的完整变量表）、`args`
  （静态+追加的完整参数表）、停止配置（workspace/stop_script/stop_timeout/log_file，
  服务删除后仍能停止/删除实例的依据）；`as_service_config()` 可从快照重建停止所需
  的 ServiceConfig
- **状态机**（注册表持久态）：`created → starting → running → (自行退出: exited) →
  stopping → stopped → deleting → 移除`；瞬态集合 `{starting, stopping, deleting}`，
  **TTL 600s**：后端崩溃遗留的瞬态卡死，探活时按节点事实收敛（进程活着→running、
  已退出→exited、deleting→补完注销），也有手动「解除」入口
- **reconcile 纯函数**：注册态 + 探活结果 + 部署心跳 → 展示状态（notdeployed/
  created/starting/running/deploying/degraded/stopping/stopped/deleting/completed/
  abnormal/legacy/reused）。规则要点：探活 running 优先于注册态（外部手动重启也能
  识别）；`deploy.status=STARTING/DEGRADED` 派生「部署中/异常中」（服务脚本自愿
  写心跳，不写则行为与旧版一致）；dead + exit_code=0 → completed(0)，非零/无码 →
  abnormal（**不自动清理**，须先停止归一）
- 展示状态的**操作门禁集合**：`CAN_START / CAN_STOP / CAN_RESTART / CAN_DELETE`
  集中定义（如仅 running/abnormal/degraded/deploying 可停止；异常态必须先停止归一
  才能启动/删除——避免「异常态下直接重启」掩盖故障现场）
- `cleanup_display()`：与主状态**解耦**的清理状态列（none/running/ok/failed:N/
  killfail/unclean/notneeded），数据源为节点 `cleanup_code` + 手动停止结果；
  仅展示不影响门禁
- `deploy_history.py`：记录每个 (服务,节点) 曾部署过的全部 workspace，服务级
  「清理」靠它覆盖换目录后的旧目录，避免孤儿目录永远得不到清理

**实现要点**：注册表持久化到 `data/instances.json`，每次变更即写（小文件原子写）；
旧实例兼容（字段缺失=历史版本创建）在 reconcile/refresh 路径懒补齐。

### 2.5 L4 任务层（`tasks.py`，613 行）

**职责**：把 7 种动作（deploy/create/start/stop/restart/delete/clean）编排成
「一次任务 = N 节点并发子任务」，是状态机门禁与快照语义的唯一执行者。

**组织**：

- `TaskManager`：validate（动作/节点/变量名/白名单）→ `Task` 落库（`data/tasks.json`）
  → 后台 `_execute` → `asyncio.gather(return_exceptions=True)` 并发各节点
  `_run_subtask`。**同 (服务,节点) 的操作经 `_start_lock` 串行**，跨任务不并发踩踏
- 每个动作分支内部 = 门禁检查（reconcile 出展示态 → CAN_XXX 集合判断 → 拒绝时带
  引导文案）→ 执行（调 L2/L1）→ 注册表状态推进。**子任务异常必须上报**（early
  return 的路径不吞异常），这是 `gather(return_exceptions=True)` 语义下防止
  「永远 running」的关键
- **stop 分支**：状态先置 stopping（瞬态）→ `executor.stop_service()`（kill 管线 +
  stop.sh 注入快照变量）→ 失败走 `_rollback_failed_stop()`（把实例回滚到 running/
  exited，绝不遗留「停止中」卡死）→ 成功置 stopped
- **restart = 链接停止→启动**：完整停止管线成功后才启动（同 run_id 续写日志）；
  停止失败中止并如实报错。**delete 对运行中实例 = 链接停止→注销**，停止异常则
  删除中止、实例保留可重试
- **快照解析**：`_resolve_launch_vars()`（快照优先：实例有快照→原样沿用，显式
  携带 variables→merge 并更新快照；无快照旧实例→当前 service 默认直至显式冻结）；
  `_resolve_launch_args()` 同语义但 args 是**替换**不是合并
- **启动成功才落库快照**：失败时实例保持原快照，与状态回滚哲学一致
- 任务/子任务支持进度查询（前端任务页轮询 + 通知），`_recover_interrupted_work()`
  启动时把上次崩溃遗留的 running 任务标记为失败——不假装完成

### 2.6 L5 接口层（`routers/` 六域 + `main.py`）

**职责**：HTTP/WS 端点，薄壳——鉴权（无）、参数校验（Pydantic）、调 L4/L3、
统一 JSON 错误格式。

**组织**（域划分与前端页面一一对应）：

| 域 | 端点域 | 要点 |
|---|---|---|
| cluster | `/api/cluster/*` | 节点列表/连通性测试（并发上限 5）/端口查询/热重载 |
| services | `/api/services/*` | 列表/新建（克隆模板）/编辑（写回 service.json）/reload/清理历史 |
| instances | `/api/instances` | 探活总表（含清理状态列、配置缺失标注、强制移除 unknown 节点实例） |
| tasks | `/api/tasks` | 动作创建与查询（见 2.5） |
| logs | `/api/logs/*` | 批次列表/尾部读取/下载快照 + `ws/logs` 实时流（独立 SSH 连接） |
| monitors | `/api/monitors` | 命名监控项 CRUD + `ws/monitor` 周期执行流 |

**实现要点**：WS 两类（日志流、监控流）复用 `ws_utils.py` 的背压与断线检测；
`sudo` 前缀命令自动改写 `sudo -n`（无免密时快速失败而非挂死）；静态前端由
`backend/static/` 直接托管。

### 2.7 前端（`webui/web/`，Vue3 + Element Plus）

**组织**：`views/` 六页与 L5 六域一一对应；`api.js` 统一封装 REST + 任务通知
（SSE 轮询降级）；`instanceStatus.js` 集中状态→标签/颜色/门禁文案（与后端门禁
集合保持同一张语义表）；变量覆盖/启动参数/日志标签等用户状态按服务存
localStorage（跨访问保留）。构建产物提交仓库（`backend/static/`），修改前端需
`npm run build` 重建。

UI 交互类改进的需求记录流程见 `docs/UI-DESIGN.md`。

### 2.8 节点侧契约（无代码，只有约定）

系统在节点上只产生以下结构（workspace 根目录内）：

```
<data/services/etcd>/
├── start.sh …             # 下发的服务文件（deploy.files）
├── logs/<run_id>/etcd.log # 每次启动独立归档；<run_id> = 创建时间戳
│   ├── exit_code          # 最近一次退出码（start.sh 自然退出时写入）
│   ├── exit_codes.log     # 历史退出码（时间 + 码）
│   ├── cleanup_code       # 最近一次 stop.sh 退出码（自动/手动双写）
│   └── cleanup_codes.log  # 历史清理退出码
└── run/
    ├── etcd.pid           # "pid tick" 两字段：组长 PID + /proc/<pid>/stat 启动指纹
    └── deploy.status      # 服务脚本自愿写入的心跳（STARTING/READY/DEGRADED|原因）
```

契约要点：服务脚本**不需要**知道本系统的存在，但遵循少量约定可获得更强语义——
写 `run/deploy.status` 心跳得到「部署中/异常中」状态与容忍式启动监测；读取
`SD_RUN_ID` 环境变量实现按实例粒度的精确清理（stop.sh 内绝不按进程名误杀他人进程）；
日志与退出码文件由启动 wrapper 维护，脚本无需操心。

## 3. 关键机制设计

### 3.1 变量与参数的冻结快照

**问题**：创建实例后 service.json 的默认变量被修改（升级/他人改动），已建实例
启动时用哪套值？启动语义要求可复现。

**方案**：创建实例时把「service.json 默认 + 用户覆盖」合并成完整快照落库；后续
启动/重启**原样沿用**；显式携带 variables 的启动 merge 更新快照（args 则整体替换，
需传完整参数表）。升级前的旧实例无快照→沿用当前默认直至某次显式携带后冻结。
停止/删除时快照原样注入 stop.sh（`SD_RUN_ID` 一并注入），保证清理脚本看到的
环境与启动时一致。

**取舍**：合并而非引用（快照自包含，服务删除后仍可停止）；代价是改默认值不
影响存量实例——语义明确：**要新值就显式携带或重建实例**。

### 3.2 停止的两级语义：系统 kill + 应用清理

**问题**：既要把进程彻底停干净（含孤儿子进程、不 exec 真实服务的包装脚本），
又不能让应用清理逻辑（拆除集群、删容器）被进程终止打断。

**方案**：停止 = ①系统级整组终止（指纹校验 → SIGTERM → 等待 → SIGKILL → 复验，
严格验证，未杀干净报 STOPFAIL 而非假成功）→ ②stop.sh 应用清理（注入快照变量，
幂等；start.sh 自然退出后被 wrapper 自动执行；被停止/杀死路径不自动执行——
进程都没了执行清理脚本可能不安全，由显式「停止」走全管线）。
stop.sh **只做应用清理**，绝不 kill 进程（kill 是系统职责）。

**防误杀三防线**：PID 指纹（tick 变化 → PIDREUSED 拒绝）、旧格式 pid 文件
（LEGACY 提示手动处理）、组长死但组内残留（跳过指纹直接整组清剿）。

### 3.3 状态机的门禁与自愈

- **严格流转**：每个操作对展示状态有明确允许集合（CAN_XXX），越界拒绝并给
  引导文案——异常态必须先「停止」归一才能启动/删除，防止掩盖故障现场
- **瞬态 TTL 收敛**：starting/stopping/deleting 超 600s（后端中断遗留）自动按
  节点事实收敛，deleting 直接补完注销；另有手动「解除」
- **探活优先于注册表**：识别外部手动重启（running）、pid 文件被删（abnormal）、
  workspace 被删（notdeployed）
- **后端崩溃一致性**：任务启动时 `_recover_interrupted_work()` 把遗留 running
  任务标记失败（不假装完成）；实例状态由探活调和恢复；注册表损坏时「配置缺失」
  实例可强制移除

### 3.4 服务级清理的三重防护与部署历史

`rm -rf` 不可逆，防护全在命令构建层：只删部署历史登记过的目录 + 现场校验
`logs//run/` 系统标记（SKIP 拒删非本系统目录）+ pid 存活检查（REFUSE）。
部署历史（`data/deploy_history.json`）记录所有曾用 workspace，换目录后旧目录
仍可被清理覆盖。

### 3.5 日志体系

节点侧单写多读：start wrapper 是唯一写入者（清空、分隔符、续写追加），管理端
只读（HTTP 尾部读取 / WS `tail -F` / 下载快照）。批次目录 `logs/<run_id>/`
结构上杜绝覆盖与续写混淆；同一 run_id 重启写「实例启动」分隔符区分会话；
退出码/清理码文件与日志同目录，日志页一并展示。

## 4. 可测性与正确性保障

### 4.1 设计上的可测性来源

1. **命令构建纯函数化**（L2 核心决策）：`build_*` 函数不碰网络，输入 ServiceConfig
   + 参数、输出 shell 字符串——**无需 SSH/节点即可穷举验证**命令正确性（引用、
   路径、转义、防护逻辑全在字符串里可见）
2. **状态调和纯函数化**：`reconcile()` / `cleanup_display()` 表驱动，注册态 ×
   探活结果 × 心跳的组合可全枚举
3. **依赖全部可注入**：L0 路径经环境变量重定向（每个测试独立 config/data 目录）；
   L4 的 executor 函数可 monkeypatch（FakePool / fake_status / fake_stop）；
   FastAPI 层经依赖注入替换池与注册表
4. **解析器独立**：`parse_status()` / `parse_ports()` / `parse_archives()` 接受
   字符串输入，节点输出格式回归可用样本字符串固化

### 4.2 测试组织（`webui/tests/`，pytest，103 用例 / 8 文件）

| 文件 | 覆盖层 | 主题 |
|---|---|---|
| `test_config.py`（20） | L0 | cluster/service 加载校验、defaults 合并、非法 JSON、写回 service.json roundtrip、热重载 last-good |
| `test_executor.py`（27） | L2 | 各 build_* 命令构建（引用/防护/标记）、parse_status/parse_ports、FakePool 上的 start/stop 执行语义 |
| `test_states.py`（9） | L3 | reconcile 全组合、门禁集合、清理状态列取值 |
| `test_lifecycle.py`（27） | L4 | 任务生命周期：创建/启动/停止/重启/删除全链（monkeypatch executor）、瞬态回滚、崩溃恢复、快照解析（vars/args 旧实例回退）、删除链接停止 |
| `test_clean.py`（4） | L2/L4 | 清理命令三重防护、目录登记与补录 |
| `test_monitors.py`（7） | 横切 | 监控项 CRUD、字段校验、sudo 改写 |
| `test_ports.py`（7） | L2/L5 | 端口解析（各 ss 输出形态）、命令构建 |
| `test_perm_hint.py`（2） | L5 | 权限类错误提示（sudoers 引导） |

**命名即分层**：测试文件按被测模块命名，改哪层跑哪个文件即可（`pytest webui/tests/test_states.py -q`）。

### 4.3 正确性的分层验证策略

- **配置正确性**（L0）：校验规则与热重载直接断言；service.json 写回 roundtrip
  保证「读出的=写回的」
- **命令正确性**（L2）：对 build_* 输出做**结构性断言**——含 shlex 引用后的路径、
  防护分支齐全（SKIP/REFUSE/MISSING 三标记都出现）、超时参数代入；这类测试是
  「节点侧行为的规格说明书」
- **状态正确性**（L3/L4）：reconcile 表驱动全枚举 + 生命周期测试用 fake executor
  驱动真实 TaskManager/Registry，验证门禁、回滚、快照、崩溃恢复的**顺序与副作用**
  （如「停止失败必须回滚到 running」这类不变式）
- **解析正确性**：节点输出样本（含空/畸形/缺进程信息）固化进测试，防 openEuler
  工具版本差异引入回归
- **前端**：状态标签/门禁文案集中在 `instanceStatus.js`（与后门禁同一张表），
  静态检查 + 构建验证（`npm run build` 需用户确认后执行）
- **服务脚本**：仓库内 `.sh` 逐个 `bash -n` 语法门禁；语义验证走真机 e2e
  （创建→启动→看日志→停止→删除闭环，人工按 README 流程执行）

### 4.4 未覆盖与边界

- 无性能/压力测试（管理端单进程，节点操作天然串行受 `_start_lock` 约束）
- WS 层仅测公共工具与解析，流式行为靠人工验证
- e2e 无自动化：需要真实集群，按 4.3 末条人工执行；`webui/backend/static/` 产物
  与 `web/` 源码一致性由构建流程保证

## 5. 术语表

| 术语 | 含义 |
|---|---|
| 管理端 | 运行本后端进程的机器（Windows/Linux），唯一需要 Python 的地方 |
| 节点 | 被 SSH 纳管的 openEuler aarch64 机器，仅需 bash |
| 服务 | `services/<名>/` 里的模板：service.json + 脚本集合 |
| 实例 | (服务, 节点) 的运行记录，操作单位；创建后获得固定 run_id |
| run_id | 创建实例时的时间戳编号，兼作日志批次目录名 |
| 快照 | 实例创建时冻结的变量/参数/停止配置，启动与停止的原样注入依据 |
| workspace | 服务在某节点上的部署根目录（所有节点同一路径） |
| 瞬态 | starting/stopping/deleting 三态；600s TTL 后按节点事实自动收敛 |
| 指纹（tick） | `/proc/<pid>/stat` 的进程启动字段，与 PID 一起防 PID 复用误杀 |
| 心跳 | 服务脚本自愿写的 `run/deploy.status`，派生「部署中/异常中」 |
| LEGACY | 升级前启动的旧格式 pid 文件实例，需手动清理 |
| 部署历史 | (服务,节点) 曾用过的全部 workspace 登记，服务级清理的依据 |
