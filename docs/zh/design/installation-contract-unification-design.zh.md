# OpenAN 安装体系统一契约架构变更设计

[English](../../en/design/installation-contract-unification-design.en.md) | 中文

## 1. 背景与问题

OpenAN 当前提供多种安装方法，覆盖不同部署目标与 artifact 获取方式：

| 安装方法 | 入口 | 部署目标 | Artifact 来源 | 配置输入 |
|---|---|---|---|---|
| `binary/one-click` | `install.sh` / `uninstall.sh` | 本机二进制/systemd/nginx/本机数据库 | 在线下载/本地构建 | literal `config.env` + flags |
| `binary/offline-install` | `install.sh` / `uninstall.sh` | 本机二进制/systemd/nginx/本机数据库 | 离线包 | literal `config.env` + flags |
| `containerized/online-install` | `install.sh` + `configure.py` | Kubernetes/Helm | 在线镜像/Chart/源包 | 交互向导 + `deployment.generated.json` |
| `containerized/offline-install` | `scripts/install.sh` + bundle | Kubernetes/Helm | 离线 bundle/本地镜像 | `config.env` + bundle |
| `containerized/offline-install-compose` | Compose 入口脚本 | 单机 Docker Compose | 离线 Compose bundle | `config.env` + Compose values |

这些入口长期独立演化，导致：

- 动作语义不一致：online 可自动重新配置，offline 某些字段需手工删除 Secret；安装/重配/保持/清空/清理边界不同。
- 参数模型不一致：同名概念使用不同 key、不同默认值、不同优先级；部分 target 专属参数混入通用配置。
- 入口与行为耦合：Bash 脚本、Python 向导、Chart/Compose 渲染各自包含默认值和校验逻辑，新增能力需要在多处同步。
- 生命周期不一致：资源所有权、迁移、Pod/容器/服务滚动、回滚保留、显式清理和默认卸载策略不统一。
- 验证不可复用：缺少跨入口契约测试和旧行为 golden 基线，架构重构容易引入不易察觉的回归。
- 安全边界不统一：密钥在 values/env/日志/临时文件/handoff/子进程环境中的处理规则因入口而异。

LLM 配置语义统一改造已经验证了“共享契约核心 + 显式领域适配 + 迁移/退役/显式清理”的模式。本设计将该模式推广到整个安装体系。

## 2. 目标与非目标

### 2.1 目标

1. 建立跨 `binary/containerized`、`online/offline`、`Kubernetes/binary/Compose` 的统一安装契约内核。
2. 统一配置 schema、CLI/动作语义、交互/非交互边界、校验和输出/退出码。
3. 将物理部署差异收敛到 target adapter，将 artifact 获取差异收敛到 artifact provider。
4. 保留旧入口的兼容适配能力，支持 golden 基线、shadow 对比、分阶段切换与可回退。
5. 统一资源所有权、迁移、回滚、deprecated 保留、显式清理和卸载边界。
6. 建立安全、可测试、可审计的跨入口契约测试矩阵。

### 2.2 非目标

- 不要求 binary、Kubernetes、Compose 使用相同的底层工具或完全相同的资源名称/目录布局。
- 不改变业务服务协议、认证模型、镜像内部实现或数据 schema。
- 不引入集中式控制面/远程安装服务；安装器仍是本地/CI 可执行工具。
- 不在本次架构设计中重新定义 LLM 等领域规则；领域规则复用已有共享契约并作为 canonical schema 的能力域。
- 不承诺删除旧入口逻辑前所有历史行为字节级不变；承诺的是可观察契约语义在兼容窗口内等价。

## 3. 目标架构

### 3.1 分层架构

```mermaid
graph TB
    subgraph "入口层（薄 wrapper）"
        B1[binary/one-click install.sh]
        B2[binary/offline-install install.sh]
        C1[containerized/online-install install.sh / configure.py]
        C2[containerized/offline-install scripts/install.sh]
        C3[containerized/offline-install-compose entry]
    end

    subgraph "统一契约核心 installer core"
        CLI[CLI / 动作状态机 / plan-apply]
        CFG[Canonical 配置加载、兼容适配、校验、优先级]
        LIFE[所有权 / 迁移 / 退役 / cleanup / 输出 / 退出码]
        DOMAIN[领域契约模块: LLM/database/TLS/security...]
    end

    subgraph "Artifact Providers"
        ON[online provider: 远端解析/下载/版本/回退]
        OFF[offline provider: bundle/SHA/架构/内置工具]
    end

    subgraph "Target Adapters"
        K8S[kubernetes adapter: Helm/Chart/K8s 资源]
        BIN[binary adapter: systemd/nginx/本机数据库/文件]
        CMP[compose adapter: Compose project/container/volume]
    end

    B1 & B2 & C1 & C2 & C3 --> CLI
    CLI --> CFG
    CLI --> LIFE
    CLI --> DOMAIN
    CLI --> ON & OFF
    CLI --> K8S & BIN & CMP
```

### 3.2 职责边界

