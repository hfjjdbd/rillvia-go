# 汐径 Go 扩展 API 1

扩展目录包含 manifest.json 和其中 entry 指定的 JavaScript 文件。安装时确认预览中的来源、摘要和权限。商店摘要只能证明下载内容与索引一致，请独立确认商店是否可信。相同 ID 的本地导入不继承信任。

## 运行与权限

每个 Hook 使用独立的 QuickJS 实例。参数是深冻结的 JSON 对象，始终含 settings。授予 storage:kv 后可读 kv，只包含本扩展的快照。没有文件、网络、计时器或写入宿主的 JavaScript 接口。core:probe_egress 只能由动作请求宿主调用固定探测服务。

- profile:patch 允许执行 onProfileBuild。profile:read_meta 开放 profileMeta 中的内联节点名、类型与 UDP 标志，策略组名、类型、成员与隐藏标志，提供者类型，DNS 开关、模式与 IPv6 标志。rules 按顺序提供前 2000 条规则的类型，不提供域名或参数。避免在节点、组和提供者名称中填写敏感信息。
- ui:dashboard_card 允许通过 renderExtensionCards 调用 onRenderCard。卡片 actions 是 manifest.actions 中已声明的 ID 字符串数组。已启用且获授权的卡片显示在概览底部。管理页可执行全部声明动作。
- 默认堆上限 64 MiB，最高 128 MiB。构建和卡片默认 3 秒，动作默认 10 秒，最高 30 秒。支持同步结果和可用微任务完成的 Promise。每次调用记录最多 64 条、16 KiB 日志。最近一次各 Hook 的报告只存于内存，日志内容对本机用户可见。

- QuickJS 到时主动中断。原生调用未及时退出时，Rust 最多额外等待 100 毫秒。未退出的线程继续占用名额，全进程最多两个，满额立即报错。Dart 构建与卡片调用在 3.5 秒后停止等待，丢弃迟到结果。
- 必填布尔项未声明默认值时，设置表单初始和重置均为关闭，直接保存会写入 false。已有值在打开表单时保留。

## 市场与设置

市场先比较同 ID 扩展的 `originKey`。来源不同会提示「切换来源」，重新授权后清除旧 KV 和设置，安装后需手动启用。同源仅在 SemVer 优先级更高时提示更新，忽略 `+` 后的构建信息。

在已安装卡片上点齿轮修改设置。进入详情的「状态与日志」可执行已启用扩展声明的动作。概览卡片可以展示其中一部分。

`settings` 中的字段按清单顺序显示，支持 `string`、`number`、`boolean`、`select`、`multi_select` 和 `string_list`。列表输入可用回车或加号添加，保存时也会收下尚未提交的非空条目。

- `section` 为分组标题，相邻同名分组共用标题。`description` 在字段标题下显示，`placeholder` 在输入框或单选框为空时显示。
- `multiline` 和 `secret` 默认关闭，仅适用于 `string`，不可同时开启。前者提供三行编辑区，后者提供可切换的遮罩。遮罩仅影响显示，设置仍会写入本地注册表并传给扩展，请勿在示例、日志或默认值中放入真实令牌。

## 声明式补丁

原有脚本覆写和原生配置组装后，宿主按安装顺序逐一合并启用扩展的返回值。后执行的前插规则排在更前面，追加规则排在末尾，传统 upsertProxyGroups 可替换同名非受管组，DNS 策略逐键合并。后续扩展看到已通过校验的结果。config.validate 的可选 validate-extension 标志要求 Core 按实际应用路径解析候选 YAML，不调用 ApplyConfig，也不发布候选代理名列表。解析或执行失败时保留上一份有效配置。安全模式关闭所有 Hook 的调度，丢弃在途结果，已启动的调用受自身超时限制。

```js
function onProfileBuild({settings, profileMeta}) {
  console.info("规则摘要条数", profileMeta?.rules.length);
  return {
    prependRules: ["DOMAIN,example.org,DIRECT"],
    appendRules: [],
    upsertProxyGroups: [{name: "示例组", type: "select", proxies: ["DIRECT"]}],
    patchDns: {nameserverPolicy: {"+.example.org": ["1.1.1.1"]}},
    warnings: []
  };
}
```

