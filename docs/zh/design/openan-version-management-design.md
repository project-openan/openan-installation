# OpenAN 安装组件版本维护管理架构设计

本文定义 OpenAN 安装组件版本维护管理的目标架构、数据模型、兼容矩阵、升级路径和契约规则，适用于架构评审、Release 管理、安装器演进和验收设计。本文不描述具体实施任务，也不替代安装、升级或故障恢复操作手册。

[English](../../en/design/openan-version-management-design.md) | 中文

## 文档信息

| 项目 | 内容 |
|---|---|
| 文档名称 | OpenAN 安装组件版本维护管理架构设计 |
| 文档版本 | `v1.0` |
| 文档状态 | 正式架构设计，实施未启动 |
| 评审状态 | 设计范围、总体架构和关键决策已确认 |
| 首个认证基线 | OpenAN `1.0.0` Candidate |
| 适用目标 | Online/Offline Kubernetes、Offline Docker Compose |
| 目标读者 | 架构师、Release 维护者、安装器研发与测试人员、运维人员 |
| 文档日期 | `2026-12-29` |
| 效力边界 | 本文描述目标架构，不得据此推断当前源码已经具备对应能力 |

## 术语与缩略语

| 术语 | 定义 |
|---|---|
| BOM（Bill of Materials） | 一个 OpenAN Release 对应的不可变组件、制品、源码和契约版本清单 |
| Catalog | 管理 BOM 索引、环境 Profile、升级边、生命周期和证据的版本化事实源 |
| Component Registry | 维护稳定组件 ID、制品类型、源码仓库和契约命名空间的组件注册表 |
| Environment Profile | 一组经过认证的 Target、数据库、工具链和架构运行环境约束 |
| UpgradeEdge | 两个明确 BOM 之间的升级、迁移或回退契约 |
| VersionLedger | 记录最后成功 BOM、上一 BOM、当前操作和漂移状态的非秘密版本账本 |
| Target Projection | 由 CI 从同一 Catalog 生成并嵌入 Chart/Bundle 的只读版本信息子集 |
| Candidate | 已形成候选版本关系但尚未完成 Supported 认证的状态 |
| Supported | 契约、签名和真实环境测试证据均满足发布门禁的状态 |
| native-safe | 不依赖完整升级器即可通过自包含 Chart 和 Runbook 完成的简单升级路径 |
| custom/drifted | 现场内容或实际状态已偏离官方 BOM，不能继续沿用原受管身份的状态 |
| DAG（Directed Acyclic Graph） | 有向无环图，用于表达组件依赖和升级顺序 |
| OCI Index | 多架构 OCI 镜像索引，包含不同平台的 Manifest 引用 |

## 目录

