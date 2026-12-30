# Online/Offline LLM 配置执行语义统一设计

- 日期：2026-12-16
- 范围：`containerized/online-install` 与 `containerized/offline-install` 的 LLM 配置资源生命周期、密钥管理、重跑更新、存量迁移、Pod 滚动与验收
- 关联问题：GitHub `project-openan/openan-installation#75`

## 1. 背景

online 与 offline 安装器当前对 LLM 配置使用不同的资源模型和执行语义：

- online 向导自行创建并复用外部模型 ConfigMap，将 LLM API Key 与管理员、集成密钥存放在同一个 runtime Secret 中；
- offline 使用共享 `openan-llm-keys` Secret，由 Chart 从 values 渲染模型 ConfigMap；
- 两边的重跑、密钥轮换、A2AT 能力、Pod 滚动和文档流程不一致；
- 旧逻辑存在重新输入 LLM 配置却不生效、修改密钥需要删除 runtime Secret 并重置其他凭证、外部 models ConfigMap/Secret 更新后 Pod 不滚动等问题。

本设计统一两边对 LLM 配置的执行语义和资源模型，同时保证存量升级安全、可回滚、可验证。

## 2. 目标与非目标

### 2.1 目标

1. online/offline 使用相同的 LLM 资源命名、Secret key 命名、values 结构和更新语义。
2. 两边均支持每个组件的 chat/embed/rerank，以及 orchestration 的 A2A-T SDK negotiation LLM（A2AT）。
3. 重跑并重新配置 LLM 后，新模型、URL、密钥应当自动应用到运行的 Pod。
4. 修改 LLM 密钥不修改数据库、管理员、runtime、集成凭证和 TLS Secret。
5. 模型定义、密钥和 Helm 释放之间具备明确的所有权、失败恢复、回滚与清理边界。
6. 渲染失败的 Chart 或 values 必须在产生集群副作用前被阻止。
7. 存量安装有明确的显式迁移路径，后续功能更新不再兼容旧格式逻辑。

### 2.2 非目标

1. 不统一数据库、管理员、TLS 等非 LLM Secret 的轮换方式；它们继续沿用各自现有策略，但统一遵守资源所有权与“不覆盖非自有资源”原则。
2. 不支持降级回旧版本安装器，不支持新旧安装器在同一 release 上交替运行。
3. 不尝试在 Helm 升级与外部 Kubernetes Secret 更新之间实现跨资源事务；通过不可变 revision 资源避免不一致状态。
4. 不改变业务镜像自身的 LLM 调用协议，只统一部署配置来源和资源生命周期。

## 3. 核心执行不变量

1. **单一模型事实源**：非秘密模型定义只存在于 Chart 渲染的 `models.yaml` 中；Chart values 或显式的 `modelsConfigMap` 二者只能有一个生效来源。
2. **密钥独立**：LLM API Key 只存在于安装器所有的独立 Secret 中，不进入 values、日志、命令参数、配置文件或 runtime Secret。
3. **不可变 revision 资源**：每次配置 LLM 都生成新的组件 revision 和对应的 revisioned Secret；旧 Helm release 继续引用旧名称。
4. **所有权前置**：任何资源写入前必须先完成 Helm ownership 和安装器 ownership 预检；非自有资源冲突时零副作用失败。
5. **先验证后变更**：先完成 values 生成和真实 `helm lint`/`helm template` 校验，再创建任何 Kubernetes 资源。
6. **升级失败保持旧状态可用**：新资源使用新名称，在 Helm 升级成功前不影响旧 release、旧 Pod 和旧 Secret。
7. **退役优先于删除**：旧资源升级成功后仅标记退役，保留回滚所需资源；物理清理必须显式执行。
8. **确定性滚动**：model/url 或 secret 引用变化必须改变 Deployment Pod template 校验值，触发受影响组件滚动。

## 4. 统一资源与数据模型

### 4.1 资源归属