| 层 | 职责 | 禁止事项 |
|---|---|---|
| 入口 wrapper | 最小 bootstrap、解析入口专属参数、调用核心 | 不定义默认值/校验规则/业务领域语义；不直接实现资源生命周期 |
| 契约核心 | canonical 配置、动作状态机、plan/apply、状态/输出、兼容适配、领域规则 | 不直接实现 target 物理资源细节 |
| Artifact provider | 解析逻辑 artifact 为来源/版本/完整性/位置计划 | 不改变配置/动作/生命周期语义；不以在线/离线分支影响 target adapter |
| Target adapter | 能力声明、物理资源映射、渲染预检、apply/verify/status/rollback/uninstall/cleanup | 不重新解释配置/默认值；不执行未声明能力；不绕过核心门禁直接写入 |
| 领域模块 | 统一特定领域（如 LLM Secret/revision/values）语义 | 不按入口复制不同规则 |

### 3.3 关键原则

1. **统一契约、适配实现**：统一动作、参数、生命周期、安全与输出行为；target 只决定物理资源形态。
2. **Artifact 正交**：online/offline 仅是获取方式，不改变配置解析、资源更新、回滚/清理语义。
3. **Plan 与 Apply 分离**：所有校验、渲染、ownership 预检在 plan 阶段完成；apply 只执行已通过验证的计划。
4. **显式兼容与弃用**：旧入口/旧配置通过兼容 adapter 转换，无法映射则 fail-closed。
5. **不可破坏保证优先**：数据、非 LLM 凭证、端口/TLS/认证语义和旧部署可用性是切换前阻断项。

## 4. Canonical 配置模型

### 4.1 配置域

配置 schema 带版本，包含以下稳定域：

| 域 | 内容 |
|---|---|
| `target` | 部署目标选择（binary/kubernetes/compose）、target 专属字段（namespace/release、install_dir/systemd、Compose project/ports 等） |
| `components` | 组件选择（registry/orchestration/frontend）、版本/tag/digest、镜像源、构建/artifact 选项 |
| `database` | 内置/外部数据库类型、连接信息、凭证 Secret 引用、存储/PV 配置、内置数据库尺寸 |
| `llm` | chat/embed/rerank/A2AT、模型/URL、专用 Secret 引用/revision、迁移/清理策略 |
| `network/tls` | 公共入口、绑定地址/端口、HTTP/HTTPS、证书/CA 引用、代理/ingress/nginx 配置 |
| `storage` | 运行时/持久化存储、volume/PVC/目录、存储类、保留策略 |
| `auth/signing` | 管理员初始化凭证引用、认证模式、签名/信任材料引用、集成 token |
| `lifecycle` | 默认保留、升级/迁移策略、显式 cleanup/purge、状态/所有权记录 |

Target 专属字段必须放在对应 target 域；不支持的能力/字段在写前 fail-closed。

### 4.2 优先级与校验

- 统一优先级：`显式 CLI 参数 > 配置文件 > schema 默认值`。
- 写前校验：类型、范围、枚举、条件必填、字段互斥、target 能力矩阵、artifact 可用性、渲染与 ownership 预检。
- 错误必须指出字段路径、原因和修复建议；未知字段/不支持字段拒绝，不静默忽略。

### 4.3 输入与解析结果分离

- 用户输入（旧 `config.env`、`deployment.generated.json`、Helm values、Compose env 等）由入口/兼容 adapter 解析。
- 核心生成 canonical 配置和 resolved plan；plan 是确定性、可比较、可 dry-run 的数据结构。
- 生成物（values/plan/status summary）只包含非秘密字段或 Secret 引用；明文密钥不落盘。
- 旧配置 key/参数通过显式兼容映射转换，并输出弃用提示；无法映射的语义 fail-closed。

### 4.4 密钥模型

- 配置 schema 区分 Secret 引用与密钥输入；密钥通过受保护输入/独立 Secret 机制提供。
- 含密钥配置文件权限必须满足安全要求；读取/处理过程不得打印密钥。
- 生成的 values、plan、handoff、日志、错误摘要不得包含明文密钥。
- 跨 target 共享同一密钥处理语义，target adapter 不得自行弱化。

## 5. CLI 与动作契约

### 5.1 动作模型

所有入口统一支持并语义一致：

| 动作 | 语义 |
|---|---|
| `install` | 首次安装或幂等重跑；按 plan 创建/更新资源，保留契约规定的数据和凭证 |
| `reconfigure` | 根据新配置更新已安装目标；与 install 共用 plan/apply 语义 |
| `upgrade` | 版本/artifact 升级；保留旧版本回滚所需资源，失败保持旧版本可用 |
| `migrate` | 旧布局/旧配置/所有权一次性迁移；支持 dry-run/handoff/校验/回滚 |
| `status` | 输出目标状态、版本、资源归属和保留项摘要（非秘密） |
| `verify` | 验证实际健康、版本/配置一致性、资源归属和持久化引用；不一致非零退出 |
| `uninstall` | 默认移除应用并按契约保留数据/凭证；明确列出保留项 |
| `cleanup` | 显式清理 deprecated 自有资源；支持 dry-run；明确清理后回滚边界 |

