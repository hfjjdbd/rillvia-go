// SPDX-License-Identifier: GPL-3.0
function onAction(ctx) {
  if (ctx.actionId === "clear_direct_cache") {
    if (!ctx.step) {
      return {done: false, call: {primitive: "core.directFallback", args: {op: "clear_cache"}}};
    }
    return {done: true, message: ctx.stepResult.enabled ? "已清空物理直连缓存" : "请先在权限与安全中启用物理直连回退"};
  }
  const refresh = ctx.actionId === "warm" && !ctx.event;
  if (!ctx.step) {
    return {done: false, call: {primitive: "core.smartEntryDns", args: {refresh}}};
  }
  const rows = ctx.stepResult.sources.filter(r => r.enabled);
  return {done: true, message: !rows.length ? "请先在权限与安全中授权来源" :
    refresh ? "已请求预热" : "已刷新 " + rows.length + " 个来源"};
}

function onRenderCard(ctx) {
  const all = ctx.entryHealth || [];
  const rows = all.map((r, i) => ({...r, label: "来源 " + (i + 1)})).filter(r => r.enabled);
  const df = ctx.directFallback || {};
  const dfOn = df.enabled === true;
  const failures = r => Object.values(r.failures).reduce((a, b) => a + b, 0);
  const trouble = rows.some(r => failures(r) > 0);
  const active = rows.length > 0 || dfOn;
  const epoch = rows.length ? rows[0].networkEpoch : (df.networkEpoch || 0);
  const modeLabel = df.effectiveMode === "night" ? "夜间受限" : "日间双栈";
  const cfgLabel = df.hostOverride ? "宿主覆写" : (df.configuredMode === "auto" ? "自动时段" : "固定模式");
  const badgeText = !active ? "未启用" :
    trouble ? "部分失败" :
    rows.some(r => r.ready < r.total) ? "预热中" :
    dfOn ? modeLabel : "已就绪";
  const metrics = dfOn ? [
    {label: "直连回退", value: modeLabel + " · " + cfgLabel},
    {label: "直连命中", value: "IPv6 " + (df.ipv6Connections || 0) + " / IPv4 " + (df.ipv4Connections || 0)},
    {label: "备用回退", value: String(df.fallbackConnections || 0) + " 次"},
    {label: "安全与缓存", value: "拦截 " + (df.rejectedUnsafe || 0) + " / 缓存命中 " + (df.cacheHits || 0)}
  ] : [];
  return {
    title: "网络自适应",
    subtitle: active ? "网络代次 " + epoch : "在权限与安全中开启总开关并完成授权",
    badgeText,
    badgeTone: trouble ? "warning" : (dfOn && df.effectiveMode === "night" ? "neutral" : active ? "success" : "neutral"),
    metrics,
    bars: rows.slice(0, 8).map(r => ({
      label: r.label, usedText: r.ready + " 就绪", limitText: r.total + " 入口",
      ratio: r.total ? Math.min(1, r.ready / r.total) : 0, tone: failures(r) ? "warning" : "neutral"
    })),
    table: {columns: ["来源", "优胜候选", "失败", "刷新 UTC"], rows: rows.slice(0, 100).map(r =>
      [r.label, String(r.winners), String(failures(r)), r.updated || "等待结果"])},
    actions: ["warm", "refresh", "clear_direct_cache"]
  };
}
