// SPDX-License-Identifier: GPL-3.0-or-later
const categories = {
  enableOpenAI: ["openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com"],
  enableAnthropic: ["anthropic.com", "claude.ai", "claude.com", "claudeusercontent.com"],
  enableGoogleAI: ["gemini.google.com", "aistudio.google.com", "generativelanguage.googleapis.com", "ai.google.dev"],
  enablePayment: ["stripe.com", "stripe.network", "stripecdn.com", "recaptcha.net", "recaptcha.google.com"]
};

function plan({settings: s, profileMeta: meta}) {
  const groups = meta.proxyGroups.filter(g => g.name.trim() && !g.name.includes(","));
  const target = s.targetGroup.trim();
  const visible = groups.filter(g => !g.hidden && ["select","fallback","url-test","load-balance"].includes(g.type));
  const group = target ? groups.find(g => g.name === target) :
    visible.find(g => /proxy|节点选择|代理|海外|global/i.test(g.name)) || visible[0];
  const enabled = Object.keys(categories).filter(k => s[k]);
  const domains = new Set(enabled.flatMap(k => categories[k]));
  const warnings = [];
  if (!group) warnings.push("找不到目标策略组，请在 AI Guard 设置中选择现有组。");
  for (const value of s.customDomains) {
    const domain = value.trim().toLowerCase().replace(/\.$/, "");
    if (domain.length > 253 || !/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/.test(domain)) {
      if (!warnings.includes("已忽略格式无效的自定义域名。")) warnings.push("已忽略格式无效的自定义域名。");
      continue;
    }
    if (domains.size === 500) {
      warnings.push("域名集合已达 500 条上限。");
      break;
    }
    domains.add(domain);
  }
  if (meta.rules.some((rule, i) => !rule || (rule === "MATCH" && i < meta.rules.length - 1))) {
    warnings.push("原配置存在异常规则或提前出现的 MATCH，请检查顺序。");
  }
  return {target: group?.name, domains: [...domains], count: enabled.length, warnings};
}

function onProfileBuild(ctx) {
  const {target, domains, warnings} = plan(ctx);
  if (!target) return {warnings};
  const patch = {warnings, prependRules: domains.map(d => "DOMAIN-SUFFIX," + d + "," + target)};
  if (ctx.settings.enableNoEcsDoh) {
    const nameserverPolicy = {};
    for (const d of domains) nameserverPolicy["+." + d] = ["https://1.1.1.1/dns-query"];
    patch.patchDns = {nameserverPolicy};
  }
  return patch;
}

function onRenderCard(ctx) {
  const build = ctx.lastBuild;
  const meta = ctx.profileMeta;
  // 策略组按序追加或原位替换。自动选组时不能看到后续扩展新增的组。
  const proxyGroups = meta.proxyGroups.slice(0, build?.groupCountBefore ?? 0);
  const {target, count, domains} = plan({settings: ctx.settings, profileMeta: {...meta, proxyGroups}});
  const applied = build?.applied && build.patchApplied;
  const skipped = !build ? "等待配置应用" : build.error || build.warnings[0] || "没有启用的域名";
  const doh = !applied ? "未生效（补丁未应用）"
    : !ctx.settings.enableNoEcsDoh ? "已在扩展设置中关闭"
    : !meta.dns.enable ? "未生效（DNS 未启用）"
    : !build.dnsPolicyApplied ? "未生效（DNS 策略已被覆盖）"
    : "已生效";
  const dnsWarning = applied && ctx.settings.enableNoEcsDoh && (!meta.dns.enable || !build.dnsPolicyApplied);
  const warning = !applied || build.warnings.length > 0 || dnsWarning;
  return {
    title: "AI Guard",
    subtitle: (applied ? build.warnings[0] || (dnsWarning ? doh : "AI 与支付验证分流") : skipped).slice(0,240),
    badgeTone: warning ? "warning" : "success",
    badgeText: applied ? domains.length + " 个域名" : "未应用",
    metrics: [
      {label:"启用分组", value:String(count)},
      {label:"目标策略组", value:target?.slice(0,96) || (build ? "未找到" : "待构建")},
      {label:"无 ECS DoH", value:doh}
    ]
  };
}