仅授予可信扩展 profile:patch。结构校验和 Core 解析可以隔离非法配置，无法保证合法路由或 DNS 服务符合用户预期，也不验证目标网络的可达性。

## V1.1 匿名来源与选集

同源升级新增下列权限时，安装器要求重新授权。来源文件、订阅地址、节点凭据、真实来源名及外部节点名均留在宿主。

- `providers:read_meta` 开放 `profileMeta.profileRef` 和 `providerSources`。每项含 `sourceRef、type、ready、generation、nodeCount`。引用使用本地随机密钥按扩展 ID、安装来源和配置 ID 隔离。节点引用还绑定来源及代际。切卡、更新或来源定义变化后重新核对缓存。`ready: false` 表示等待加载，不能判为全死。
- 动作调用 `core.listProviderNodes`，参数为 `{sourceRef, cursor?, limit?}`。从 0 开始，每页默认 128 个，限制为 1 到 256。返回来源摘要、`total`、`nextCursor` 和仅含 `nodeRef、type、udp` 的 `nodes`。下一页使用返回的游标，null 表示结束。
- 取得 `core:probe_egress` 后调用 `core.probeEgress({sourceRef,nodeRefs,timeoutMs,concurrency})`。每批最多 256 个，不能混入 `nodeNames`。宿主检查归属，Core 复核代际并固定代理实例。结果使用 `nodeRef` 代替 `nodeName`。动作可在 `call.plannedTotal` 声明本次实际要探测的节点总数，分批调用时保持不变。枚举阶段沿用已完成的实测数，实测按批累加，完成时检查总数。未声明总数时使用不定进度。取消后舍弃迟到结果。
- 同时授予 `profile:patch`、`providers:read_meta` 和 `providers:select_group` 后，构建可返回最多 16 条 `providerSelections`。每条仅接受 `groupName`、`groupType`、`sourceRef`、有序且不重复的 `nodeRefs` 和可选 `hidden`、`url`、`interval`、`tolerance`。类型限 `select`、`fallback`、`url-test`。组名不得占用保留名、节点名或已有组名。

```js
function onProfileBuild({profileMeta, kv}) {
  const saved = kv.selection;
  const src = profileMeta.providerSources.find(s => s.sourceRef === saved?.sourceRef);
  if (!src?.ready || src.generation !== saved.generation) return {warnings:["请重新实测"]};
  return {providerSelections:[{
    groupName:"筛选结果", groupType:"select", sourceRef:src.sourceRef,
    nodeRefs:saved.nodeRefs, hidden:false
  }]};
}
```

宿主按单一来源生成 `use` 和有序精确 `filter`，空集不建组，单项 fallback 提示没有备用节点。宿主在应用成功后持久化匿名组与来源的绑定，不记录节点名称。组内手选仅在同一来源且成员仍有效时继承。来源变化或成员淘汰后改选首项。宿主写入 `rillvia-generation` 与 `empty-fallback: REJECT`。内核在成员刷新时核对代际，热更新改名或同名更换端点后立即拒绝流量，直至重新生成有效选集。首次拉取失败时备用内容不参与实测，后台恢复后通知宿主重新构建。`ValidateCandidate` 通过且配置应用后，`lastBuild.groups` 列出组名、来源引用、入选数 `selected`、增删数 `added/removed` 和选择修复标志 `repaired`。预览不发布回执。

静态文件只在受信配置渲染阶段展开同文件 `hosts`，仅允许单跳映射。非字符串、环路、多跳、非法地址、localhost 及其子域、回环、未指定、链路本地和组播地址会被拒绝。缺省 TLS 主机名时保留最初别名。渲染版本按配置 ID、来源名摘要和内容摘要分目录保存。来源页仅允许预览渲染件，请编辑原始来源后重新应用。解析失败时保留当前配置，YAML 错误仅提示类型与行列。全局 hosts 不参与。渲染件与原件一样须按敏感数据保管。

## 多步动作

在 manifest.actions 中声明唯一的 id、label 和可选的 confirmText。两页共用确认和取消逻辑。同一扩展一次只能执行一个动作。只有已启用的扩展能执行，安全模式停止调度并丢弃在途结果。每次调用都新建沙盒，Dart 默认等 10.5 秒，网络探测在两次 JS 调用之间执行，不占用 JS 工作线程。