| 资源 | 所有者 | 命名 |
|---|---|---|
| 模型配置 ConfigMap | Chart | `registry-center-models`、`orchestration-center-models` |
| 自定义模型覆盖 | 运维预创建 | 通过 `registry.modelsConfigMap` / `orchestration.modelsConfigMap` 指定 |
| RC LLM 密钥 Secret | 安装器 | `<release>-rc-llm-keys-<llmRevision>` |
| OC LLM 密钥 Secret | 安装器 | `<release>-oc-llm-keys-<llmRevision>` |

`llmRevision` 为非秘密字符串，格式为 `rev-<16位小写十六进制>`。每个组件在一次 LLM 配置操作中生成独立 revision。

### 4.2 LLM 密钥 Secret 结构

Registry Secret：

```text
<release>-rc-llm-keys-<rev>
  registry-llm-chat-api-key
  registry-llm-embed-api-key      # 仅在配置 embed 时存在
  registry-llm-rerank-api-key     # 仅在配置 rerank 时存在
```

Orchestration Secret：

```text
<release>-oc-llm-keys-<rev>
  orchestration-llm-chat-api-key
  orchestration-llm-embed-api-key
  orchestration-llm-rerank-api-key
  orchestration-a2at-api-key      # 仅在配置 A2AT 时存在
```

Secret 使用 `Opaque` 类型，数据只通过 `kubectl` stdin 的 JSON 文档提交。Secret 中只包含当前启用的能力；清空某项能力后生成的新 Secret 不包含该能力对应的 key。

### 4.3 统一 values 结构

安装器每次生成完整、规范的模型能力字段，不依赖 Helm 深合并补齐。未启用或被清空的能力统一使用空 model/url 和空 Secret 引用：

```yaml
registry:
  runtimeSecret: <release>-rc-runtime
  llmRevision: rev-<hex>
  llm:
    chat:
      provider: openai_compatible
      model: <model or "">
      url: <url or "">
      existingSecret: <release>-rc-llm-keys-<rev> or ""
      existingSecretKey: registry-llm-chat-api-key or ""
    embed:
      provider: openai_compatible
      model: <model or "">
      url: <url or "">
      existingSecret: <release>-rc-llm-keys-<rev> or ""
      existingSecretKey: registry-llm-embed-api-key or ""
    rerank:
      provider: openai_compatible
      model: <model or "">
      url: <url or "">
      existingSecret: <release>-rc-llm-keys-<rev> or ""
      existingSecretKey: registry-llm-rerank-api-key or ""
orchestration:
  runtimeSecret: <release>-oc-runtime
  llmRevision: rev-<hex>
  llm:
    chat:
      provider: openai_compatible
      model: <model or "">
      url: <url or "">
      existingSecret: <release>-oc-llm-keys-<rev> or ""
      existingSecretKey: orchestration-llm-chat-api-key or ""
    embed:
      provider: openai_compatible
      model: <model or "">
      url: <url or "">
      existingSecret: <release>-oc-llm-keys-<rev> or ""
      existingSecretKey: orchestration-llm-embed-api-key or ""
    rerank:
      provider: openai_compatible
      model: <model or "">
      url: <url or "">
      existingSecret: <release>-oc-llm-keys-<rev> or ""
      existingSecretKey: orchestration-llm-rerank-api-key or ""
  a2atLlm:
    provider: openai or ""
    model: <model or "">
    baseUrl: <url or "">
    existingSecret: <release>-oc-llm-keys-<rev> or ""
    existingSecretKey: orchestration-a2at-api-key or ""
```

规则：

- 可选 embed/rerank 的 Chart 默认 model/url 改为空字符串；不得在未配置时渲染占位 embed/rerank 模型。
- Chart 模型模板只在对应能力 model 非空时输出该能力。
- Chart Deployment 只在对应能力 `existingSecret` 非空时注入 `LLM_<CAP>_API_KEY`；A2AT 同理注入 `A2AT_LLM_API_KEY`。
- 安装器不生成 inline `apiKey` 字段。
- Chart 对 model、url、provider、LLM Secret 名称/key、revision 进行显式 YAML 字符串引用；`llmRevision` 始终按字符串处理。
- Deployment Pod template 同时保留 `checksum/config`、`checksum/models` 与 `checksum/llm`：
  - 模型/URL 变化通过模型模板校验值触发滚动；
  - 仅密钥 or revision 变化通过 `checksum/llm` 触发滚动；
  - 当 `modelsConfigMap` 覆盖模型文件时，手工 values 通过变更 `llmRevision` 触发滚动。