1. [特性描述](#1-特性描述)
2. [总体架构](#2-总体架构)
3. [数据模型与版本契约](#3-数据模型与版本契约)
4. [真实基线与兼容矩阵](#4-真实基线与兼容矩阵)
5. [运行流程、失败处理与漂移恢复](#5-运行流程失败处理与漂移恢复)
6. [工程视图与 DFX](#6-工程视图与-dfx)
7. [发布与验收测试](#7-发布与验收测试)
8. [增量变更影响分析](#8-增量变更影响分析)
9. [关键设计决策](#9-关键设计决策)
10. [方案自评估](#10-方案自评估)
11. [修改日志](#11-修改日志)
12. [参考目录](#12-参考目录)

## 1. 特性描述

### 1.1 目标

建立 OpenAN 安装组件的版本维护管理契约，使 Release 维护者、运维人员和 CI 能够一致回答：

1. 某个 OpenAN Release 精确包含哪些 Chart、镜像、组件、源码提交和数据契约版本。
2. 当前环境实际运行的是哪一套 BOM，是否发生漂移。
3. 当前版本能否升级到目标版本，需要经过哪些中间 Release 和前置条件。
4. 目标 Release 支持哪些 Kubernetes、Helm、数据库、Compose 和 CPU 架构组合。
5. 哪些组合已经验证并获得支持，哪些仅为 Candidate、已撤销或不受支持。
6. 简单升级能否绕过升级器，直接使用本地 Chart 和原生 Helm 完成。

本设计属于增量演进：在现有安装体系及统一安装契约设计上扩展版本维护管理，不引入远程版本控制面或常驻控制器。

### 1.2 系统需求

| 编号 | 系统需求 | 核心验收结果 |
|---|---|---|
| SR1 | 维护 OpenAN Release 与完整 BOM | 每个受管 Release 都能解析到不可变的组件版本、Tag、Digest、源码和 Schema 映射 |
| SR2 | 维护分层兼容矩阵 | Release、组件契约、环境 Profile、升级路径、Target 能力和验证证据可以独立演进并关联 |
| SR3 | 维护确定性升级路径 | Patch 可跨，Minor 逐级；跨多个 Minor 能生成中间路径，缺失路径或制品时写前阻断 |
| SR4 | 识别当前版本与漂移 | 版本账本与运行实况交叉验证，未知或不一致状态不得直接进入受管升级 |
| SR5 | 支持自包含部署制品 | 简单 Kubernetes 升级可脱离升级器使用原生 Helm；Compose Bundle 内置相同版本契约 |
| SR6 | 维护发布生命周期与证据 | Candidate、Supported、Maintenance、EOL、Revoked 状态明确，Supported 必须可追溯至测试和签名证据 |
| SR7 | 支持单组件与整组升级 | 单组件升级仍落入完整、经过认证的 OpenAN BOM，禁止任意组件拼接 |
| SR8 | 支持上一 BOM 回滚识别 | 能识别升级前 BOM 及其 Digest/Schema；普通降级不等同于回滚，不可逆迁移必须关联恢复计划 |

### 1.3 参与者与用例

- Release 维护者：发布不可变 BOM、Catalog 快照、环境 Profile、升级边和撤销记录。
- 运维人员：查询当前版本、检查目标兼容性、生成升级计划、执行原生 Helm 或统一升级流程。
- CI/发布系统：验证 Schema、矩阵、Digest、升级路径和测试证据，生成签名。
- Kubernetes/Compose Adapter：消费同一版本计划，分别完成目标环境渲染、状态采集和版本核验。

![用例视图](figures/openan-version-management/use-case-view.svg)

**图1：版本维护管理用例视图**

<details>
<summary>用例视图 PlantUML 源码</summary>

```plantuml
@startuml use-case-view
left to right direction
skinparam packageStyle rectangle
actor "Release 维护者" as maintainer
actor "运维人员" as operator
actor "CI/发布系统" as ci

rectangle "OpenAN 版本维护管理" {
  usecase "UC1: 注册组件与契约" as UC1
  usecase "UC2: 发布不可变 BOM" as UC2
  usecase "UC3: 认证环境 Profile" as UC3
  usecase "UC4: 发布升级边与证据" as UC4
  usecase "UC5: 识别当前版本与漂移" as UC5
  usecase "UC6: 规划升级路径" as UC6
  usecase "UC7: 执行原生 Helm 升级" as UC7
  usecase "UC8: 回滚上一 BOM" as UC8
}
maintainer --> UC1
maintainer --> UC2
ci --> UC3
ci --> UC4
operator --> UC5
operator --> UC6
operator --> UC7
operator --> UC8
UC6 ..> UC5 : 依赖当前版本识别
UC7 ..> UC4 : 仅允许 native-safe 边
UC8 ..> UC4 : 使用独立 RollbackEdge
@enduml
```

</details>

### 1.4 首个真实基线

首个基线为 OpenAN `1.0.0` Candidate，认证通过后转为 Supported：

| 条目 | 基线决策 |
|---|---|
| 系统 Release | `1.0.0` |
| 统一 Helm Chart | `0.2.0` |
| RC | 现有 `v1.0.0` 制品，重新按契约认证 |
| OC | 现有 `v1.0.0` 制品，重新按契约认证 |
| 前端 | 仅认证 Workflow Designer `v1.0.0` |
| Portal | 不进入首基线受管 BOM/Profile |
| Kubernetes | 候选 `1.33–1.34` |
| Helm | `3.19.x` |
| 数据库 | PostgreSQL 15、MySQL 8.4；内置与外部均纳入认证范围 |
| CPU 架构 | `linux/amd64`、`linux/arm64` |
| 源码证明 | 首基线采用发布方签名 legacy source attestation |
| 后续制品证明 | CI 自动生成来源、Digest、签名与测试证据 |

Candidate 不会因为版本映射已经写入 Catalog 就自动变成 Supported；统一 Chart 包、Digest、数据库精确 Patch、Compose 工具组合和实际测试结果必须进入发布证据。

后续 Release 可增加 `openan-portal`、`knowledge-service`、`observability-center` 等组件，但不得修改首基线 BOM。

### 1.5 非目标

本设计只展开版本维护管理，不展开其他升级子系统的完整实现设计：

- 不设计 Secret 更新和配置继承算法；
- 不设计数据库迁移引擎、备份系统和恢复执行器；
- 不设计完整的离线包构建、升级日志报告和健康检查系统；
- 版本契约为上述能力保留 `schemaVersion`、`migrationPlan`、`backupRequired`、`verificationEvidence` 等关联点；
- 不支持 Binary 原地升级；
- 不承诺 RC/OC 零停机升级；
- 不支持任意组件自由组合或任意版本降级；
- 不引入远程版本控制面或常驻控制器。

### 1.6 License

文档与后续实现沿用仓库 Apache-2.0 许可。Helm、Kubernetes、OCI 镜像及其他第三方制品继续遵循其原有许可；本设计不改变其分发许可。实施阶段新增签名或 Schema 库时，必须通过项目依赖与 License 审查。

## 2. 总体架构

### 2.1 架构原则

1. 版本关系数据化：组件、依赖、兼容矩阵和升级边均由 Catalog 数据描述，不在升级器中硬编码。
2. BOM 与 Catalog 分离：BOM 不可变；环境支持、升级边和证据通过签名 Catalog 快照演进。
3. 制品自包含：发布时从 Catalog 生成目标制品的只读投影，Chart/Compose Bundle 不依赖升级器才能工作。
4. 升级器可选：统一升级器负责复杂规划，简单且声明为 `native-helm` 的升级可直接执行 Helm。
5. 核心与 Target 解耦：Kubernetes、Compose 共享版本判定，物理部署仍分别由 Helm 和 Compose 完成。
6. 账本与实况一致：任何受管升级都必须能够核对期望版本和实际 Digest。

![逻辑视图](figures/openan-version-management/logical-view.svg)

**图2：版本维护管理逻辑视图**

<details>
<summary>逻辑视图 PlantUML 源码</summary>

```plantuml
@startuml logical-view
skinparam componentStyle rectangle
skinparam packageStyle rectangle

actor "Release 维护者" as maintainer
actor "运维人员" as operator
actor "CI/发布系统" as ci

package "发布域（Git + 签名快照）" {
  [Component Registry] as registry
  [Immutable Release BOM] as bom
  [Versioned Catalog\nProfiles / Edges / Evidence] as catalog
}

package "本地版本契约核心（可选升级器）" {
  [Version Resolver] as resolver
  [Inventory & Drift Detector] as inventory
  [Compatibility Engine] as compatibility
  [Upgrade Planner] as planner
}

package "自包含目标制品与 Adapter" {
  [Unified Helm Chart\nTarget Projection + Ledger] as chart
  [Compose Bundle\nTarget Projection + Ledger] as compose
}

maintainer --> registry
maintainer --> bom
ci --> catalog : 验证证据并签名
registry --> bom
bom --> catalog
catalog --> resolver
operator --> resolver
resolver --> compatibility
inventory --> compatibility
compatibility --> planner
planner --> chart
planner --> compose
catalog ..> chart : 发布时生成投影
catalog ..> compose : 发布时生成投影
operator --> chart : 原生 Helm（允许的升级边）
operator --> compose : 本地 Bundle
chart --> inventory : 实况与版本账本
compose --> inventory : 实况与版本账本
@enduml
```

</details>

### 2.2 核心模块

| 模块 | 职责 | 明确不做的事 |
|---|---|---|
| Component Registry | 定义稳定组件 ID、制品类型、源码仓库、契约类型和 Target 能力 | 不记录某个 Release 的精确版本 |
| Release BOM | 固定某 Release 的组件集合、版本、Tag、Digest、源码、Schema 和制品证明 | 发布后不得原地修改 |
| Versioned Catalog | 管理环境 Profile、升级边、生命周期、撤销记录和证据索引 | 不复制镜像或 Chart 内容 |
| Version Resolver | 校验 Catalog Schema、签名、Digest，解析目标 BOM | 不直接操作 Kubernetes/Compose |
| Inventory & Drift Detector | 合并版本账本、Helm/Pod/Compose 实况和 Schema 版本 | 不猜测无法识别的历史版本 |
| Compatibility Engine | 判定 BOM、环境、组件契约、架构和升级边是否满足 | 不提供任意组合的绕过规则 |
| Upgrade Planner | 生成确定性路径、组件转换和依赖顺序 | 简单原生 Helm 路径中不是必需入口 |
| Target Adapter | 渲染、采集实际 Digest、执行和更新版本账本 | 不自行定义另一套兼容矩阵 |
| Evidence & Trust | 关联签名、source attestation、测试报告和撤销记录 | 不把 SHA256SUMS 单独视为来源真实性证明 |

### 2.3 自包含 Target Projection

#### Unified Helm Chart 投影

只包含该 Chart 所需的版本信息：

- OpenAN Release、Chart 版本、BOM Digest、Catalog Digest；
- Values Schema 版本；
- 默认组件版本和镜像 Digest；
- 组件启用依赖与目标平台约束；
- 允许使用 `native-helm` 的源版本/升级边；
- 当前及上一 BOM 的版本账本映射。

Chart 内校验目标 BOM 完整性、镜像 Digest、Values Schema、组件依赖、原生升级源版本和 Kubernetes Profile。复杂的多 Minor、数据库迁移和备份编排不进入 Helm 模板。

#### Compose Bundle 投影

包含同一 Release 的 BOM/Catalog Digest、Compose Template Schema、组件镜像及每架构 Digest、环境 Profile、组件转换、启动依赖和账本格式。

投影只能由 CI 从 Catalog 生成，不能手工另写一份。CI 必须验证投影与 Catalog 一致，防止 Chart 和 Compose 各自形成不同规则。

### 2.4 后续组件扩展模型

稳定组件 ID 示例：

```text
registry-center
orchestration-center
workflow-designer
openan-portal
knowledge-service
observability-center
```

组件 ID 发布后不得复用或更改语义；显示名称和镜像仓库可以独立调整。

每个 Release 自己声明组件和依赖。首基线包含 RC、OC 和 Workflow Designer；后续 Release 可声明 Portal、Knowledge Service、Observability Center 及其依赖。依赖关系属于版本数据，不硬编码在升级器中。

| 转换 | 含义 |
|---|---|
| `retain` | 源和目标制品 Digest 相同，无需重启 |
| `change` | 组件版本或 Digest 改变 |
| `add` | 源 BOM 不存在，目标 BOM 新增组件 |
| `remove` | 目标 BOM 不再包含组件，需经过显式退役和清理 |
| `enable/disable` | BOM 中均有制品，但部署 Profile 改变启用状态 |

新增组件的源版本是 `null/absent`，不能伪造为 `0.0.0` 或 `v1.0.0`。新增组件本身不自动意味着 Major Release；SemVer 级别由公开 API、配置、数据及升级兼容性决定。

### 2.5 发布与升级数据流

发布流程：

```text
Component Registry
  -> 编写 Release BOM
  -> 校验源码、Tag、Digest、Schema 和组件依赖
  -> 运行 Target/环境/升级测试
  -> 关联测试证据和 source attestation
  -> 生成 Chart/Compose Target Projection
  -> 验证投影与 Catalog 一致
  -> 签署 BOM、Chart、Bundle 和 Catalog 快照
  -> Candidate 经发布门禁提升为 Supported
```

升级流程：

```text
读取目标 Catalog
  -> 验证签名、Schema、Digest 和生命周期状态
  -> 读取当前账本及运行实况
  -> 识别当前 BOM；漂移则阻断
  -> 选择目标环境 Profile 和启用组件集合
  -> 校验组件/API/数据契约
  -> 在升级图中查找确定性路径
  -> 生成 add/change/retain/remove 转换及依赖顺序
  -> 选择 planner / native-helm / runbook 执行方式
  -> 执行备份、迁移和 Target 部署（由对应子系统完成）
  -> 核对实际 Digest、Schema 和健康状态
  -> 写入 active BOM、previous BOM 和 Catalog Digest
```

### 2.6 原生 Helm 与升级器边界

| 场景 | 原生 Helm | 统一升级器 |
|---|---|---|
| 同 Minor Patch，无额外数据迁移 | 可独立执行 | 可执行 |
| BOM 内单组件 Patch，无额外数据迁移 | 可独立执行 | 可执行 |
| Minor 升级带 Schema/数据迁移 | 按发布 Runbook 分步执行 | 统一编排 |
| 跨多个 Minor | 不得作为一步执行 | 生成并执行中间路径 |
| 账本缺失或漂移 | 阻断受管升级 | 先盘点或迁移 |
| Chart 被现场修改 | 标记 `custom/drifted` | 后续升级先重新建立基线 |
| 复杂离线中间制品检查 | 依赖发布 Runbook | 写前统一检查 |

## 3. 数据模型与版本契约

### 3.1 Git 事实源布局

```text
version-catalog/
  catalog.yaml
  components/
    registry-center.yaml
    orchestration-center.yaml
    workflow-designer.yaml
    openan-portal.yaml
    knowledge-service.yaml
    observability-center.yaml
  releases/
    1.0.0/
      bom.yaml
  profiles/
    kubernetes/
    compose/
  upgrade-edges/
  evidence/
  revocations/
  schemas/
    catalog.schema.json
    bom.schema.json
    profile.schema.json
    upgrade-edge.schema.json
    version-ledger.schema.json
```

后三个组件文件只在对应组件注册时创建，其存在不代表进入首基线。发布时，CI 将这些文件生成确定性的 Catalog 快照。快照包含序列号、Git Revision、生成时间和内容 Digest；签名针对快照内容，而不是可变 Git 分支名称。

### 3.2 核心对象

| 对象 | 主要内容 | 可变性 |
|---|---|---|
| `ComponentDefinition` | 稳定组件 ID、源码仓库、制品类型、契约命名空间、Target 能力 | 可演进，但组件 ID 和语义不可复用 |
| `ReleaseBOM` | OpenAN Release、Chart/Bundle、组件精确版本、源码、Tag、Digest、Schema | 发布后不可变 |
| `EnvironmentProfile` | Target、交付方式、K8s/Helm/DB/Compose/Python/架构及证据 | 通过新 Catalog 快照扩展 |
| `ComponentContract` | API、配置、数据 Schema、认证和协议契约 | 版本化，兼容关系显式声明 |
| `UpgradeEdge` | 源 BOM、目标 BOM、路径类型、前置条件、执行方式、迁移和证据 | 只能新增或显式撤销 |
| `EvidenceRecord` | 测试报告、CI 构建、source attestation、签名和适用范围 | 证据本身不可变 |
| `RevocationRecord` | 撤销对象、原因、影响、替代版本和可用逃逸路径 | 只能追加 |
| `TrustPolicy` | 信任根 ID、密钥 ID、签名算法、签发者、被签内容 Digest 和签名 | 信任策略版本化，密钥按轮换策略更新 |
| `VersionLedger` | 当前/上一 BOM、Catalog Digest、实际 Digest、Schema、漂移状态 | 由安装/升级原子更新 |

### 3.3 Release BOM 字段

| 字段组 | 必填内容 |
|---|---|
| 身份 | `schemaVersion`、`release` |
| Chart | `name`、`version`、`digest` |
| Bundle | `templateSchema`、`digest` |
| 公共契约 | `valuesSchema`、`installerContract` |
| 组件版本 | 稳定组件 ID、独立组件版本 |
| 源码 | 仓库、完整 Commit SHA、source attestation 引用 |
| 组件契约 | API、配置、数据库 Schema、认证和协议版本 |
| 制品 | 类型、仓库、精确 Tag、Digest、平台 Manifest Digest、制品角色 |
| 依赖 | 依赖组件、契约、是否必需、启动和升级顺序 |

一个组件可以包含 workload、init、migration、sidecar 等多个制品。`database` 是逻辑依赖，不代表一定由安装器部署；内置和外部由 Profile 区分。BOM 中不保存生命周期状态，生命周期属于 Catalog。

### 3.4 EnvironmentProfile 字段

| 字段组 | 内容 |
|---|---|
| 身份 | `profileId`、`schemaVersion`、`target`、`delivery` |
| Release 范围 | 适用 Release 或明确版本集合，禁止无边界通配 |
| Kubernetes | 版本约束、逐 Minor 最低认证 Patch、证据引用 |
| Helm | 版本范围及实际测试版本 |
| Compose 环境 | Docker Engine、Compose、Python 的最低预检和精确认证集 |
| 数据库 | 类型、版本约束、认证 Patch、内置/外部模式 |
| 平台 | `os/architecture/variant`，只允许真实可运行平台 |
| 组件 Profile | 启用组件、前端类型、可选能力组合 |
| 生命周期 | `candidate/supported/revoked` |
| 证据 | 每个认证组合的测试报告与 CI 引用 |

范围约束与认证证据必须同时满足。版本落在区间内不自动等于支持；Compose 必须匹配精确认证集。

### 3.5 VersionLedger 字段

| 字段组 | 内容 |
|---|---|
| 身份 | `schemaVersion`、Target 类型和作用域 |
| `active` | 最后成功核验的 Release、BOM/Catalog Digest、Chart/Bundle Digest、组件和 Schema 版本 |
| `previous` | 升级前一套 BOM 及其目标制品 Digest |
| `operation` | `operationId`、目标 BOM、`planDigest`、状态、失败步骤和恢复信息 |
| `drift` | `none/custom/mismatch/unknown` 及机器可读原因 |

账本只保存非秘密信息。Helm Release History 可以保留更多历史，但受管业务回滚只承认 `previous` 指向的一套 BOM；更老的 Helm Revision 不自动成为受支持的数据恢复点。

### 3.6 正式版本契约规则

#### 身份与不可变性

**VC-001：OpenAN 版本规范化**
OpenAN Release MUST 使用 SemVer `x.y.z`，Catalog 内统一存储为 `1.0.0`。`v1.0.0` 只作为展示或制品 Tag，不产生第二个系统版本。

**VC-002：Release 与 BOM 一一对应**
一个 OpenAN Release MUST 只对应一个 BOM Digest。任何组件、Chart、Schema、Digest 或依赖关系变化都 MUST 产生新 Release；禁止修改已发布 BOM。

**VC-003：组件版本独立**
组件版本 MUST 独立于 OpenAN Release 和 Chart 版本演进，不得强制所有组件同号。Workflow Designer 与 OC 的同源关系通过 `source.revision` 和契约约束表达。

**VC-004：制品双重身份**
受管镜像 MUST 同时记录精确 Tag 和 Digest，运行时以 Digest 为准。多架构制品 MUST 记录 OCI Index Digest 和各平台 Manifest Digest；平台存在 `variant` 时 MUST 一并记录。

**VC-005：禁止浮动制品**
受管 BOM MUST NOT 使用 `latest`、`stable`、`15-alpine`、`8.4`、`registry:2` 等浮动或不完整版本 Tag。基础设施镜像同样受此约束。

**VC-006：真实平台识别**
`linux/amd64`、`linux/arm64` MUST 分开认证。`unknown/unknown` 的 attestation/provenance 条目 MUST NOT 被当成运行平台。

#### 源码与证据

**VC-007：完整源码身份**
每个应用组件 MUST 记录源码仓库、完整 Commit SHA 和来源证明。Tag 与 Commit 的对应关系不能替代镜像与 Commit 的构建证明。

**VC-008：历史制品证明**
首基线历史镜像 MUST 使用发布方签名的 legacy source attestation。后续 Release MUST 由 CI 生成构建来源证明。

**VC-009：Supported 的证据门槛**
任何 Release、Profile 或 UpgradeEdge 只有在关联证据完整、签名有效且测试通过时，才 MUST 标记为 Supported。仅有版本声明、SHA256SUMS 或 Pod Running 不构成兼容证据。

#### Catalog 演进

**VC-010：Catalog 快照版本化**
新增环境认证、升级边或证据 MUST 产生新的 Catalog 序列号和快照 Digest，不得修改已经分发的快照。

**VC-011：显式撤销**
取消支持 MUST 通过 `RevocationRecord` 表达，记录原因、影响和替代路径；不得通过删除矩阵行静默改变历史结论。

**VC-012：离线判定可审计**
离线升级 MUST 使用包内签名 Catalog 快照，并在账本中记录 Catalog Digest。离线环境不得声称拥有更新快照中的支持或撤销信息。

#### 组件与组合

**VC-013：组件注册开放但受控**
Component Registry SHALL 支持新增组件而不修改核心 Schema。组件 ID MUST 稳定且不得复用；新增组件不得修改旧 Release。

**VC-014：完整 BOM 目标**
每次受管升级 MUST 解析到一套完整目标 BOM。单组件升级只改变该组件及其必要发布元数据，其余组件保持原 Digest；禁止任意拼接未认证组合。

**VC-015：依赖随 Release 版本化**
组件依赖、契约、启动顺序和升级顺序 MUST 在目标 BOM 中声明，不得仅依赖升级器中的硬编码顺序。

**VC-016：组件新增与删除显式化**
源 BOM 不存在的组件 MUST 使用 `add`；目标 BOM 删除组件 MUST 使用 `remove` 并经过退役、所有权检查和显式清理，不得静默删除资源。

#### Chart、Bundle 与现场变更

**VC-017：Chart 版本独立且内容唯一**
Chart MUST 使用独立 SemVer。相同 Chart `name/version` MUST NOT 对应不同模板内容；统一 Chart 首版本为 `0.2.0`，`appVersion` 表示 OpenAN Release。

**VC-018：投影同源**
Chart 和 Compose Bundle 中的版本投影 MUST 由 CI 从同一 Catalog 生成并校验一致，禁止人工分别维护。

**VC-019：现场修改必须改变身份**
现场修改 Chart、Bundle 或锁定后的版本配置后，实际内容 MUST 重新计算 Digest，并将环境标记为 `custom/drifted`。不得继续沿用原 BOM 的受管身份。

#### 生命周期与失败处理

**VC-020：Candidate 不得冒充 Supported**
Candidate 只能用于明确选择的认证/预发布流程，输出 MUST 标明未获生产支持；不得因为 Catalog 中已有 BOM 就自动用于生产升级。

**VC-021：Revoked 不得作为目标**
被撤销的 Release/Profile/Edge MUST NOT 作为新安装或升级目标。当前已运行被撤销版本时，只允许状态核验及通往未撤销版本的显式逃逸路径。

**VC-022：未知状态失败关闭**
当前 BOM 无法识别、账本与实况不一致、Digest 不匹配、Schema 未知或证据失效时，受管流程 MUST 在目标环境副作用前失败。

**VC-023：上一 BOM 回滚边界**
系统只承诺识别并回滚到升级前的 `previous` BOM。Helm/Compose 版本回退不等于数据回滚；不可逆迁移 MUST 关联备份与恢复计划。

**VC-024：秘密信息隔离**
Catalog、BOM、Profile、UpgradeEdge、Evidence 和 VersionLedger MUST NOT 包含密码、Token、私钥、证书私钥或完整敏感环境配置，只能包含非秘密引用和版本元数据。

**VC-025：生命周期目标约束**
Supported/Maintenance Release 可以作为受管安装或升级目标。EOL Release MUST NOT 作为新安装或最终运行目标，只能作为升级源或 UpgradeEdge 显式标记的 `transitOnly` 中间状态；Revoked Release 不得作为目标或中间状态。

**VC-026：Catalog 快照规范化**
Catalog 快照 MUST 使用版本化的确定性序列化规则：UTF-8、统一换行、Map Key 排序、数组顺序显式定义，并对规范化后的 Payload 计算 Digest。签名封装不计入被签 Payload Digest；同一内容在不同平台生成时必须得到相同 Digest。

**VC-027：信任根独立验证**
Catalog、BOM 和 attestation 的签名 MUST 绑定 `trustRootId/keyId`。离线信任根 MUST 由预置配置或独立带外渠道核验，不能只信任与制品同时传入且未经确认的同名公钥；密钥轮换 MUST 保留可审计的 TrustPolicy 版本。

**VC-028：投影内容变化与制品版本**
BOM 或其 Target Projection 内容变化时，OpenAN Release、Chart/Bundle 版本和 Digest MUST 按各自版本规则更新。仅 Catalog 新增证据且不改变投影内容时，不要求重新打包 Chart/Bundle，但新快照 MUST 记录对应关系。

### 3.7 模块接口定义

以下接口定义逻辑输入、输出和副作用边界，不限定具体编程语言。

| 接口 | 输入 | 输出 | 副作用与一致性要求 |
|---|---|---|---|
| `CatalogProvider.load` | Catalog 位置、预期快照 Digest | 原始快照及来源信息 | 只读；不得自动切换到其他 Digest |
| `CatalogProvider.verify` | 快照、TrustPolicy | 签名、Schema、撤销和有效期核验报告 | 只读；任何阻塞项均不得进入版本解析 |
| `ReleaseResolver.resolve` | 已验证快照、目标 Release | 唯一 BOM 及 BOM Digest | 同一快照和 Release 必须返回同一结果 |
| `ReleaseResolver.resolveProfile` | BOM、Target、数据库、架构、启用组件 | EnvironmentProfile | 只返回满足证据要求的 Profile；不支持自由组合 |
| `Inventory.inspect` | Target 作用域、账本、运行实况、Schema 身份 | InventoryReport | 只读；无法识别的字段必须显式标记 |
| `DriftDetector.evaluate` | InventoryReport、候选 BOM | DriftReport | 不得选择“最接近”的 BOM 作为自动匹配结果 |
| `CompatibilityEngine.evaluate` | 当前 BOM、目标 BOM、Profile、Catalog | CompatibilityReport | 只读；所有结论必须关联具体规则和证据 |
| `UpgradePlanner.plan` | 当前/目标 BOM、Profile、UpgradeEdge 集合、制品清单 | ExecutionPlan、`planDigest` | 只读；输出必须确定、可比较、可离线复算 |
| `TargetAdapter.render` | ExecutionPlan | 目标资源或文件渲染结果 | 不得修改目标环境 |
| `TargetAdapter.preflight` | 渲染结果、当前环境、所有权信息 | 预检报告 | 只读；阻塞项不得进入 Apply |
| `TargetAdapter.apply` | 已确认 ExecutionPlan | ApplyResult | 只允许执行计划内变更；失败保留步骤证据 |
| `TargetAdapter.verify` | 目标 BOM、实际资源、Schema 和核心功能结果 | VerifyReport | 不得仅凭进程 Running 判定成功 |
| `TargetAdapter.rollback` | RollbackEdge、上一 BOM、恢复条件 | RollbackResult | 未证明数据可恢复时不得只回退资源版本 |
| `VersionLedger.begin` | 作用域、`operationId`、目标 BOM、`planDigest` | `planned` 操作记录 | 原子写入；同一作用域只允许一个写操作 |
| `VersionLedger.finalize` | 已通过的 VerifyReport | 新 `active/previous` 和 `completed` | 必须在同一原子更新中完成 |
| `VersionLedger.recordFailure` | 失败步骤、脱敏错误和恢复信息 | `failed` 操作记录 | 不得覆盖最后成功 `active`，不得自动清理旧制品 |

`ExecutionPlan` 至少包含：操作 ID、源/目标 BOM、Catalog Digest、Profile、组件转换、依赖顺序、执行方式、前置条件、验证要求、恢复关联点和计划 Digest。所有接口输出必须脱敏。

### 3.8 错误契约

错误结果至少包含 `code/stage/message/remediation/retryable`。用户可见错误不得包含秘密值或完整敏感配置。

| 错误码 | 触发阶段 | 含义与默认处理 |
|---|---|---|
| `CATALOG_INVALID` | Catalog 加载 | Schema 或内容无效；写前终止 |
| `SIGNATURE_INVALID` | 信任核验 | 签名、信任根或 Payload Digest 不匹配；写前终止 |
| `CATALOG_REVOKED` | 生命周期核验 | 目标已被撤销；禁止作为目标 |
| `BOM_NOT_FOUND` | Release 解析 | 快照中不存在目标 BOM |
| `BOM_DIGEST_MISMATCH` | 制品核验 | 实际内容与 BOM Digest 不一致 |
| `PROFILE_UNSUPPORTED` | Profile 解析 | 环境、数据库、工具链或架构不属于认证集合 |
| `CURRENT_VERSION_UNKNOWN` | 当前状态识别 | 无法可靠识别当前 BOM，进入只读盘点 |
| `DRIFT_DETECTED` | 漂移检查 | 账本与实况不一致，先恢复或重建基线 |
| `SCHEMA_IDENTITY_UNKNOWN` | 数据契约检查 | Schema 版本或指纹无法识别 |
| `UPGRADE_PATH_NOT_FOUND` | 路径规划 | 源和目标 BOM 之间没有受管升级边 |
| `ARTIFACT_MISSING` | 制品预检 | 目标或中间制品缺失，离线场景写前终止 |
| `NATIVE_HELM_UNSUPPORTED` | 执行方式选择 | 当前升级边不满足 native-safe 条件 |
| `OPERATION_CONFLICT` | 获取升级锁 | 同一作用域已有进行中的写操作 |
| `APPLY_FAILED` | Apply | 计划内步骤失败，保留失败现场并停止后续步骤 |
| `VERIFY_FAILED` | Verify | 实际版本、Schema、健康或核心功能未通过 |
| `FINALIZE_FAILED` | 账本落盘 | 部署可能成功但账本未切换，下一次升级前必须先对账 |
| `ROLLBACK_PRECONDITION_MISSING` | 回退预检 | 上一 BOM、制品、配置或备份条件不完整 |
| `ROLLBACK_VERIFY_FAILED` | 回退核验 | 上一 BOM 未恢复成功，不得标记 `rolled-back` |

## 4. 真实基线与兼容矩阵

本节 Digest 来自设计过程中对公开 GHCR/Docker Hub 的只读核查，可形成真实 Candidate BOM，但在统一 Chart、签名 source attestation 和实际测试完成前，不得标为 Supported。发布流水线必须重新解析并冻结 Digest，避免同名 Tag 在认证期间发生变化。

### 4.1 发布坐标

| 条目 | 基线值 | 当前状态 |
|---|---|---|
| OpenAN Release | `1.0.0` | Candidate |
| Helm Chart | `openan 0.2.0` | 统一打包后计算并签署 Digest |
| Chart `appVersion` | `1.0.0` | 固定 |
| Values Schema | `openan.io/values/v1` | 待契约测试 |
| Installer Contract | `openan.io/installer-contract/v1` | 待契约测试 |
| Compose Template Schema | `openan.io/compose-template/v1` | 生成投影后计算 Bundle Digest |
| 前端 | 仅 `workflow-designer` | Portal 不在首基线 |
| 后续组件 | `openan-portal`、`knowledge-service`、`observability-center` | 首基线为 `absent`，后续 Release 通过 `add` 引入 |

### 4.2 应用组件源码映射

| 组件 | 声明源码 Tag | 完整 Commit | 镜像来源证明 |
|---|---|---|---|
| Registry Center | `v1.0.0` | `c5a978b18413b3347fa3eff378ecadb667b51c18` | 发布方须签署 legacy source attestation |
| Orchestration Center | `v1.0.0` | `b2f8c14ec4e710073ef24835825017a2e871e350` | 同上 |
| Workflow Designer | `v1.0.0` | `b2f8c14ec4e710073ef24835825017a2e871e350` | 同上 |

同名 Git Tag 只作为声明源码基线；签名 attestation 建立它与镜像 Digest 的关联。

### 4.3 应用镜像

| 组件 | OCI Index Digest | `linux/amd64` Manifest | `linux/arm64` Manifest |
|---|---|---|---|
| `registry-center:v1.0.0` | `sha256:bfeb1c55cae9fe1a933399de53714f694bf591f9c1bce10bc52deeaa563b751a` | `sha256:751a3f88495657413e4c0320ce60d2bc770cdbf9abf24dbd5896cf8dff085d11` | `sha256:c9eea9d44a776f3c523c8d353af33ddacc86cbb7371b102476d11d4ba9870ecd` |
| `orchestration-center:v1.0.0` | `sha256:3f89be6d23a193ca1badf9aec95a94ec6ce99694e78b1b35686e196e5509aaaa` | `sha256:9851e379b7316610bf8ba4cee3cdb3446fbb2988a4ef42251d31e19357b61a45` | `sha256:33e14412cf904bddbedee0f3351f65f159748cc2e233f52cc3caf7897ca5d280` |
| `workflow-designer:v1.0.0` | `sha256:8761ef890286a0cf5d09d9ce9677893e365067d2727b0161951de8d3e58163a5` | `sha256:3e1f98fe1e357f8977cb120939dc76bb789324947f0ebe94761b9ea1a98b9d06` | `sha256:ae6e3e4cef1775188053517c35920b0858fbbee27f08a180dd18008ff38d1f91` |

### 4.4 数据库及公共入口制品

| 制品 | 精确 Tag | OCI Index Digest | `linux/amd64` Manifest | `linux/arm64` Manifest |
|---|---|---|---|---|
| PostgreSQL | `postgres:15.20-alpine` | `sha256:9b8a3e9df409af98166c2faa940273f65a7a09fe4d5639c12027106aaaf3f8c1` | `sha256:5431b29c59f807043386076eca4cada025b77cf0a4210578a98ec39f833ad9d9` | `sha256:56d5783833647b6b2493790346047780b988d21caf729791768cb41eae12a517`，variant `v8` |
| MySQL | `mysql:8.4.3` | `sha256:106d5197fd8e4892980469ad42eb20f7a336bd81509aae4ee175d852f5cc4565` | `sha256:1ecf42d360987627bcf76572ba479f3b5b0a5391a125801617909cc56e7cb22e` | `sha256:628641565ee2b2f79e9e7904e00bd5a71ec5a68fa6862dc763d8c55a20091ba3`，variant `v8` |
| Compose 公共 Nginx | `nginx:1.27.5-alpine` | `sha256:65645c7bb6a0661892a8b03b89d0743208a18dd2f3f17a54ef4b76fb8e2f2a10` | `sha256:62223d644fa234c3a1cc785ee14242ec47a77364226f1c811d2f669f96dc2ac8` | `sha256:63ffc0d1f14e4082b832c6a42e606e9a0384a526f16ddd720af7c1f018f2f7c4`，variant `v8` |
| 离线私有 Registry | `registry:2.8.3` | `sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373` | `sha256:46faa9a1ae6813194b53921a370f2f4f8c5e1aae228a89bceafef5847a6a3278` | `sha256:fa647fc1e5d5df7d8d923fb6332aab8e78783f8fca1a1394efb4011f68f5a793`，variant `v8` |

`postgres:15.20-alpine` 是核查时 `postgres:15-alpine` 的精确别名。MySQL 统一使用现有 Kubernetes 精确版本 `8.4.3`，不采用 Compose 浮动 `8.4` 自动解析到的新 Patch。外部数据库不进入交付镜像 BOM，但其版本必须进入 EnvironmentProfile。ingress-nginx、MetalLB 等由安装器管理的基础设施在对应 InfrastructureProfile 中固定；用户自管的基础设施不属于 OpenAN 核心应用 BOM。

### 4.5 安装工具候选基线

| 工具/基础设施 | 候选版本 |
|---|---|
| Helm | `3.19.5` |
| kubectl | `1.34.12` |
| crane | `0.19.2` |
| ingress-nginx | `controller-v1.15.1` |
| MetalLB | `v0.16.1` |

这些版本来自现有离线构建契约；只有在相应安装器负责交付时，才必须同时记录制品 Digest。

### 4.6 组件/API/数据契约矩阵

| 消费者 | 提供者 | 必须验证的契约 | 认证门禁 |
|---|---|---|---|
| OC `1.0.0` | RC `1.0.0` | Registry API、传输、认证、TLS/mTLS、Token/JWKS | 核心调用和认证集成测试 |
| Workflow Designer `1.0.0` | OC/RC `1.0.0` | 前端路由、登录、API 代理、WebSocket/SSE、后端 TLS | 前端核心流程测试 |
| RC `1.0.0` | PostgreSQL 15 | 连接、权限、初始化、读写和升级后数据可读 | PostgreSQL 集成测试 |
| RC `1.0.0` | MySQL 8.4 | MySQL handler、库表权限、读写和字符集 | MySQL 集成测试 |
| OC `1.0.0` | PostgreSQL 15 | 连接、权限、初始化、读写和升级后数据可读 | PostgreSQL 集成测试 |
| OC `1.0.0` | MySQL 8.4 | 必须证明 OC 包含 MySQL persistence handler | MySQL 集成测试 |
| Chart `0.2.0` | 所有应用镜像 | Env、Secret key、配置文件、挂载、端口、探针和启动命令 | Render + 真实集群测试 |
| Compose Template `v1` | 所有应用镜像 | 同上，另含 `depends_on` 和健康检查 | 真实 Compose 测试 |
| OC 检索可选能力 | OC 镜像 | `RETRIEVAL_*` 配置契约 | 未证明支持时在该 Profile 中禁用，不允许静默忽略 |

由于当前安装体系没有统一的数据库 Schema 版本表，首基线使用 `legacy-fingerprint` 作为 Schema 身份，后续版本迁移到显式语义化 `schemaVersion`：

- `schemaVersion` 与 `legacy-fingerprint` 至少存在一个；
- 指纹基于规范化后的表、列、索引和必要约束元数据；
- 指纹算法及数据库类型必须一并记录；
- 未识别指纹不得自动匹配迁移路径；
- 表存在检查不等于完整 Schema 兼容证明。

### 4.7 环境认证矩阵

以下都是首基线 Candidate Profile 集合，不是默认 Supported 集合。

| Target | 交付方式 | 数据库 | 模式 | 环境约束 | 架构 |
|---|---|---|---|---|---|
| Kubernetes | Online/Offline | PostgreSQL 15 | Bundled | K8s `1.33–1.34`，Helm `3.19.x` | amd64/arm64 |
| Kubernetes | Online/Offline | PostgreSQL 15 | External | 同上，外部版本须属于认证 Patch 集 | amd64/arm64 |
| Kubernetes | Online/Offline | MySQL 8.4 | Bundled | K8s `1.33–1.34`，Helm `3.19.x` | amd64/arm64 |
| Kubernetes | Online/Offline | MySQL 8.4 | External | 同上，外部版本须属于认证 Patch 集 | amd64/arm64 |
| Compose | Offline | PostgreSQL 15 | Bundled/External | Docker/Compose/Python 精确认证集 | amd64/arm64 |
| Compose | Offline | MySQL 8.4 | Bundled/External | Docker/Compose/Python 精确认证集 | amd64/arm64 |

每个 Profile 必须满足：

- 前端固定为 Workflow Designer；
- Online/Offline 使用同一 Chart Digest；
- Offline 私有 Registry 只改变镜像位置，不改变镜像 Digest；
- 每个 `Profile × architecture` 都有独立测试证据；
- 未测试的架构、数据库模式或工具组合保持 Candidate；
- 新增 Kubernetes/Docker/Compose 版本通过新 Catalog 快照扩展，不修改旧证据。

### 4.8 UpgradeEdge 字段

| 字段组 | 内容 |
|---|---|
| 源与目标 | Release 和 BOM Digest，禁止只用版本范围隐式覆盖未来 BOM |
| 类型 | `patch/minor/migration/rollback` |
| Profile | 允许的环境 Profile 集合 |
| 组件转换 | `retain/change/add/remove` |
| 前置条件 | 备份、维护窗口、Schema 身份、所需中间和目标制品 |
| 执行方式 | `planner/native-helm/runbook` |
| 迁移关联 | 外部 `migrationPlanRef` |
| 证据 | `evidenceRef` 和签名 |
| 状态 | `candidate/supported/revoked` |

`native-helm` 只允许出现在 Kubernetes 边中。

### 4.9 当前真实路径矩阵

目前只有首个 BOM，没有第二套受管 Release，因此不能虚构 `1.0.0 → 1.0.1` 或 `1.0.0 → 1.1.0` 已经受支持。

| 源 | 目标 | 类型 | 执行方式 | 当前状态 |
|---|---|---|---|---|
| 无安装 | `1.0.0` | Install | 安装器/原生 Helm/Compose | Candidate |
| Legacy Online，Chart `0.1.0`、无可靠 BOM | `1.0.0` | Migration | 盘点 + Runbook/Planner | Candidate |
| Legacy Offline Kubernetes，Chart `0.1.0`、无可靠 BOM | `1.0.0` | Migration | 盘点 + Runbook/Planner | Candidate |
| Legacy Compose，旧 `image-tags.json`/状态文件 | `1.0.0` | Migration | 盘点 + Runbook/Planner | Candidate |
| `1.0.0` 同 BOM | `1.0.0` 同 BOM | Reconfigure | 按配置契约执行 | 不是版本升级 |
| 无法识别的安装 | 任意受管目标 | 阻断 | Fail-closed | 不执行 |

Legacy Migration 必须先：

1. 记录实际镜像 Digest、Chart/Bundle、配置、数据库类型和 Schema 指纹。
2. 判断实际状态能否映射到声明的 Legacy Profile。
3. 备份数据库和持久化状态。
4. 将双 Chart/旧 Compose 配置适配到统一契约。
5. 验证迁移后的 BOM、数据、认证和核心功能。
6. 写入首个可信 VersionLedger。

### 4.10 后续升级路径规则

以下路径只有在对应 Release 和 UpgradeEdge 真实发布后才生效：

| 源版本 | 目标版本 | 路径规则 | 原生 Helm |
|---|---|---|---|
| `1.0.x` | 更高的 `1.0.y` | Patch 可跨，但必须存在覆盖源 BOM 的直接边 | 满足 native-safe 条件时允许 |
| `1.0.x` | `1.1.y` | Minor N→N+1 | 按升级边声明 |
| `1.0.x` | `1.2.y` | 必须经由一套 `1.1.z` BOM | 禁止一步直达 |
| `1.1.x` | `1.0.y` | 普通降级不支持 | 禁止 |
| 升级失败 | 升级前 BOM | 使用独立 RollbackEdge/恢复计划 | 不等于反向 UpgradeEdge |
| EOL 源版本 | 当前版本 | 只有显式维护的迁移/升级边才允许 | 默认阻断 |
| Revoked 目标 | 任意 | 不得成为目标 | 阻断 |

### 4.11 native-helm 允许条件

一条 UpgradeEdge 只有同时满足以下条件，才能声明 `native-helm`：

1. 源和目标 BOM 都有明确 Digest；
2. 当前账本与运行实况一致；
3. 目标 Chart 内置该源版本投影；
4. 无数据库 Schema 或业务数据迁移；
5. 无 `add/remove` 组件；
6. 无不可逆操作；
7. 除版本账本 begin/finalize 外，无 Helm 之外的备份、迁移或组件编排步骤；
8. 源和目标环境 Profile 兼容；
9. 所有目标镜像 Digest 可用；
10. 升级边有真实原生 Helm 测试证据。

任一条件不满足，只能使用 Planner 或发布 Runbook。

### 4.12 升级顺序与中间状态

完整系统升级的默认逻辑顺序为：

```text
停止入口写入
  -> Workflow Designer / 后续前端停止服务
  -> OC 及依赖 RC 的后端停止写入
  -> RC 停止写入
  -> 备份与 Schema/数据迁移
  -> 数据库版本满足目标 Profile
  -> RC 升级并通过健康/契约检查
  -> OC 升级并通过健康/契约检查
  -> knowledge-service 等后续后端按 DAG 升级
  -> observability-center 等观测组件按 DAG 升级
  -> Workflow Designer / openan-portal 升级
  -> 全量版本、数据和核心功能核验
```

具体顺序由每个 Release 的 DAG 决定，上述不是硬编码组件名单。

- `retain` 组件不重复升级；
- `add` 组件在其依赖 Ready 后部署；
- `remove` 组件先停止流量并退役，资源清理仍需显式动作；
- 混合版本只允许存在于 UpgradeEdge 声明的过渡状态；
- 升级结束必须完整匹配目标 BOM；
- 跨多个 Minor 时，中间 Release 只作为受控过渡，不作为最终业务运行版本；
- 离线执行前必须确认全部中间 BOM、镜像和迁移制品已经存在。

## 5. 运行流程、失败处理与漂移恢复

### 5.1 升级操作状态

版本账本中的 `active` 是最后成功核验的 BOM，而不是最近尝试部署的 BOM。目标版本在核验完成前只记录在 `operation.target` 中。

```text
planned -> applying -> verifying -> completed

applying / verifying -> failed -> rolling-back -> rolled-back
```

| 状态 | 含义 |
|---|---|
| `planned` | 已完成校验并生成不可变执行计划，尚未修改目标环境 |
| `applying` | 正在修改资源、镜像、配置或数据 |
| `verifying` | 目标已部署，正在核对 Digest、Schema 和核心功能 |
| `completed` | 全部验证通过，`active` 已原子切换到目标 BOM |
| `failed` | 执行或验证失败，保留失败现场和恢复信息 |
| `rolling-back` | 正在按 RollbackEdge 或恢复计划回滚 |
| `rolled-back` | 上一 BOM 已恢复并重新验证通过 |

只有 `completed` 和 `rolled-back` 能作为下一次普通升级的起点。

![运行视图](figures/openan-version-management/runtime-view.svg)

**图3：版本升级运行视图**

<details>
<summary>运行视图 PlantUML 源码</summary>

```plantuml
@startuml runtime-activity
start
:接收目标 Release / BOM 请求;
:验证 Catalog Schema、签名、Digest 和生命周期;
if (Catalog 有效且允许作为目标?) then (否)
  :写前失败，零目标副作用;
  stop
endif
:读取 VersionLedger、Helm/Compose 实况和 Schema 身份;
if (当前 BOM 可识别且无未处理漂移?) then (否)
  :阻断升级，进入只读盘点/漂移恢复;
  stop
endif
:选择 EnvironmentProfile 并校验组件/API/数据契约;
:在 UpgradeEdge 图中查找确定性路径;
if (路径和全部制品均可用?) then (否)
  :写前失败，列出缺失边/制品;
  stop
endif
:获取目标作用域升级锁，写入 operation=planned;
:生成组件转换、依赖顺序和执行计划;
if (全部升级为 native-safe?) then (是)
  :按自包含 Chart + Runbook 执行原生 Helm;
else (否)
  :由 Planner/Runbook 执行备份、迁移和 Target 部署;
endif
if (Apply 成功?) then (否)
  :记录 operation=failed;
  :保持 previous/active 证据，执行恢复或回滚;
  stop
endif
:核对实际 Digest、Schema、组件依赖和核心功能;
if (Verify 通过?) then (否)
  :记录 operation=failed;
  :按 RollbackEdge/恢复计划处理;
  stop
endif
:原子更新 previous、active 和 Catalog Digest;
:记录 operation=completed，释放升级锁;
stop
@enduml
```

</details>

### 5.2 版本解析与计划生成

1. 将用户输入的 Release 解析为唯一 BOM Digest。
2. 检查 Catalog Schema、签名、快照 Digest、生命周期和撤销记录。
3. 读取账本、Target 实况和数据库 Schema 身份。
4. 存在未处理漂移时停止，不自动选择最接近的 BOM。
5. 根据 Target、数据库、架构和启用组件确定认证 Profile。
6. 没有明确升级边即视为不支持，不进行版本号推断。
7. 跨 Minor 时逐个列出中间 BOM 和对应制品。
8. 生成组件转换、依赖顺序、执行方式、备份/迁移关联点和验证要求。
9. 离线场景一次性确认所有中间制品均可用。
10. 同一 namespace/release 或 Compose project 同时只允许一个写操作。

执行计划包含 `planDigest`。重试必须使用同一计划；Catalog、当前实况或目标制品变化后必须重新生成计划。

### 5.3 原生 Helm 路径

```text
验证 Chart 签名与 Digest
  -> begin：记录 operation=planned/applying
  -> Chart 读取现有版本账本并校验 native-safe 源版本
  -> helm upgrade --wait
  -> 核对实际镜像、Schema 和核心功能
  -> finalize：原子更新 active/previous，标记 completed
```

约束：

- Chart 静态渲染只能证明目标配置合法，不能单独证明源升级路径合法。
- Chart 可通过 Helm `lookup` 读取版本账本；账本不存在或与实况不一致时，受管原生升级失败。
- 只执行 `helm upgrade` 而未完成核验和 finalize 时，状态保持 `verifying`，后续受管升级必须阻断。
- Chart 包提供独立的 verify/finalize 能力或对应 Runbook，不要求安装完整升级器。
- `--atomic` 不能当成系统级回滚保证，因为它无法恢复数据库和外部持久化数据。

### 5.4 实际镜像 Digest 核验

- Deployment 期望使用 OCI Index Digest；
- 节点实际可能报告 OCI Index Digest，也可能报告当前平台的 Manifest Digest；
- 两种形式都可以接受，但必须能在 BOM 中对应到正确平台；
- `unknown/unknown` attestation Digest 不参与运行镜像匹配；
- 容器配置 Image ID 不等于 OCI Manifest Digest，不能直接比较；
- 离线 Registry 地址变化不影响 Digest 身份；
- 同 Tag 不同 Digest 必须判定为漂移；
- Compose 同样区分容器配置 ID、镜像 RepoDigest 和平台 Manifest Digest。

### 5.5 失败处理矩阵

| 失败点 | 目标环境状态 | 处理规则 |
|---|---|---|
| Catalog/签名/Schema 无效 | 未修改 | 写前失败，不创建业务资源 |
| 当前 BOM 未知或漂移 | 未修改 | 进入只读盘点，不自动升级 |
| 无升级边或 Profile 不支持 | 未修改 | 输出缺失契约和可选目标 |
| 中间镜像/Chart/迁移制品缺失 | 未修改 | 离线导入补齐后重新生成计划 |
| 获取升级锁失败 | 未修改 | 不并发执行，不强制抢锁 |
| Apply 中途失败 | 可能部分修改 | 记录失败步骤，冻结后续步骤，按 Adapter 能力恢复 |
| Schema/数据迁移失败 | 数据可能已改变 | 不得只执行 Helm Rollback，进入数据恢复计划 |
| Pod/容器启动失败 | 目标未通过验证 | 保留日志和旧制品，按 RollbackEdge 处理 |
| 核心功能验证失败 | 目标不可用或语义不符 | 不得仅因进程 Running 标记成功 |
| finalize 失败 | 目标可能健康，但账本未更新 | 阻断下一次升级，先对账，不盲目重复部署 |
| 回滚失败 | 恢复状态不确定 | 保留全部现场，不执行 cleanup，转人工恢复 |

任何失败都不得触发旧镜像、旧 Chart、旧 Bundle、Secret 或备份的自动清理。

### 5.6 回滚分类

#### 类别 A：仅资源版本变化

没有 Schema、数据或外部状态变化，且 RollbackEdge 有测试证据时，Kubernetes 可恢复上一 Chart/values 和镜像 Digest，Compose 可恢复上一 Bundle/Compose 文件和镜像 Digest。完成后必须重新核验实际版本和核心功能。

#### 类别 B：存在声明为可逆的数据变化

只有迁移和逆向迁移均经过测试，才允许按 RollbackEdge 执行逆向步骤。不能因为 Schema 是新增字段就默认旧应用一定兼容。

#### 类别 C：不可逆迁移

1. 保持写入停止；
2. 恢复升级前一致的数据库/持久化数据备份；
3. 恢复上一 BOM 的 Chart/Bundle、配置引用和镜像；
4. 验证 Schema 指纹、数据可读性和核心功能；
5. 最后恢复服务并记录 `rolled-back`。

Helm Release 回滚、Compose 文件回退不能替代上述步骤。

回滚完成后，`active` 恢复为已重新验证的上一 BOM；被回滚掉的失败目标只保留在 operation history 中，不得自动成为下一次回滚的 `previous`。`previous` 必须按最后成功核验链重建；没有另一套成功 BOM 时为空。

如果上一 BOM 的镜像、Chart、Secret、配置或备份已被清理，必须报告回滚条件不完整。显式 cleanup 前必须列出将失效的 RollbackEdge。

### 5.7 漂移分类与恢复

| 漂移类型 | 示例 | 恢复方式 |
|---|---|---|
| `ledger-missing` | 老安装没有版本账本 | 只读盘点，人工确认后建立基线 |
| `tag-digest-mismatch` | 同 Tag 被重推，实际 Digest 改变 | 禁止按 Tag 自动接受，重新认证或恢复正确制品 |
| `chart-customized` | 现场修改模板 | 计算新 Digest，标记 custom；回到官方 BOM 后继续受管升级 |
| `values-drift` | 镜像未变，但 values 被手工修改 | 区分配置漂移与 BOM 漂移，按配置契约重新收敛 |
| `schema-drift` | 数据库指纹与账本不一致 | 停止迁移，核对是否执行过外部 DDL |
| `unmanaged-component` | 手工新增 Portal/Knowledge 等组件 | 记录为未管组件，不自动纳入或删除 |
| `mixed-version` | 上次升级中途失败，组件版本不一致 | 根据 operation journal 恢复原计划或回滚 |
| `unknown` | 证据不足，无法分类 | Fail-closed，人工盘点 |

漂移恢复不得通过选择最接近的 Release 自动完成。只有实际 Digest、Schema 和配置都能匹配时，才能重新映射到官方 BOM。

### 5.8 原子性、幂等与并发

- Kubernetes 账本更新使用 `resourceVersion` 乐观并发控制；
- Compose 账本使用文件锁、临时文件和原子替换；
- 每次操作使用唯一 `operationId`，计划、日志和账本均可关联；
- 重试必须幂等，已完成的备份、迁移或资源更新不得无条件重复执行；
- Planner 与原生 Helm 共用同一作用域锁；
- 锁超时只能报告异常，不能在原操作状态未知时强制抢占；
- `active/previous` 的切换和 `operation=completed` 必须在同一个原子账本更新中完成。

## 6. 工程视图与 DFX

### 6.1 开发视图

![开发视图](figures/openan-version-management/development-view.svg)

**图4：版本维护管理开发视图**

<details>
<summary>开发视图 PlantUML 源码</summary>

```plantuml
@startuml development-view
skinparam packageStyle frame

package "version-catalog/（声明式事实源）" {
  [components/] as components
  [releases/] as releases
  [profiles/] as profiles
  [upgrade-edges/] as edges
  [evidence/] as evidence
  [schemas/] as schemas
}

package "installer/core/version/（目标模块）" {
  [catalog] as catalog
  [resolver] as resolver
  [inventory] as inventory
  [compatibility] as compatibility
  [planner] as planner
  [ledger] as ledger
}

package "installer/targets/（目标模块）" {
  [kubernetes/] as kubernetes
  [compose/] as compose
}

package "自包含制品" {
  [openan-chart/version-projection/] as chartProjection
  [compose-bundle/version-projection/] as composeProjection
}

[tests/version_contract/] as tests

components --> releases
releases --> catalog
profiles --> catalog
edges --> catalog
evidence --> catalog
schemas --> catalog
catalog --> resolver
resolver --> compatibility
inventory --> compatibility
compatibility --> planner
planner --> kubernetes
planner --> compose
catalog ..> chartProjection : CI 生成
catalog ..> composeProjection : CI 生成
chartProjection --> kubernetes
composeProjection --> compose
tests ..> resolver
tests ..> kubernetes
tests ..> compose
@enduml
```

</details>

目标模块布局：

```text
version-catalog/
installer/
  core/version/
  targets/
    kubernetes/
    compose/
containerized/
  online-install/openan-chart/version-projection/
  offline-install-compose/version-projection/
tests/
  version_contract/
```

依赖方向固定为：

```text
入口 -> Version Core -> Target Adapter -> Helm / Compose / 数据库
Catalog -> CI 生成 Target Projection
```

`installer/` 和 `version-catalog/` 是目标布局，不是当前已存在实现。

### 6.2 部署视图

![部署视图](figures/openan-version-management/deployment-view.svg)

**图5：版本维护管理部署视图**

<details>
<summary>部署视图 PlantUML 源码</summary>

```plantuml
@startuml deployment-view
skinparam nodeBackgroundColor #F8F9FA
skinparam artifactBackgroundColor #E3F2FD

node "Git 仓库与 CI" as repo {
  artifact "Version Catalog" as catalog
  artifact "签名与测试证据" as evidence
}

node "发布制品仓库" as registry {
  artifact "OCI 镜像与 Chart" as artifacts
  artifact "签名 Catalog 快照" as snapshot
}

node "运维主机（无常驻控制面）" as admin {
  artifact "可选 Upgrade Planner" as planner
  artifact "原生 Helm / Runbook" as helm
}

node "Kubernetes 集群（Online/Offline）" as k8s {
  artifact "Unified Chart + VersionLedger" as chart
  artifact "RC / OC / Workflow Designer" as apps
  artifact "后续可选组件" as future
}

node "Compose 主机（Offline）" as compose {
  artifact "自包含 Bundle + VersionLedger" as bundle
  artifact "OpenAN 容器" as containers
}

database "内置或外部\nPostgreSQL / MySQL" as db

catalog --> evidence
evidence --> snapshot
snapshot --> planner
snapshot ..> chart : 发布投影
snapshot ..> bundle : 发布投影
artifacts --> k8s : Online 拉取或离线导入
artifacts --> compose : 离线 Bundle
planner --> k8s
planner --> compose
helm --> k8s : native-safe 升级
apps --> db
containers --> db
future --> db : 按 Release 声明
@enduml
```

</details>

版本核心只存在于发布流水线、运维主机和自包含制品中，不引入常驻版本服务。Online 与 Offline 的区别仅是 Catalog/制品获取方式。

### 6.3 DFX 设计

| 维度 | 设计 |
|---|---|
| 可靠性 | 写前校验、升级锁、确定性计划、幂等重试、最后成功 BOM、上一 BOM 保留、失败禁止自动 cleanup |
| 安全性 | Catalog/制品签名、source attestation、Digest 固定、显式撤销、秘密信息禁止落盘、现场修改标记 custom |
| 兼容性 | Values/API/数据 Schema/认证契约分层版本化；组件和基础设施范围由证据约束 |
| 离线能力 | 包内签名 Catalog、全部中间制品写前检查、禁止静默联网补全、记录离线所用 Catalog Digest |
| 可服务性 | `operationId/planDigest` 贯穿计划和账本；输出期望/实际版本、漂移原因、缺失证据和修复建议 |
| 可测试性 | Schema 单测、Catalog Golden、投影一致性、Planner/Native Conformance、真实 K8s/Compose、故障注入 |
| 易用性 | 简单升级可直接使用 Helm；复杂路径输出中间 Release、制品清单、停机与备份要求 |
| 可扩展性 | 新组件通过 Registry 注册；依赖 DAG、组件转换和 Target 能力均数据驱动 |
| 性能 | 本地版本解析不依赖远程控制面；Catalog 按 Digest 缓存；网络检查不改变确定性计划 |
| 可维护性 | BOM、Profile、Edge、Evidence 分层，避免全量笛卡尔积大表；所有 Supported 项可追溯 |

## 7. 发布与验收测试

### 7.1 测试矩阵

| 测试层 | 必测内容 | 通过条件 |
|---|---|---|
| Schema 单测 | 非法版本、浮动 Tag、缺 Digest、重复 Release、未知平台、秘密字段 | 全部按预期拒绝 |
| Catalog 测试 | 快照不可变、签名、撤销、旧快照离线解析 | 在线/离线相同快照得到相同结果 |
| Registry 扩展测试 | 注册 Portal/Knowledge/Observability，执行 `add/remove` 规划 | 无需修改核心 Schema，不虚构旧版本 |
| Resolver 测试 | BOM 解析、Profile 选择、Revoked/EOL、未知组合 | 无明确支持关系时 fail-closed |
| Upgrade Graph 测试 | Patch 跨版、Minor 逐级、多 Minor、降级、缺边 | 路径确定，禁止跳过或普通降级 |
| Projection 测试 | Chart/Compose 投影与 Catalog 对比 | 未批准差异为零 |
| Native Helm 测试 | 简单 Patch、账本缺失、Schema 变化、手工 Chart 修改 | 仅 native-safe 边成功，其余阻断 |
| Kubernetes 实测 | `1.33/1.34 × amd64/arm64 × PG/MySQL × bundled/external` | 仅通过组合标 Supported |
| Compose 实测 | 精确认证工具集、两种数据库、两种架构 | 仅通过组合标 Supported |
| Legacy Migration | Online/Offline 双 Chart、旧 Compose、缺失账本 | 迁移后可识别、数据可读、核心功能通过 |
| Rollback 测试 | 资源回滚、可逆迁移、不可逆恢复、恢复条件被清理 | 不夸大 Helm 回滚能力，失败保留现场 |
| 漂移故障注入 | 同 Tag 重推、模板修改、Schema 漂移、finalize 失败 | 均能检测并阻断后续受管升级 |
| 发布门禁测试 | Candidate → Supported → Maintenance → EOL/Revoked | 无证据不得提升状态 |

### 7.2 首基线转为 Supported 的最低门禁

1. 统一 Chart `0.2.0` 已打包、签名并记录 Digest。
2. Compose 投影和 Bundle Digest 已生成。
3. RC/OC/Workflow Designer 的 source attestation 已签署。
4. PostgreSQL/MySQL 的内置与外部 Profile 已完成相应测试。
5. 两种架构均有真实环境证据。
6. RC/OC/Workflow Designer 的 API、认证、配置、探针和核心功能验证通过。
7. Schema 指纹算法、初始指纹和迁移识别规则已验证。
8. Legacy Migration 至少各完成一次 Online、Offline Kubernetes、Compose 演练。
9. 原生 Helm 与 Planner 对同一 native-safe 边的结果一致。
10. 文档中的不兼容、未认证和支持版本声明已根据证据统一修正。

## 8. 增量变更影响分析

### 8.1 变更基线与范围

- 两套同名同版本但内容不同的 Kubernetes Chart；
- Compose 独立 `image-tags.json` 与安装逻辑；
- 现有 Offline `image-tags.env`、`infra-images.list`、`SHA256SUMS`；
- 现有统一安装契约设计中的 `ArtifactPlan`、Canonical Config、Target Adapter 和生命周期模型；
- 存量安装没有统一 BOM、版本账本、Schema 版本和升级图。

本次未使用 CodeGraph；现状理解依据为仓库文档、源码 Read/Grep 和公开 Registry 只读核查。

### 8.2 影响面

| 影响对象 | 影响 | 程度 | 缓解 |
|---|---|---|---|
| Online/Offline Chart | 合并为统一 Chart `0.2.0`，Values 和资源语义变化 | 高 | Canonical Values、显式迁移、真实集群回归 |
| Online/Offline 安装入口 | 接入 Catalog/账本/兼容校验 | 高 | 先 shadow/plan，后切换受管入口 |
| Compose Bundle | 增加版本投影、账本和 Digest 固定 | 高 | 保留旧 `image-tags.json` 适配器 |
| 离线构建 | 浮动 Tag 改精确 Tag/Digest，增加签名快照 | 高 | 包内完整性和架构检查，禁止静默联网 |
| 存量数据库 | 增加 Schema 身份和迁移关联 | 高 | 先指纹盘点，不自动执行迁移 |
| CI/发布 | 增加 BOM、Profile、Edge、Evidence 校验 | 中 | Candidate 门禁，分阶段提升 |
| 文档 | 现有不兼容声明、K8s/Helm 版本说明需统一 | 中 | 以认证结果为准同步修正 |
| 后续组件仓库 | 需要注册组件、源码、契约和制品 | 中 | 数据驱动扩展，不改核心 Schema |

### 8.3 兼容性与迁移

- 对外契约：统一 Chart Values 是不兼容变更，必须通过 Canonical Values 和显式适配器迁移；未知或冲突字段 fail-closed。
- 数据与状态：首阶段只读盘点 Schema，不自动执行 DDL、数据重写或删除。
- 升级与回滚：Legacy 只进入 Migration，不伪装成普通 Upgrade；只有证据完备的 UpgradeEdge/RollbackEdge 才能执行。
- 并存期：Catalog、旧 `image-tags.json/env` 和旧入口通过适配器并存；统一 Chart 不与旧双 Chart 共用相同版本坐标。
- 现场修改：允许应急，但重新计算 Digest 并标记 custom/drifted，不纳入官方兼容承诺。

### 8.4 回归焦点

1. Online/Offline 相同 Chart Digest 渲染结果只在声明的 Values/Provider 维度不同。
2. RC/OC/Workflow Designer 的环境变量、Secret、挂载、探针和认证契约与镜像实际能力一致。
3. PostgreSQL/MySQL 的内置和外部模式均保持数据可读。
4. 离线包在断网条件下可验证 Catalog、Digest、架构和全部中间制品。
5. 原生 Helm 与 Planner 在 native-safe 边上产生一致的 BOM、账本和实际资源结果。
6. 现场修改、同 Tag 重推、Schema 漂移和 finalize 失败均能阻断下一次受管升级。
7. 新增后续组件只产生 `add` 转换，不改变旧 BOM，不虚构源版本。

### 8.5 影响结论

**须分阶段落地。** 统一 Chart 和可信版本账本不能在未经验证的情况下一次性替换所有入口。

1. 只读阶段：引入 Catalog Schema、公开制品盘点和版本报告，不改变部署行为。
2. 认证阶段：形成 `1.0.0 Candidate`，完成统一 Chart、Compose 投影和契约测试。
3. Kubernetes 阶段：完成 Online/Offline Legacy Migration、原生 Helm 和回滚测试。
4. Compose 阶段：完成旧清单适配、数据保留、升级和恢复测试。
5. 受管发布阶段：将证据完备的 BOM/Profile/Edge 提升为 Supported。
6. 扩展阶段：后续 Release 再引入 Portal、Knowledge Service、Observability Center。

任何阶段失败都保留旧安装路径和数据，不自动执行不可逆迁移或旧制品清理。

### 8.6 文档与实现一致性约束

1. 本文描述目标架构；现有实现能力以源码、部署结果和认证证据为准。
2. 修改 Catalog Schema、组件契约、升级边语义、生命周期状态或原生 Helm 边界时，必须同步评审并更新本文。
3. 修改统一 Chart、Compose 投影或版本账本格式时，必须同步更新对应 Schema、Golden 基线和契约测试。
4. 公开制品的 Tag 可以变化，正式 Release 必须以签名 BOM 中的 Digest 为准；文档中的 Candidate 数据不得直接作为生产升级依据。
5. Candidate 转为 Supported 时，必须同步更新 Catalog 状态、证据引用和本文中的基线状态，不能只更新安装脚本或说明文字。
6. 文档与代码发生暂时差异时，不得通过删除测试、弱化错误或省略不兼容项来制造一致；必须明确差异、责任方和收敛门禁。

## 9. 关键设计决策

| 编号 | 已定结论 | 理由 |
|---|---|---|
| D1 | 版本维护覆盖 Online/Offline Kubernetes 与 Compose；Binary 仅识别，不承诺升级 | 对齐当前维护范围和 Binary 历史安装边界 |
| D2 | 允许维护窗口，不承诺 RC/OC 零停机 | 尊重单写者、单实例和持久化状态现状 |
| D3 | 每个 OpenAN Release 是不可变完整 BOM；单组件升级也必须落入认证 BOM | 避免任意组合导致矩阵失控 |
| D4 | Patch 可跨，Minor N→N+1，多 Minor 依次经过中间 Release | 控制迁移复杂度并保证路径可验证 |
| D5 | N/N-1 完整支持，N-2 仅维护，之后 EOL | 平衡用户窗口与维护成本 |
| D6 | 只承诺回滚到升级前 BOM，不支持任意版本降级 | 防止把 Helm 回滚误解为数据回滚 |
| D7 | 受管模式未知组合、路径、环境和证据失败时硬阻断 | 未认证组合不能进入生产支持路径 |
| D8 | 镜像与 Chart 使用精确 Tag + Digest，多架构同时记录 Index 和平台 Manifest | 防止同名 Tag 内容变化和架构误配 |
| D9 | 历史安装先迁移到可信基线，不回填任意旧 Tag 的兼容承诺 | 历史 Tag 缺少完整构建和兼容证据 |
| D10 | 使用分层矩阵、认证 Profile 和发布证据 | 避免大矩阵膨胀和无证据组合 |
| D11 | 首基线为 OpenAN `1.0.0 Candidate`，现有 `v1.0.0` 制品重新按契约认证 | 不凭 Tag 或旧注释预判兼容，也不直接宣称支持 |
| D12 | 首基线只认证 Workflow Designer；Portal 后续通过新 Release 引入 | 控制首基线范围，保持旧 BOM 不可变 |
| D13 | Catalog 使用 Git 事实源和签名快照，离线包携带相同快照 | 保证在线/离线一致、可审计 |
| D14 | 当前版本通过账本与运行实况交叉识别 | 同时发现状态文件失真和手工漂移 |
| D15 | Online/Offline 首基线即使用统一 Chart `0.2.0` | 避免将双 Chart 技术债写入长期契约 |
| D16 | BOM 不可变，Catalog 快照版本化，撤销显式记录 | 支持后续认证扩展且不篡改历史 |
| D17 | 同时认证 PG15/MySQL 8.4、内置/外部模式；首基线 MySQL 固定 `8.4.3` | 覆盖现有部署形态并避免浮动 Tag |
| D18 | Kubernetes 候选 `1.33–1.34`，Helm `3.19.x`，架构覆盖 amd64/arm64 | 对齐当前离线工具链和公开多架构制品 |
| D19 | Compose 最低版本仅作预检，Supported 只接受精确认证工具组合 | 防止把开放范围误当完整支持 |
| D20 | 历史制品使用发布方签名 source attestation，后续由 CI 生成证明 | 建立源码 Commit 与镜像 Digest 的可信映射 |
| D21 | Chart/Bundle 自包含，升级器可选；仅 native-safe 边允许直接 Helm | 防止升级器 Bug 成为唯一升级阻塞点 |
| D22 | 现场修改 Chart/Bundle 后标记 `custom/drifted` | 保留应急能力，同时防止身份和证据失真 |
| D23 | 后续组件通过 Registry 和 `add` 转换扩展 | 支持 Portal、Knowledge Service、Observability Center 等演进 |

## 10. 方案自评估

| 评估维度 | 评分（1–5） | 说明 |
|---|---|---|
| 需求覆盖度 | 5 | SR1–SR8 均有架构、数据模型、契约和验收映射 |
| 架构先进性 | 5 | 借鉴 Helm、Kubernetes 和 Cluster API，并增加自包含投影与可选 Planner 以避免升级器单点阻塞 |
| 风险可控性 | 4 | 对双 Chart、历史制品、数据迁移和漂移均有缓解；首基线仍需真实测试 |
| 可执行性 | 4 | 数据模型、路径、失败处理和发布门禁明确，实施仍需分阶段完成 |
| DFX 完备性 | 5 | 覆盖可靠性、安全、兼容、离线、可服务性、可测试性和可扩展性 |
| 增量影响完备性 | 5 | 包含影响面、迁移、回归焦点和分阶段门禁 |
| 首基线证据完备性 | 3 | 公开制品 Digest 已核实；统一 Chart、attestation 和真实环境证据仍是发布门禁 |

## 11. 修改日志

| 日期 | 说明 |
|---|---|
| 2026-12-29 | 初版：版本维护架构、真实 Candidate 基线、分层兼容矩阵、升级路径和契约规则 |
| 2026-12-29 | 正式化：补充文档信息、术语、模块接口、错误契约、图标题和实现一致性约束；不进入实施 |

## 12. 参考目录

| 标题 | 链接或路径 | 与本方案关系 |
|---|---|---|
| [Helm Charts](https://helm.sh/docs/topics/charts/) | 官方规范 | 采纳 Chart `version/appVersion/kubeVersion` 分离、Chart 依赖和 Values Schema 思路 |
| [Kubernetes Version Skew Policy](https://kubernetes.io/releases/version-skew-policy/) | 官方规范 | 借鉴版本偏差、升级前置条件和组件升级顺序契约 |
| [Cluster API Support Matrix](https://cluster-api.sigs.k8s.io/reference/versions.html) | 官方支持矩阵 | 借鉴 Release 支持窗口、契约版本、兼容矩阵和跨版本升级边界 |
| [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html) | 官方规范 | OpenAN、Chart 和组件版本规范化基础 |
| [OpenAN 安装体系统一契约架构变更设计](installation-contract-unification-design.zh.md) | 仓内设计文档 | Canonical Config、Artifact Provider、Target Adapter 和生命周期内部基线 |
| [HTTP/HTTPS、认证和数据库部署契约](../TRANSPORT_DEPLOYMENT.zh.md) | 仓内部署契约 | 当前认证、数据库、源码 Revision 和部署约束基线 |