每步接收 actionId、settings、step（从 0 起）、state 和 stepResult（首次均为 null）。profileMeta 和 kv 仍取决于权限。动作和卡片读取最近应用的配置摘要，预览其他配置不会切换摘要。普通动作在第 8 步结束。获准分页且已有配置快照的动作最多 129 步。返回对象禁止混用两种结构或增加未知字段。

```js
function onAction(ctx) {
  if (ctx.actionId !== "probe_now") throw Error("未知动作");
  if (ctx.step === 0) {
    const nodeNames = ctx.profileMeta.proxies.map(p => p.name).filter(Boolean).slice(0, 256);
    if (!nodeNames.length) return {done:true, message:"没有候选节点"};
    return {done:false, state:{count:nodeNames.length}, call:{
      primitive:"core.probeEgress", args:{nodeNames, timeoutMs:5000, concurrency:2}
    }};
  }
  const results = ctx.stepResult.results;
  return {done:true, message:"完成 " + results.length + "/" + ctx.state.count,
          kvUpdates:{lastProbe:{updatedAt:new Date().toISOString(), results}},
          rebuildProfile:true};
}
```

- done 为 false 时，state 是最多 256 KiB 的 JSON，下一步原样读取。探测原语 core.probeEgress 需要 core:probe_egress。宿主生成独立 requestId，通过 probe.extensionEgress 调用 Go，通过 probe.cancelExtensionEgress 按 ID 取消。
- `nodeNames` 同时要求 `profile:read_meta` 和 `core:probe_egress`。Egress Filter 用 `profileRef` 与 `inlineGeneration` 校验内联缓存，宿主按完整节点定义计算带密钥的摘要。节点名、协议、地址或认证信息变更后需重新实测。`nodeNames` 仅接受节点名，去重后 1 至 256 个。timeoutMs 为单节点总期限，默认 5000，限制在 1000 至 15000。concurrency 默认 2，限制在 1 至 4，所有扩展共享最多 4 个探测名额。仅可探测当前已应用配置顶层 proxies 快照中的节点。猜测外部来源名会被拒绝。通过节点向 GeoJS 请求 HTTPS 地理信息，失败时在剩余时间内尝试 ipwho.is。两家服务会看到出口 IP。无自定义网址、重定向或原始响应。
- 返回 {results, cancelled}。每项仅有 nodeName、ok、ip、country、countryCode、region、city、latencyMs 和 error。延迟为成功请求到达响应头的耗时（毫秒）。失败码为 not_found、timeout 或 failed，原始网络错误不传给 JS。若取消先于登记，Core 最多保存 256 个取消 ID，10 秒过期，命中即删除。取消时 Core 仅返回已完成项，宿主终止动作，不提交部分缓存。
- done 为 true 时可选 message、kvUpdates、kvDeletes 和 rebuildProfile。KV 写入和删除需要 storage:kv，键名长度 1 至 256，同一个键不得同时写入和删除。宿主在一次原子替换中提交，单扩展总量上限 2 MiB。清空示例为 `{done:true, kvDeletes:["lastProbe"], rebuildProfile:true}`。配置重建由上层调度，卡片在动作结束及配置应用后刷新。最近一次动作的总耗时、日志和错误见「详情与日志」。

## 概览卡片

宿主将最近一次已应用配置的构建摘要作为 `ctx.lastBuild` 传入对应扩展的 `onRenderCard`。未构建、扩展变更等待重新应用或无构建钩子时不提供该字段。预览配置不会替换摘要。

- `applied` 表示该扩展构建及校验成功，`patchApplied` 表示实际合入了非空补丁。只有告警的返回不会标为已应用补丁。`warnings` 仅含本扩展的告警，`error` 为脱敏错误或 null。
- 有 `profile:read_meta` 权限时，`groupCountBefore` 记录该扩展执行前的策略组数。提交 DNS 策略时，`dnsPolicyApplied` 表示该扩展写入的策略在最终配置中仍完整保留。AI Guard 还会核对 DNS 总开关和扩展 DoH 设置。卡片反映配置生效状态，不验证远端解析服务的可达性。