### 4.4 模型定义单一来源

- 两边 Chart 都以 `models.yaml` / Chart 渲染的模型 ConfigMap 为唯一权威模型定义来源。
- offline Chart 删除 configmap 中的 legacy `LLM_CHAT_MODEL`、`LLM_CHAT_URL`、`LLM_EMBED_MODEL`、`LLM_EMBED_URL`、`LLM_RERANK_MODEL`、`LLM_RERANK_URL` 环境变量；不再维护第二套模型配置。
- offline registry Chart 与 online Chart 对齐，支持 `registry.modelsConfigMap`：
  - 非空时不渲染默认 `registry-center-models` ConfigMap；
  - Deployment 模型卷引用指定的 ConfigMap 名称；
  - `modelsConfigMap` 覆盖场景要求由运维提供完整合法的 `models.yaml`。
- 两边 Chart 的模型模板、Deployment 注入、A2AT ConfigMap 字段与校验规则保持一致。

### 4.5 资源所有权元数据

新资源只写统一所有权元数据：

```yaml
metadata:
  labels:
    app.kubernetes.io/managed-by: openan-installer
  annotations:
    openan.kubernetes.io/installer: online | offline
```

- 正常安装/重跑流程只识别统一所有权元数据。
- 旧安装器标签（`openan-online-installer`、`openan-offline-installer`）只在一次性显式迁移命令中识别，正常安装流程不保留旧标签适配分支。
- 迁移命令为旧资源补齐统一所有权元数据并移除旧标签；需要保留的旧 LLM 资源同时带 annotation `openan.kubernetes.io/lifecycle: deprecated`，供显式清理识别。
- 不支持旧安装器降级；文档明确说明。

## 5. 共享契约模块

### 5.1 模块位置与分发

- 仓库唯一实现：`containerized/common/llm_contract.py`
- 只使用 Python 标准库，无第三方依赖；兼容安装器要求的 Python 3 环境。
- online 安装器直接导入该模块。
- offline bundle 构建脚本将模块复制到 `$BUNDLE/scripts/lib/llm_contract.py`；offline 安装器通过 `$SCRIPT_DIR/lib/llm_contract.py` 加载。
- bundle 构建脚本增加显式复制步骤和校验；bundle 自检/契约测试验证模块存在且可导入。

### 5.2 模块职责（深模块接口边界）

模块对外只暴露少量高阶操作，把所有权、命名、序列化、迁移、清理复杂度封装在内部：

1. **LLM 配置规范化与命名**
   - 校验组件/能力/model/url/key 输入；
   - 生成组件 `llmRevision`；
   - 生成 `<release>-<rc|oc>-llm-keys-<rev>` Secret 名称；
   - 生成能力 key 名称映射；
   - 生成 canonical values 结构。
2. **结构化 values 输出**
   - 输出可被 Helm 直接读取的 JSON/YAML；
   - 所有字符串安全序列化，不经 shell 字符串拼接。
3. **资源所有权判定**
   - 基于统一标签/annotation 判定自有资源；
   - 提供 Helm ownership 预检结果；
   - 冲突返回明确错误且不产生副作用。
4. **资源提交**
   - 生成 Secret 文档并仅经 `kubectl create/replace -f -` stdin 提交；
   - 不从 Secret 值构造 argv、日志、错误或 values。
5. **退役与清理**
   - Helm 升级成功后把旧 revision/legacy 资源标记为 deprecated；
   - 显式 cleanup 或 uninstall 时，仅物理删除带安装器所有权的 deprecated 资源；
   - 清理失败返回脱敏告警并保留资源。