### 5.2 统一入口参数语义

通用概念统一为：`--config <file>`、`--target <kubernetes|binary|compose>`、`--mode <interactive|noninteractive>`、`--dry-run`、`--keep-data|--purge`、`--cleanup-legacy`、`--values`/target values 输入、`--yes`/确认语义、`--help`。具体旧 flag 由兼容 adapter 映射，不能部分入口保留冲突语义。

### 5.3 交互与非交互

- 交互只负责收集输入和确认；校验、计划、执行与退出码与非交互共享同一路径。
- 非交互模式禁止等待终端输入；缺少必填项或非法值立即失败且零副作用。
- `--dry-run` 与真实执行共用 plan 校验路径，必须准确反映会发生的动作/资源变化。

### 5.4 输出与退出码

- 统一输出步骤/状态、计划/变更摘要、保留/清理清单、下一步命令与修复建议。
- 退出码统一区分成功、参数/配置校验失败、运行时/目标操作失败、用户取消/未满足条件等类别。
- 日志/摘要/错误统一脱敏，不含密钥值。

## 6. Target Adapter 契约

每个 adapter 必须声明：

- target 名称、支持的能力矩阵、专属字段与已知限制；
- `validate/config-mapping/render/preflight/apply/status/verify/rollback/uninstall/cleanup` 能力；
- 物理资源的所有权识别与状态记录方式；
- 不支持组合的明确错误；
- 与核心共享的 domain 模块集成（如 LLM、database、TLS、security）。

### 6.1 Kubernetes / Helm adapter

- Canonical 配置映射到 Chart/values；Chart 是 K8s 资源声明式事实源。
- 写前执行真实 `helm lint/template`、Helm ownership、安装器 Secret ownership、ConfigMap 冲突预检。
- 资源命名/所有权按 namespace/release/installer 作用域；非本 release/安装器资源拒绝接管。
- 生命周期通过 Helm install/upgrade/wait、verify、helm rollback、显式 cleanup/uninstall 实现；旧资源保留 deprecated 直至显式清理。
- 存储/网络/TLS/数据库/LLM 组合校验写前 fail-closed；单实例/资源约束明确报错。
- `status/verify` 检查 release 状态、Pod 就绪、关键服务健康、配置/schema/版本/归属，不泄露 Secret。

### 6.2 Binary adapter

- Canonical 配置映射到本机目录、服务单元（systemd 或受支持的非 systemd 模式）、nginx、venv、本机数据库文件/包。
- 写前检查 OS/架构、root/sudo、工具、端口、目录/文件冲突、已有服务/资源所有权；失败零副作用，不杀死无关进程。
- 幂等重跑复用数据/密钥，生成配置与密钥分离且权限安全；安装状态/所有权记录可追踪、可审计。
- `status/verify` 检查服务状态、端口/健康、配置/版本/归属；`uninstall` 默认保留数据/配置/PKI，显式 `purge` 仅清理自有数据/包/仓库配置并说明回滚边界。

### 6.3 Compose adapter

- Canonical 配置映射到明确 Compose project name、compose 文件、环境/密钥文件、容器/network/volume 与端口。
- 写前执行配置 schema/Compose 渲染、镜像/artifact 可用性、端口/路径/volume 冲突预检；密钥不写入普通 Compose 文件/日志。
- 生命周期使用 Compose project 隔离与幂等 up/recreate/status/verify/uninstall；升级保留数据 volume；失败保留旧版本可用；清理仅作用于本 project 自有资源。
- `status/verify` 检查容器/健康/端口/配置/版本/归属；不误操作同主机其他 Compose 项目。

## 7. Artifact Source

### 7.1 统一 Artifact Plan

逻辑 artifact 标识包含组件、版本/tag、可选 digest、目标平台架构。Provider 解析结果包含来源类型（online/offline）、实际版本、位置、完整性/架构验证状态、所需工具/镜像信息；target adapter 只消费已解析 artifact plan。

### 7.2 Online Provider

- 从声明源获取组件/镜像/Chart/清单；支持明确超时/重试和显式版本回退（回退必须记录/报告）。
- 获取失败必须在目标环境副作用前失败；不得静默改变版本或回退到未声明源。

### 7.3 Offline Provider

- 只使用 bundle/本地镜像/本地工具；写前校验 bundle 完整性（校验和）、必需文件、目标架构、工具链可用性。
- 缺失/损坏/架构不匹配 fail-closed，不尝试静默联网补全。
- 优先使用 bundle 内工具（kubectl/helm/crane/镜像/共享 Python 模块）并通过解析路径传递给共享模块与子进程。

## 8. 生命周期、所有权、迁移、回滚与清理

### 8.1 统一所有权