```js
function onRenderCard(ctx) {
  return {
    title:"出口统计", subtitle:"按最近一次实测计算",
    badgeText:"本地缓存", badgeTone:"neutral",
    metrics:[{label:"节点数", value:String(ctx.kv.lastProbe?.results.length || 0)}],
    actions:["probe_now"]
  };
}
```

title 必填，最多 80 字符。subtitle 最多 240，badgeText 最多 32。badgeTone 为 neutral、success、warning 或 error。metrics 最多 6 行，label 和 value 必须为字符串，分别最多 48 和 96 字符。actions 是不重复的已声明 ID。可选 `table: {columns, rows}` 仅在状态与日志展示。列标题为 1 到 4 个字符串，每项最多 48 字符。最多 100 行，行宽与列数相同，单元格最多 128 字符，按纯文本显示。无有效卡片时概览不留空位。

## 安装官方示范

在「扩展 → 添加扩展 → 导入本地目录」选择包含 manifest.json 的目录，核对权限并确认安装。四个包均为 API 1。AI Guard 1.0.0 和 Egress Filter 1.2.0 沿用 GPL-3.0-or-later，月度配额守卫 1.0.0 与网络自适应 1.1.0 使用 GPL-3.0。

1. **extensions/ai-guard** 默认开启 OpenAI、Anthropic、Google AI 和支付验证四组。targetGroup 留空优先匹配常见可见代理组，也可指定现有组。customDomains 每项填写裸域名。启用 enableNoEcsDoh 时按域名写入 Cloudflare DoH，不添加 ECS 参数。缺少目标组时跳过补丁。重复规则由宿主在完整配置上检测，告警可在详情查看。分流不保证第三方账户或支付服务可用。
2. **extensions/egress-filter** 默认自动选用外部来源，无外部来源时改用内联。点击「立即实测出口」后按地区和延迟筛选，默认 US、2500 毫秒以内。每个来源独立成组，默认保留来源顺序。仅当最快 N 大于 0 时，按 204 延迟升序选取，手动保留优先。未就绪、过期及空选集均有提示。切换配置或代际变化后请重新实测。详见 [示范扩展说明](../extensions/egress-filter/README.md)。
3. **[extensions/quota-guard](../extensions/quota-guard/README.md)** 默认每个来源 100 GiB，80% 预警，95% 临界，仅提醒。可分别指定重置日和逐组授权。
4. **[extensions/net-adapt](../extensions/net-adapt/README.md)**（1.1.0）默认同时关闭智能入口 DNS 与物理直连回退，需在权限与安全中分别开启总开关并授权来源/目标组/备用组。监听脱敏切网代次变化并渲染统一的原生健康与直连状态卡片。

## V1.2 批量探测与私有报告

升级新增 `core:probe_services`、`core:probe_ip_quality` 必须重新确认。动作的首步可提交如下请求。基础权限为 `core:probe_egress`、`providers:read_meta` 和 `storage:kv`。内联模式另需 `profile:read_meta`。只有非空 services 和开启 quality 时才需要对应新增权限。

```js
return {done:false,call:{primitive:"core.probeBatch",args:{
  external:true,rounds:2,concurrency:2,quality:true,services:["chatgpt","claude"]
}}};
```