6. **一次性迁移适配**
   - 独立命令 `migrate-legacy`，仅该命令包含旧标签/旧资源布局知识；
   - 先 `--dry-run` 列出计划，再执行标签统一和旧 LLM 数据到 canonical revisioned Secret 的迁移；
   - 输出 `0600` 非秘密 handoff JSON 供安装器在 `keep` 模式使用；handoff 不包含任何 API Key。

模块接口约定所有写操作在失败时保持幂等或零副作用；所有错误明确区分“参数错误、渲染错误、所有权冲突、集群操作失败、清理失败”。

## 6. 统一执行流程

### 6.1 前置门禁顺序

任何安装/重跑流程必须按以下顺序执行：

```text
1. 收集/继承 LLM 配置
2. 共享模块生成 canonical values + 新 revision + Secret 计划
3. helm lint / helm template 校验生成 values 和两套 Chart 渲染结果
4. 只读预检：
   - Chart 管理 ConfigMap 的 Helm ownership
   - 目标 Secret/资源的安装器 ownership
   - 模型 ConfigMap override 前置资源
5. 创建新的 revisioned LLM Secret（仅 create，不覆盖现有）
6. 调用 helm upgrade --install
7. 成功后标记旧资源 deprecated
8. 后续仅显式 cleanup/uninstall 执行物理清理
```

步骤 1-4 失败时不得创建/修改任何集群资源。

### 6.2 首次安装

- 配置 LLM：生成新 revision、新 LLM Secret、Chart 渲染模型 ConfigMap，Helm 安装。
- 选择 skip：生成占位 chat 模型配置（现有占位语义），不创建 LLM Secret；Chart 使用占位模型启动。

### 6.3 已有安装重跑：configure/now

- 用户输入新的 LLM 配置。
- 生成新的组件 revision 和 revisioned Secret，生成完整 canonical values。
- Helm 升级后 Deployment `checksum/llm`、`checksum/models` 变化触发滚动。
- 旧 revision Secret 不删除，标记 deprecated，保证旧 Helm revision 可回滚。
- 非 LLM Secret（runtime、db、admin、credentials、TLS）复用现有逻辑，不被修改。

### 6.4 已有安装重跑：skip/keep

- 从当前 Helm release values 继承 LLM 相关配置，包括模型/URL/Secret 引用/revision。
- 不创建新 Secret，不改变 LLM 配置，不降级为占位。
- 若当前 release 仍使用 legacy LLM 资源，必须先运行一次性 `migrate-legacy`；迁移后的 handoff 可作为 keep 的配置来源。
- 其他配置（镜像 tag、存储、组件等）可正常更新。

### 6.5 显式清空 LLM（clear）

- 必须由显式用户操作触发（交互选择 clear 或 non-interactive/offline 配置显式指定）。
- 生成不使用 LLM Secret 引用的占位 values。
- Helm 成功后旧 LLM Secret 标记 deprecated，不立即物理删除。
- 不因普通 rerun skip 隐式触发清空。

### 6.6 清空单个可选能力

- 重新 configure 时若 embed/rerank/A2AT 未配置或清空：
  - values 中对应 model/url/Secret 引用写成空字符串；
  - 新 revisioned Secret 不包含对应 key；
  - Chart 渲染不输出对应模型块，Deployment 不注入对应 env；
  - 旧 revision Secret 保留至显式清理，不影响回滚。

### 6.7 失败处理

- Helm render/lint 失败：在步骤 3 失败，无 Secret/values 写入。
- ownership 预检失败：步骤 4 失败，无资源写入；错误包含冲突资源名、当前 owner 和修复建议。
- Secret 创建失败：使用新名称失败，不影响旧 release；旧 release 仍可运行。
- Helm upgrade 失败：新 revision 资源未被任何已发布 release 引用；旧 release、旧 Secret、旧模型继续可用；重跑重试创建新的 revision 或复用本次未引用资源。
- 成功后退役标记失败：不得删除任何旧资源，输出脱敏告警；当前新 release 继续运行。
- 显式清理失败：输出脱敏告警并保留旧资源，不使当前运行中的安装失败。

## 7. offline 完整能力对齐

### 7.1 config.env 与交互提示