- 每个目标定义可被核心理解的自有资源标识（K8s labels/annotations/Helm metadata；binary 安装清单/状态文件；Compose project labels/配置记录）。
- 非自有资源冲突拒绝覆盖；旧类型/旧标签通过一次性迁移显式转换。
- 新资源只写当前统一所有权元数据；旧兼容逻辑仅存在于迁移适配器。

### 8.2 迁移与退役

- 迁移命令支持 dry-run、handoff/状态记录、失败回滚、重复运行幂等。
- 旧资源升级成功后标记 deprecated 并保留，不默认删除；失败不破坏旧版本。
- 无法映射的旧语义 fail-closed 并给出可执行迁移引导。

### 8.3 回滚与显式清理

- 默认升级/重配不删除回滚所需旧资源；显式 cleanup 按作用域（target/namespace/release/installer/project）仅删除 deprecated 自有资源，支持 dry-run。
- cleanup 后回滚到引用被删资源版本不再支持，必须在输出和文档中明确提示。
- 默认 uninstall 保留数据/凭证/PKI；显式 purge/清理需要确认并列出删除/保留清单。

## 9. 安全设计

1. 密钥值只在内存和受控通道（如 kubectl stdin、受保护输入、受权限文件）流转，不进入 argv、日志、错误、values、handoff 或不必要的临时文件。
2. 含密钥配置文件强制安全权限；核心在加载前校验并脱敏错误。
3. 子进程环境剥离密码/Token/Secret/API Key；共享模块工具调用使用显式解析路径与受控环境。
4. 生成物只包含非秘密配置/引用；handoff/状态文件原子写入、权限安全、拒绝符号链接/非普通文件（按平台支持）。
5. 清理/迁移/卸载按所有权校验，不删除外部/其他 release/project 资源；失败只告警或回滚，不掩盖原始错误。
6. 集群/RBAC/容器权限由目标环境授权控制，安装器不扩大权限或绕过认证/授权。

## 10. 验证与发布保障

### 10.1 Golden 基线

- 对 5 个入口采集规范化 golden/characterization 基线：help/flags、退出码、配置解析/默认值、artifact 计划、渲染资源/文件/服务/端口、生命周期/清理清单和关键输出。
- 比较基于规范化语义（忽略时间戳/UID/顺序等非语义差异），禁止仅做脆弱字符串断言。
- 旧行为差异必须显式解释并录入经评审差异白名单。

### 10.2 Shadow 与兼容切换

- 内部采用 `legacy` / `shadow` / `core` 模式：shadow 对同一输入并发生成旧/新计划/渲染但不改目标环境，差异阻断；legacy 可回退。
- 旧入口 flags/config 通过兼容 adapter 映射；无法映射 fail-closed。新旧入口不得各自维护独立默认值/校验逻辑。
- 按 target/入口分阶段切换，保留旧路径与回退能力直到兼容窗口结束和弃用清理完成。

### 10.3 契约与故障注入测试

- 跨入口 conformance 矩阵覆盖动作、参数优先级、交互/非交互等价、未知/不支持字段、失败零副作用、幂等、回滚/清理/卸载、密钥脱敏和退出码。
- 使用真实 Helm/Compose/系统服务/集群 fixture；准备旧版本安装夹具验证升级、迁移、数据/非 LLM 凭证保留与回滚。
- 故障注入覆盖渲染失败、artifact 缺失/损坏、权限/RBAC 拒绝、网络超时、资源/端口/文件冲突、服务/容器启动失败、磁盘/路径错误。
- 每个 target 设置 exit criteria，未通过不得切换默认路径或删除旧入口。

### 10.4 P0 不破坏清单

- 旧安装可升级/重跑/回滚；数据库/PVC/volume/目录不丢失。
- 非 LLM 凭证不被意外修改或重置；端口/TLS/认证语义不变。
- 渲染/预检/权限失败零副作用；非自有资源不被覆盖/删除。
- 密钥不泄露到日志/values/handoff/temp/argv/无关子进程。
- cleanup/uninstall 作用域与回滚边界可预测且输出可审计。

## 11. 分阶段实施与回滚

1. **现状矩阵与基线**：盘点 5 个入口，采集 golden 基线和 target capability 矩阵，补契约测试映射现有行为。
2. **核心与兼容适配**：实现 canonical schema、配置兼容、动作状态机、plan/apply/status/verify、legacy/shadow/core 机制与核心测试；现有入口行为保持不变。
3. **Containerized Kubernetes 收敛**：online/offline 共用 Kubernetes adapter + artifact provider，保留旧 flags/config 兼容；完成真实 Helm/集群升级/回滚/迁移验收。
4. **Binary 收敛**：`binary/one-click` 与 `binary/offline-install` 共用 binary adapter；验证旧 config.env、systemd/nginx/数据库/卸载/purge、数据保留和发行版兼容。
5. **Compose 收敛**：`offline-install-compose` 接入 Compose adapter；验证旧配置适配、项目隔离、volume 生命周期、失败保留和清理边界。
6. **弃用收尾**：清理入口重复逻辑，按版本窗口移除旧参数/兼容代码；更新统一用户指南/能力矩阵/架构文档并验证全量契约矩阵。