- services 仅接受 google、github、youtube、chatgpt、claude、gemini、netflix、disney、prime_video、spotify、tiktok、discord、bilibili。拒绝自定义网址、头、Cookie 和正文，不跟随重定向。公开端点结果不代表登录、订阅、地区授权或完整片库。
- 宿主解析至多 16 个来源、4096 个节点，Core 分 256 条一页派发。每扩展单任务，默认 2 个后台 worker，范围 1–4，全局后台上限 4。单任务最多 60000 次请求、512 MiB 请求和响应体预算、45 分钟（含暂停）。
- 每节点串行执行 1–3 轮 Google 204、GeoJS 和 Cloudflare trace。首轮非 204 立即剪枝。末轮需 204 和国家核验成功，多轮稳定要求至少一次较早合格轮的国家、省州、城市一致。单轮仅表示本轮合格。connect204Ms、geoMs 和 tlsMs 分开记录，TLS 为 204 握手耗时。
- 存活后才按实测出口去重查询 ident.me、IPQuery、IPLocate、ProxyCheck、ipapi.is、IP2Location。六源仅 HTTPS，每任务最多 120 个出口，每源间隔至少一秒，429 退避一分钟。风险或类型分歧、限流归为 unknown，默认保留。可信度按一致的类型票数每票 25 分，最高 100 分，非统计概率。最后仅执行所选服务，返回 ok、restricted、blocked、unknown 和受控原因码。
- 宿主通过 probe.extensionBatch 发送 start、pause、resume、cancel、snapshot，以 jobRef 关联 extensionProgress 增量。暂停停派，三秒后终止未完成节点。检查点记录匿名队列、已完成行、代际、网络 epoch、模板版本与授权。仅同一有效内核任务允许续跑，过期需重测。取消不提交候选。
- 第二步 stepResult 仅含 reportRef、total、passed、unstable、failed。提交 kvUpdates.reportRef 后，宿主把完整结果原子写入 reports/<extensionId>/<reportRef>.json，每份上限 16 MiB，最多五份。脚本只消费宿主筛选后的 report.groups、内联索引及摘要。选择最快 N 时按延迟排序，其余保序。手选和搜索分离。
- 扫描完成不触发配置变更。工作台应用前显示新增、淘汰、默认项和单节点提示。内联组与普通策略组重名时禁止覆盖。仅存在上一版时可还原。通过既有候选校验并确认应用后保存当前和上一份匿名选集。旧代际只供查看，需手动复测。匿名导出仅由用户发起，省略引用、IP、节点名称与精确位置。

### 提交与恢复

报告先暂存，KV 成功更新引用后才提升为历史报告并裁剪。写入失败保留原引用和五份历史。筛选意图仅保存有类型约束的筛选字段，保密字段不进入回执。换源或升级重置将清理旧 KV、历史报告、断点与回执。

断点绑定原动作、计划摘要、授权集合和配置代际，继续任务沿用原动作的确认入口。无变化重建保留任务。过期后清理断点并允许重新探测。

筛选提交使用宿主专用的 `config.extensionSetup`。Core 在内存中保留原配置和已加载来源，检查候选摘要、实际组名与有序成员后才替换配置文件。若检查失败，Core 核验原组并返回还原回执。应答或本地回执写入失败时，宿主直接重送上一份已验证配置，不从未就绪的来源重新生成。

## V1.3 月账本与受控切线

安装或升级时必须重新确认以下两项敏感权限。宿主的逐组授权另外绑定安装实例、配置、组名和指定成员。市场详情只读，所有开关都在已安装详情中。策略写入失败时宿主记录独立故障标志、撤销自动授权并告警。重启后仍需重试保存和重新授权。切换前先持久化冷却，明确拒绝才撤销待决记录，超时或回执不明时保留冷却。目标重名时拒绝切换。

默认重置日随配置应用同步，逐源覆盖优先，失败可同值重试。多扩展共用同一本机账本，按注册表顺序取首个已启用、获授权且包含该来源的扩展声明的默认日，未指定时为 1 日。此规则同时用于下发、界面、待同步状态、阈值和切线。阈值去重使用配置 ID 与来源名的稳定摘要，调整刷新间隔不会重发。只有 HTTP 远程来源使用订阅头缓存，键还包含规范化订阅 URL 的不可逆摘要。更换地址、转为本地来源、响应无流量头或无法确认归属时省略 remote。