offline 在现有 chat 配置项基础上新增：

```text
REGISTRY_EMBED_MODEL / REGISTRY_EMBED_URL / REGISTRY_EMBED_APIKEY
REGISTRY_RERANK_MODEL / REGISTRY_RERANK_URL / REGISTRY_RERANK_APIKEY
ORCH_CHAT_MODEL / ORCH_CHAT_URL / ORCH_CHAT_APIKEY               # 已有
ORCH_EMBED_MODEL / ORCH_EMBED_URL / ORCH_EMBED_APIKEY
ORCH_RERANK_MODEL / ORCH_RERANK_URL / ORCH_RERANK_APIKEY
ORCH_A2AT_MODEL / ORCH_A2AT_BASE_URL / ORCH_A2AT_APIKEY
LLM_MODE=configure|keep|clear
```

- 交互提示支持配置/保留/清空模式以及各能力输入；与 online 字段语义一致。
- `LLM_MODE` 省略时的兼容规则：任一 LLM 模型字段非空视为 `configure`；均未提供时，首次安装视为 skip/占位，已有 release 视为 `keep`。
- 非交互 `config.env` 值写入 parser 白名单；API Key 不进入日志与 values。
- 含 API Key 的 `config.env` 要求权限 `0600`；权限过宽拒绝执行或强制修正后继续。
- values 输出仅通过共享模块结构化序列化，不使用 Bash 字符串拼 YAML。

### 7.2 offline 旧能力/旧资源迁移

- 旧 `openan-llm-keys` 中的 `registry-chat`、`orch-chat` 由一次性迁移命令映射到 canonical key 名称。
- 旧 runtime Secret 中历史 `LLM_*` 键迁移后只用于生成新 revisioned Secret，迁移后旧 runtime Secret 不再被新 release 引用。
- 旧模型 values（chart 渲染模型 ConfigMap）由安装器读取当前 Helm release values 后转换为 canonical values；不存在第二来源。
- 旧资源在新 Helm 升级成功后标记 deprecated，物理删除走显式清理。

## 8. 存量迁移、回滚与生命周期

### 8.1 显式迁移命令

提供独立迁移入口（共享模块）：

```bash
python3 containerized/common/llm_contract.py migrate-legacy \
  --namespace <ns> --release <release> --dry-run
python3 containerized/common/llm_contract.py migrate-legacy \
  --namespace <ns> --release <release> --handoff <path>
```

执行内容：

1. 扫描旧标签资源（仅迁移模块内维护旧标签映射表）；
2. dry-run 输出将读取/迁移的资源清单，不打印 Secret 值；
3. 校验旧资源属于已知安装器布局，不处理无旧标签资源；
4. 读取旧 LLM Secret/runtime/模型配置到进程内存，生成 canonical revisioned Secret（经 stdin 写入 Kubernetes）；
5. 将旧非 LLM Secret 的资源所有权元数据统一为新标签并移除旧标签；
6. 保留旧 LLM 资源、补齐统一所有权元数据并标记 `openan.kubernetes.io/lifecycle: deprecated`，不立即删除；
7. 输出非秘密 handoff JSON（`0600`），内容只包括模型/URL/Secret 名称/revision 引用，不含 API key。

### 8.2 回滚

- 新 release 使用新 revisioned Secret，旧 Helm revision 继续使用旧 Secret/旧模型 ConfigMap。
- 旧资源在升级成功后只标记 deprecated，不物理删除，保证 `helm rollback` 到迁移前 revision 仍可启动旧 Pod。
- `--cleanup-legacy` 或 uninstall 才物理清理 deprecated 资源；执行前打印清理清单，清理只作用于带安装器所有权的资源。
- 文档明确：显式清理后不再支持回滚到清理前 revision。

### 8.3 清理责任

- 清理失败不阻断当前安装成功状态；输出脱敏告警和人工处理命令。
- 卸载流程可清理带安装器所有权的 deprecated/canonical 资源；不删除无所有权资源。
- 旧标签/旧布局适配仅存在于迁移模块，后续新增能力不再修改旧标签逻辑。