回滚策略：每阶段保留旧入口执行路径与兼容配置；新核心可切换回 legacy；状态/资源所有权记录保证旧资源可识别；任何阶段失败不破坏上一阶段已可安装/卸载能力。

## 12. 风险与缓解

| 风险 | 缓解 |
|---|---|
| 统一核心耦合过大导致回归面扩大 | 按 target/领域分阶段接入，核心接口小且稳定，领域规则复用共享契约模块 |
| 旧配置/入口兼容层长期累积 | 兼容 adapter 显式标记弃用期与删除窗口，迁移测试锁定映射，不能永久散落到核心 |
| Target 能力矩阵与真实 Chart/脚本能力不一致 | spec/contract tests 驱动能力声明，不支持项写前 fail-closed，Chart/脚本变更同步更新矩阵 |
| Golden 基线脆弱或遗漏语义差异 | 规范化比较 + 允许差异白名单 + 真实环境/旧安装夹具 + shadow 双跑 |
| 迁移/清理误删数据或外部资源 | 所有权/作用域预检、dry-run、默认保留 deprecated、显式 cleanup 确认与回滚边界说明 |
| Python 核心在无 Python 宿主/bundle 上不可用 | 入口最小 bootstrap（检测/安装/使用 bundle 内运行时与模块），离线 bundle 自带模块/工具并校验 |

## 13. 详细架构设计

### 13.1 目标模块布局与依赖方向

实现阶段可按现有语言/打包方式调整文件名，但模块职责和依赖方向必须保持如下结构：

```text
installer/
  core/
    cli.py            # 统一 CLI 入口、动作分发、退出码
    schema.py         # canonical schema、版本、兼容映射、校验
    pipeline.py       # 配置→artifact→target 预检→plan/apply/verify 编排
    state.py          # 动作状态机、状态/所有权记录抽象
    output.py         # 文本/JSON 输出、脱敏、诊断
    compatibility.py  # 旧入口/旧配置 key 适配器注册
  artifacts/
    base.py           # ArtifactProvider/ArtifactPlan 接口
    online.py
    offline.py
  targets/
    kubernetes/       # Helm/Chart/K8s 资源适配
    binary/           # systemd/nginx/本机 DB/文件适配
    compose/          # Compose project/container/volume 适配
  domains/
    llm.py            # 复用/封装现有共享 LLM 契约
    database.py
    tls.py
    security.py
```

依赖方向固定为：

```text
entry wrapper -> core.cli/core.pipeline -> artifacts/targets/domains -> 外部工具
```

- target adapter 不得反向导入入口脚本，也不得调用其他 target。
- artifact provider 不得导入 target 资源实现，不得根据 online/offline 修改配置语义。
- domain 模块不得包含 target 特定路径/资源代码；target 消费 domain plan。
- 现有 `containerized/common/llm_contract.py` 作为 LLM 领域共享契约的先行实现，后续由 `domains/llm` 复用/收敛，不复制第二份规则。

### 13.2 核心数据结构

核心内部数据结构使用确定性的 JSON-compatible 模型（Python 标准库可实现，不依赖第三方解析器）：

| 结构 | 主要内容 | 是否含秘密 |
|---|---|---|
| `CanonicalConfig` | schema version、target、components、database、llm、network/tls、storage、auth/signing、lifecycle | 否；只含 Secret 引用 |
| `ResolvedConfig` | 默认值解析/兼容转换/标准化后的配置与 config digest | 否 |
| `SecretInputs` | 仅在内存中存在的密钥输入/引用解析结果 | 是，禁止序列化/日志 |
| `ArtifactPlan` | 组件、目标版本、digest/架构、来源类型、位置、完整性验证结果 | 否 |
| `TargetCapabilities` | target 名称、支持能力/字段、约束与不支持原因 | 否 |
| `ExecutionPlan` | action、target、resources/changes、preconditions、retained、cleanup、输出摘要 | 否 |
| `ApplyResult` | 已创建/更新资源、失败项、状态记录、退役候选 | 否 |
| `VerifyReport` | 检查项、期望/实际、状态、退出建议 | 否 |
| `OwnershipRecord` | target scope、资源标识、owner、lifecycle、revision、schema version | 否 |

Canonical 配置示例：

```json
{
  "schemaVersion": "1",
  "target": {
    "type": "kubernetes",
    "kubernetes": {"namespace": "openan", "release": "openan"}
  },
  "components": {
    "registry": {"enabled": true, "version": "v1.2.0"},
    "orchestration": {"enabled": true, "version": "v1.2.0"},
    "frontend": {"enabled": true, "type": "workflow-designer", "version": "v1.2.0"}
  },
  "database": {
    "mode": "bundled", "type": "postgresql",
    "credentials": {"existingSecret": "openan-pg", "key": "postgres-password"}
  },
  "llm": {
    "registry": {
      "chat": {
        "model": "model-a",
        "url": "https://llm.example/v1/chat/completions",
        "credentials": {"existingSecret": "openan-rc-llm-keys-rev-abc", "key": "registry-llm-chat-api-key"}
      }
    }
  },
  "lifecycle": {"retainDeprecated": true, "cleanupPolicy": "explicit"}
}
```