- `traffic:read_ledger` 依赖 `providers:read_meta`。动作请求 `{primitive:"core.getTrafficStats",args:{sourceRef}}`，省略 sourceRef 时读取当前配置全部获授权来源。返回 `stepResult.sources`，卡片收到同格式的 `trafficStats`。每行仅含匿名引用、upload、download、periodStart、periodEnd（毫秒时间戳，左闭右开）、resetDay、complete、可选 gapReason 及 remote。remote 只含 upload、download、total、expire。进度只使用本机上下行之和。脚本不能改重置日、清零或读取连接详情。
- `proxy:select_group` 依赖上述账本权限。动作请求 `{primitive:"core.selectProxy",args:{sourceRef,groupName,memberName}}`。宿主要求 enableAutoSwitch、targetGroup、backupMember 与授权一致，按 monthlyQuotaGiB 和 criticalPercent 再次检查临界值。仅允许可见普通选择组及真实成员。宿主向 Core 申请绑定当前来源周期、组、成员、选中项及路由版本的十秒单次票据。Core 在选择锁内重新检查。结果 status 包括 switched、unchanged、not_authorized、denied、below_threshold、manual_locked、ledger_incomplete、stale_route、cooldown 和 failed。成功后更新选组记录，只影响新连接。人工选择锁跨重启保留，需在权限页手动解锁。同组冷却至少五分钟。
- 可选 `triggers` 为数组，每种事件最多一条，例如 `[{"type":"quota_threshold","actionId":"apply_switch_now"}]`。必须绑定已声明且无需确认的动作，沿用 onAction。宿主运行时约每 30 秒检查一次，安全模式暂停，忙碌时下轮再检查。quota_threshold 按来源、本地周期和 warnPercent、criticalPercent 分级去重，同轮合并。手动执行 reset_alerts 只清除本扩展本配置提醒记录。schedule_due 按本地日历每日首次检查触发，跨多天只补一次。provider_changed 比较应用快照中的来源代际，初次建立基线。触发动作不自动重建配置。不传递网络名称或设备标识。
- 卡片可选 `bars` 最多八行，每行有 label、usedText、limitText（各 1 至 48 字符）、ratio（0 到 1）和 tone（neutral、success、warning、error）。概览和详情共用 Prism 进度条。

### 统计边界

Core 以配置 ID 和来源名的摘要标识来源，改名视为新来源。Tracker 建立时绑定外发叶子，首包、读写、每秒采样、关闭共用单调游标。拨号前固定配置身份，关闭时等待已绑定的读写和双向转发结算。退出排空超时仍保留异常标志。无法确认部分写入量的错误标记为 write_uncertain。长连接以计量时间按本机日历分期，改重置日沿用本期起点和累计。直连、内核内部请求及未知流量分别记为 direct、internal_probe、unknown。绕开 Tracker 的 pinned 探测未覆盖。账单只反映本机启用计量后的 Tracker 字节，不补算既往流量或传输层开销。

宿主专用 IPC 包括 ledger.getStats、ledger.setResetDay、proxy.extensionSelect 和 core.prepareShutdown。Windows 在释放已连接的 Core 前等待停机回执，最长 1.6 秒。Core 停止监听，等待已登记的首包与连接游标排空，冻结后原子刷盘，任一步失败都不确认干净退出。账本在 Core 私有目录 traffic-ledger/monthly.json，脏数据每三秒原子替换，正常退出刷盘。累计和实例序号同一快照提交，重试不叠加。异常退出可能损失最近一次写盘后的增量，标为 unclean_shutdown。存储错误或来源不可用时同样拒绝自动切换。

### 授权恢复和诊断

主策略与扩展目录外的宿主偏好记录交叉校验代次。宿主记录只含最低有效代次、故障状态和手动锁摘要。双通道都不可用时会尝试通过 SharedPreferences 留下故障告警。存储故障、缺失校验记录的旧授权或代次不一致都会禁用自动切线。请先在权限页重试保存，再逐组授权。手动锁须单独解除。

启动时若控制器尚未就绪，手动选组先进入待落锁队列，后台触发器启动前先处理队列。注册表逐条验证，损坏条目保留在磁盘，已安装页显示隔离提示，其余健康扩展继续工作。

## V2.0A 智能入口 DNS 与私有网络代际

本体内置默认关闭的可选 Go 智能入口 DNS 模块，直接挂载在 Mihomo 代理服务器解析路径（`InitiatorProxy` + 具体代理实例身份），与普通业务 DNS、Fake-IP 与系统 DNS 彻底隔离，不永久开放本地监听端口。未开启、安全模式、无已授权来源或扩展停用时零预热、零探测、零额外开销。