## 9. 安全设计

1. Secret 值只在内存和 Kubernetes API stdin 流中传递；禁止：
   - 出现在命令行参数；
   - 出现在日志、异常、stdout/stderr、values、handoff 文件；
   - 写入临时目录或普通文件。
2. `kubectl` 错误输出统一脱敏，不原样回显可能包含 Secret 文档的错误。
3. 含凭据的配置文件强制 `0600`；检查失败时拒绝继续。
4. 迁移读取 Secret 时只读取安装器所有权匹配的资源；旧布局识别只在一次性迁移命令内完成。
5. 清理旧 runtime Secret 单个 key 使用无值 JSON merge patch 删除指定 key，不读取/回显整份 Secret 内容。
6. 所有权判断只是操作安全约束，真实访问控制由集群 RBAC 保证；所有操作需要目标 namespace 的 Secrets/ConfigMaps 权限。

## 10. 验收与测试

### 10.1 共享模块单元测试

- revision 格式与名称长度；
- canonical values 序列化：空能力、全能力、特殊字符、清空能力；
- 所有权判定：统一标签、冲突资源、无标签资源；
- `migrate-legacy --dry-run`/handoff 不含秘密、幂等性、失败不删除旧资源；
- Secret 输出/异常不包含敏感值的脱敏断言。

### 10.2 Helm 渲染契约测试（真实 Helm）

两套 Chart 均执行真实 `helm lint`/`helm template`：

- chat/embed/rerank/A2AT 全组合及空组合；
- 配置后清空可选能力，不出现 placeholder；
- `modelsConfigMap` 覆盖时默认模型 ConfigMap 不渲染，Deployment 引用自定义名称；
- 特殊字符 model/url、纯数字/特殊字符 revision 类型安全；
- `llmRevision` 变化导致两个 Deployment `checksum/llm` 变化；
- A2AT Secret/env/ConfigMap 映射一致；
- offline 无 legacy `LLM_*_MODEL/URL` 环境变量；
- 生成的 canonical values 在真实 Helm lint/template 下零错误。

### 10.3 安装器状态机测试

online/offline 使用相同场景矩阵，基于有状态 fake kubectl + 真实 Helm 模板校验：

1. 首次安装 configure 成功；
2. 首次安装 skip 使用占位模型；
3. 重跑 configure 生成新 revision，部署引用新 Secret/模型，旧 Secret 保留 deprecated；
4. 重跑 keep 保持当前 LLM 配置不变；
5. clear/单能力清空正确移除 values 引用且新 Secret 无旧 key；
6. 非自有资源冲突在写任何资源前失败；
7. `helm lint/template` 失败时零资源副作用；
8. Secret 创建失败、Helm 升级失败后旧 release 仍可用；
9. 迁移命令 dry-run/apply/handoff，旧资源退役；
10. 迁移成功后 `helm rollback` 到旧 revision 仍可启动；
11. 显式 cleanup 只删除安装器所有权资源，清理失败告警不改变当前成功状态；
12. offline bundle 包含共享模块且可独立导入执行。

### 10.4 文档验收

- online/offline QUICKSTART/README 更新重跑、keep/clear、迁移命令、revisioned Secret、回滚与显式清理流程；
- 文档与测试中对资源名、key 名、values 字段、错误语义保持一致；
- 明确旧安装器降级不支持。

## 11. 实施顺序建议

1. 实现 stdlib-only 共享模块及单元测试；
2. 统一两边 Chart：模型模板、A2AT、`modelsConfigMap`、`llmRevision`、checksum、空能力默认值与字符串引用；
3. online 安装器接入共享模块，迁移从外部模型 ConfigMap 到 Chart 模型渲染、revisioned Secret、前置门禁与 keep/clear 语义；
4. offline 安装器接入共享模块，补齐全部 LLM 能力、移除 legacy env、结构化 values 和显式迁移；
5. 增加一次性 `migrate-legacy` 与显式 cleanup；
6. 更新文档、bundle 打包脚本与 CI 验收矩阵，完成失败/回滚/迁移回归。