### 13.3 配置加载与流水线

```text
1. 解析入口参数/交互输入或配置源（env/JSON/values）
2. 兼容适配器转换旧 key/flag 为 canonical raw，记录 deprecation
3. schema 校验 + 默认值 + 类型/范围/条件必填/互斥校验
4. 校验 target 能力矩阵与 target 专属字段
5. ArtifactProvider 解析/验证 ArtifactPlan
6. TargetAdapter validate/render/preflight（含 ownership）
7. 生成不可变 ExecutionPlan + digest；dry-run 在此返回
8. 用户确认/非交互执行 apply
9. TargetAdapter apply + state/ownership 记录
10. verify；成功后将旧版本资源标记 deprecated
11. 输出非秘密摘要；cleanup/uninstall 仅在显式动作执行
```

任何步骤 2-6 的 `Issue` 都必须按 `severity/path/code/message/remediation` 返回；存在阻塞 issue 时不进入步骤 8。`SecretInputs` 只在步骤 1-9 的受控上下文中传递，不进入 `ResolvedConfig`、`ExecutionPlan`、状态文件或输出。

### 13.4 CLI 语法、状态机与退出码

核心 CLI 概念语法（旧 `install.sh` 作为薄 wrapper 映射到相同语义）：

```bash
openan-install <install|reconfigure|upgrade|migrate|status|verify|uninstall|cleanup> \
  [--config FILE] [--target kubernetes|binary|compose] \
  [--mode interactive|noninteractive] [--dry-run] [--output text|json] \
  [--keep-data|--purge] [--cleanup-legacy] [--yes] [--help]
```

状态机：

```mermaid
stateDiagram-v2
    [*] --> LoadConfig
    LoadConfig --> Validate
    Validate --> FailedValidation: issue(blocking)
    Validate --> ResolveArtifacts
    ResolveArtifacts --> TargetPreflight
    TargetPreflight --> PlanReady
    TargetPreflight --> FailedPrecondition: conflict/unsupported
    PlanReady --> [*]: dry-run
    PlanReady --> Apply
    Apply --> Verify: success
    Apply --> FailedApply: error
    Verify --> Completed: pass
    Verify --> FailedVerify: mismatch
    Completed --> [*]
```

退出码约定（实现可保持文档化一致）：

| 退出码 | 类别 |
|---|---|
| 0 | 成功（或 dry-run/status/verify 正常） |
| 2 | 参数/配置/schema 校验失败 |
| 3 | 前置条件失败（不支持能力、ownership 冲突、环境不满足、清理被拒） |
| 4 | artifact/target 应用运行失败（下载/渲染后的部署/启动失败） |
| 5 | 后置 verify 失败 |
| 6 | 用户取消或需要交互但处于非交互模式 |

`--output json` 输出统一结构，至少包含 action/status/exitCode/target/schemaVersion/changed/retained/cleanup/warnings/verification；所有字段经过秘密脱敏，不包含密钥或完整环境。

### 13.5 Target Adapter 接口与调用时序

```python
class TargetAdapter(Protocol):
    name: str
    def capabilities(self) -> TargetCapabilities: ...
    def validate(self, config: ResolvedConfig, artifacts: ArtifactPlan) -> list[Issue]: ...
    def render(self, config: ResolvedConfig, artifacts: ArtifactPlan) -> RenderedArtifacts: ...
    def preflight(self, config: ResolvedConfig, rendered: RenderedArtifacts) -> list[Issue]: ...
    def plan(self, action: str, config: ResolvedConfig, rendered: RenderedArtifacts) -> TargetPlan: ...
    def apply(self, plan: TargetPlan, state: OwnershipRecord | None) -> ApplyResult: ...
    def status(self, scope: TargetScope) -> StatusReport: ...
    def verify(self, scope: TargetScope, expected: TargetPlan) -> VerifyReport: ...
    def rollback(self, scope: TargetScope, revision: str) -> ApplyResult: ...
    def uninstall(self, scope: TargetScope, options: UninstallOptions) -> ApplyResult: ...
    def cleanup(self, scope: TargetScope, options: CleanupOptions, dry_run: bool) -> CleanupResult: ...
```

```mermaid
sequenceDiagram
    participant W as 入口 wrapper
    participant C as 契约核心
    participant A as ArtifactProvider
    participant T as TargetAdapter

    W->>C: 解析入口/加载 canonical 配置
    C->>C: schema + target capability 校验
    C->>A: resolve/verify artifacts
    A-->>C: ArtifactPlan
    C->>T: validate + render + preflight
    T-->>C: TargetPlan / Issue[]
    alt dry-run
        C-->>W: ExecutionPlan（无目标副作用）
    else apply
        C->>T: apply(plan, state)
        T-->>C: ApplyResult
        C->>T: verify(scope, expected)
        T-->>C: VerifyReport
        C-->>W: ExecutionResult + 非秘密摘要
    end
```