- **新增权限**：`network:smart_entry_dns` 与 `events:network_change` 均为敏感闭集权限，安装、同源升级或跨源切换必须重新授权。市场详情严格只读，总开关、ECS 单独授权及逐来源勾选全部位于已安装详情的「权限与安全」中，共用双通道持久化防旧授权复活保护。
- **上游与隐私边界**：宿主从当前已应用的原生配置与外部来源内部推导入口主机、端口、SNI 与上游策略，不向脚本透出任何入口域名、IP、SNI、上游 URL 或凭据。公开模板预置阿里 DoH（`dns.alidns.com`）与 Google DoH（`dns.google`）双区加密解析，默认无 ECS；预置地域 ECS（需扩展设置与权限页双重开启）及 DoT 853 回退仅适用于公开模板。若入口命中原生配置或同主机其他来源声明的专用 DoH 上游，仅走专用 DoH，专用查询失败绝不静默回落公共解析；多源或 CNAME 交叠策略冲突时强制 fail-closed。
- **物理出口与择优**：Windows 经物理网卡路由度量选出活动物理接口（排除 TUN/虚拟接口）并绑定物理拨号，严格过滤回环、私网、CGNAT、链路本地、ULA 与 Fake-IP；对每入口最多抽取 3 个 `(port, sni)` 样本公平探测，按通过数降序、最慢通过耗时升序保留最多 3 个公网 IP（不降低真实代理连接的 TLS 认证）。缓存按配置、来源稳定键、`networkEpoch`、策略摘要与样本版本隔离，切网、切卡或来源替换立即失效。
- **脱敏切网事件**：`events:network_change` 复用 `manifest.triggers` → `onAction` 管线（带去抖、单飞、安全模式/停用二次校验零 JS 执行），仅下发 `{networkEpoch, reason}`（`route_changed` / `connectivity_changed`），绝不暴露 SSID、网卡名、网关、IP、MAC 或设备指纹；宿主连通性监听同步移除明文 Wi-Fi SSID 日志输出。
- **动作与卡片数据面**：动作调用 `{primitive: "core.smartEntryDns", args: {refresh}}`，卡片读取 `ctx.entryHealth`，仅含 `sourceRef`、`enabled`、`ready`、`total`、`winners`、`failures`（固定五类原因计数）、`networkEpoch` 与 `updated`（UTC）。

## V2.0B 物理网卡逐站直连回退与时段编排

本体内置默认关闭的可选 Go 物理直连回退出站模块（`adapter.DirectFallbackLookup` + `network.directFallback`），直接工作在 Mihomo TCP 出站拨号边界，不开放任何永久本地端口，未启用、安全模式或无完整授权时仅一次原子指针空判断，零开销、零后台任务。

- **新增权限与宿主护栏**：新增敏感闭集权限 `network:direct_fallback`，安装、同源升级或跨源切换必须重新确认。总开关、目标选择组、备用策略组及宿主模式覆写全部位于已安装详情的「权限与安全」中（市场详情严格只读），共享双通道策略持久化防旧授权复活保护。宿主手动模式覆写始终优先于扩展定时窗口。
- **零劫持与防环路**：仅拦截目标选择组当前指向 `DIRECT` 的 TCP 连接；用户手动将目标组切到其他代理成员时立即让出；绝不接管原生 `DIRECT`、UDP 或局域网规则。启用时在内核静态检查目标组与备用组（含嵌套成员与 `dialer-proxy`），拒绝 `GLOBAL`/`DIRECT`/`REJECT`/自环与传递环路；运行时额外带重入深度保护。
- **双栈真握手、时段窗口与 SSRF 拒绕过**：内核按本机时区与用户配置星期/起止时刻（支持跨午夜窗口）独立计算 `effectiveMode`（`day` / `night`），即使关闭界面仍可靠生效。日间优先经物理网卡尝试 IPv6、再 IPv4、再备用组；夜间受限窗口对 80 / 443 / 8080 跳过 IPv4（保留 IPv6 与非受限高端口直连）。443 经物理网卡执行严格 TLS 证书与主机名校验，80 / 8080 执行 HTTP HEAD 响应行校验，探测连接与新建业务连接彻底分离、绝不重放业务字节。任何私网、回环、链路本地、ULA、CGNAT、Fake-IP、`localhost` 或 DNS 重绑定不安全目标均直接 fail-closed 拒绝，绝不经备用组绕过。
- **精准计量与脱敏数据面**：直连命中保留 `DIRECT` 链，备用回退沿真实叶子来源链入账 V1.3 月账本，无双计。动作支持 `{primitive: "core.directFallback", args: {op: "status" | "clear_cache"}}`，卡片读取 `ctx.directFallback`，仅包含模式、网络代次与聚合计数，不透出任何目标域名、IP 或连接记录。