- `render` 必须是无目标副作用的纯渲染；`preflight` 只读检查环境/ownership；`apply` 才允许写入。
- target adapter 的预检必须包含其物理环境的冲突、权限、端口、版本、资源归属校验；核心在调用 `apply` 前统一阻断任何 Issue。
- domain 模块在 `validate/render/apply/verify/cleanup` 阶段通过明确接口被 target adapter 调用，例如 LLM domain 提供 Secret/模型/values plan，database domain 提供连接/初始化/探针 plan。

### 13.6 Target 状态记录与所有权

| Target | 状态/所有权记录 | 关键约束 |
|---|---|---|
| Kubernetes | Helm release history + 资源 labels/annotations + 安装器 Secret/ConfigMap ownership | namespace/release 作用域、固定 Chart 资源名冲突预检、依赖资源保留 deprecated |
| Binary | 安装目录内版本化状态清单（现有 `.openan-install-state` 扩展）+ 文件/服务/包的 owner 记录 | 路径/服务/本机数据库包/nginx/仓库配置均可追踪；共享软件不删除 |
| Compose | Compose project name/labels + 受管目录内状态清单 | 只操作本 project 容器/网络/volume；同主机其他项目隔离 |

`OwnershipRecord` 至少包含 `schemaVersion`、`target`、`scope`（namespace/release、安装目录、project）、`resources`（kind/name/owner/lifecycle/retention/checksum）、`engineVersion`。清理/升级前必须将记录与目标环境实际 ownership 交叉校验，记录不完整时告警并拒绝破坏性操作。

### 13.7 迁移、失败回滚与显式清理算法

**迁移（legacy -> canonical）**：

1. `--dry-run` 扫描旧标签/旧配置/旧资源，生成迁移计划和冲突清单，不写目标。
2. 预校验旧字段到 canonical 映射、真实资源可解析性、目标/状态/handoff 路径可写性；无法映射或缺少必要语义 fail-closed。
3. 快照将被修改的元数据/状态；预校验所有新资源名称不冲突。
4. 按序创建不可变/新版本资源、转换所有权、标记旧资源 deprecated、原子写 handoff/状态文件。
5. 任意步骤失败：删除本次新建资源；按快照恢复已修改元数据；保持旧资源可用；返回包含脱敏回滚失败摘要的错误。
6. 成功后执行 target apply/verify；旧资源保留 deprecated 供回滚，显式 cleanup 前不物理删除。

**清理算法**：

1. 按 target scope + installer/project + ownership 枚举候选资源。
2. 过滤 `lifecycle=deprecated` 且不属于当前活跃 revision 的资源；未知归属/活跃/外部资源跳过并告警。
3. `--dry-run` 输出完整清单后退出；实际清理前逐项再次校验 owner/lifecycle/UID 或 state checksum。
4. 删除逐项执行并收集失败；失败不回滚当前成功安装，输出脱敏告警和人工处理列表。
5. 明确报告清理后哪些旧 revision/回滚路径不再可用。

**失败恢复原则**：apply 前失败必须零副作用；apply 失败按 target 能力回滚本次未完成变更或保留旧版本可运行；verify 失败标记失败并保留诊断/回滚路径，不宣称安装成功。

### 13.8 详细安全数据流

```text
在线交互输入 / offline 0600 配置 / 预创建 Secret 引用
  -> 进程内存 SecretInputs（不写普通配置/values/日志）
  -> target adapter 通过受控通道提交
       Kubernetes: kubectl stdin JSON/base64
       Binary: 0600 密钥文件或受保护 env
       Compose: 独立 0600 env/secret 文件/外部 Secret
  -> 生成物只保存 Secret 引用或非秘密配置
  -> status/verify/cleanup 只读取元数据/引用，不回显密钥值
```

- 配置文件权限校验在加载前完成；错误信息只给字段/路径，不包含值。
- `subprocess` 环境构造时剥离 `*_PASSWORD`、`*_TOKEN`、`*_SECRET`、`*_API_KEY`/`*APIKEY` 等敏感变量；只向必要子进程传递最小集合。
- handoff/状态文件使用 `0600`/原子替换/拒绝 symlink（按平台支持）；不支持安全权限检查的平台跳过精确权限但保持同等访问控制。
- 输出、异常、日志、模板和渲染 plan 都经过统一脱敏/禁止序列化秘密字段。

### 13.9 旧入口兼容适配器设计

兼容适配器以声明式映射表实现，而不是在核心中散落 `if legacy`：

```text
LegacyMapping(entry, source_type, source_key/flag, canonical_path, adapter_fn,
              transform, conflict_policy, deprecated_in, remove_in)
```

- 入口 wrapper 先收集旧参数/文件，调用对应 legacy adapter 生成 canonical raw；核心只处理 canonical。
- 同一字段来自多个旧来源且值冲突时 fail-closed，要求用户显式消歧；不存在“入口优先自行选值”。
- 无法映射/旧 target 专属语义与目标不匹配时给出迁移提示并失败；不静默丢弃。
- 兼容信息只包含键名/映射说明，不包含密钥值；弃用输出统一格式并在帮助/状态中可见。
- 新旧实现影子对比由兼容层提供旧计划入口，新核心提供 canonical plan，比较器按语义规范化后 diff。

### 13.10 Golden、Shadow 与测试夹具架构

**Golden 基线**：每个入口/目标/动作采集结构化快照：

```text
golden/<entry>/<target>/<action>/
  cli.json              # help/flags/退出码/关键输出结构
  config.json           # 默认值/生效值和来源（脱敏）
  artifacts.json        # 解析的 artifact 版本/来源（脱敏）
  rendered/             # Helm manifest / Compose config / binary 文件树/单元清单
  lifecycle.json        # 计划/保留/清理/回滚清单
```

比较器对快照做规范化：排序 map/资源、移除时间戳/UID/临时路径/随机 revision 等非语义差异、按 secret 引用替换值；输出差异按 `blocking/allowed` 分类，白名单条目记录路径/原因/owner/过期版本，过期必须复审。

**Shadow 运行器**：`legacy`/`shadow`/`core` 模式由内部开关/环境变量（若对外暴露需在 spec 定义）控制。shadow 在同一输入上只生成两套计划/渲染，不调用真实 apply；比较器输出差异和分类，未经批准差异返回非零，确保切 core 前可证明等价。

**Fixture 与真实环境矩阵**：

| 层级 | 环境 | 覆盖 |
|---|---|---|
| 单元 | 本地/CI | schema、adapter 接口、状态机、compatibility、脱敏 |
| Helm/K8s | 真实 Helm lint/template + kind/测试集群 | Chart 契约、升级/回滚/迁移/ownership/cleanup |
| Binary | 受支持发行版测试 VM（systemd 可用/不可用） | 文件/服务/nginx/本机 DB/卸载/purge/端口冲突 |
| Compose | Docker 主机 | Compose 渲染、项目隔离、volume/数据保留、清理 |
| Offline | 无网络 bundle 环境 | SHA/架构/工具链/模块完整性/无网络安装 |

**故障注入矩阵**：配置/渲染失败、artifact 缺失/损坏/架构错、权限/RBAC 拒绝、端口/文件/volume 冲突、服务/容器启动失败、网络超时/中断、状态文件/handoff 写入失败、清理中途失败。每类都断言零副作用或旧版本保留，并验证可重试/回滚语义。

### 13.11 分阶段发布门禁与回滚动作

| 阶段 | 入口条件 | 退出门禁 | 回滚动作 |
|---|---|---|---|
| 0 基线 | 现状矩阵完成 | golden 可重复、契约测试可运行 | 无代码切换，仅保留基线 |
| 1 Core/Config | 基线冻结 | schema/compat/core/adapter 单测通过；shadow 框架可用；无目标副作用 | 不切换入口，保留旧路径 |
| 2 Kubernetes | Core/Config 通过 | online/offline 影子差异清零（或白名单）；真实 Helm/K8s 新装、重跑、升级、迁移、回滚、清理、故障注入通过 | 入口/引擎切回 legacy；保留旧 release/资源 |
| 3 Binary | 阶段2通过 | 代表发行版 VM clean/upgrade/uninstall/purge、旧 config.env、数据/服务/端口/仓库配置测试通过；故障注入通过 | 切回旧 binary 入口；保留旧状态/数据 |
| 4 Compose | 阶段3通过 | Compose 渲染/项目隔离/volume/升级/清理/旧配置适配/故障注入通过 | 切回旧 Compose 入口；保留 volume |
| 5 弃用清理 | 前序稳定窗口 | 旧兼容参数按弃用周期清理；全量 conformance、文档/help 同步、无 Critical/Important | 保留上一版本兼容适配/入口，按版本回退 |

每阶段门禁都包含：golden 未批准差异为零、shadow 未批准差异为零、自动化契约测试与真实环境验收通过、密钥泄露检查通过、文档与实际 CLI/行为一致。默认关闭新路径，通过 canary 观察后再扩大范围；清理/破坏性迁移不得在切换窗口自动执行。

## 14. 与现有实现及领域契约的关系

- 本设计文档是项目协作参考和系统级架构基线；实现、评审和后续演进应以本文档定义的契约与边界为准，影响外部可观察行为的变更需同步更新本设计、对应 target 文档、迁移/验收说明和契约测试。
- 已完成的 LLM 配置语义统一改造（revisioned Secret、Chart 模型、迁移/退役/清理、安全输出）是本架构中的第一个领域分片，后续核心复用其共享模块模式，不重复实现第二套 LLM 规则。
- 现有 online/offline/binary/Compose 架构文档在迁移完成后应只描述目标专属适配和本设计下的统一契约，不再各自定义冲突的入口/配置语义。
