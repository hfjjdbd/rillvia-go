// SPDX-License-Identifier: GPL-3.0-or-later
function onAction(ctx) {
  if (ctx.actionId === "clear_cache")
    return {done:true, kvDeletes:["reportRef","lastProbe"], message:"已清空实测引用"};
  if (ctx.actionId !== "probe_now") throw Error("未知动作");
  if (ctx.step) {
    const {reportRef,total,passed,unstable,failed} = ctx.stepResult;
    return {done:true, kvUpdates:{reportRef}, kvDeletes:["lastProbe"],
      message:"合格 "+passed+" / "+total+" · 不稳定 "+unstable+" · 失败 "+failed};
  }
  const s = ctx.settings;
  const sources = ctx.profileMeta?.providerSources || [];
  const external = s.sourceMode === "providers" || (s.sourceMode === "auto" && sources.length > 0);
  if (external && !sources.some(src => src.ready))
    return {done:true,message:"外部来源尚未就绪，请加载后重试。"};
  return {done:false,call:{primitive:"core.probeBatch",args:{
    external, rounds:Math.trunc(s.probeRounds), services:s.checkServices,
    quality:s.enableIpQuality, concurrency:2
  }}};
}

// 宿主共用工作台的确定性筛选器，按报告顺序或最快 N 返回分组后的引用。
function evaluate(ctx) {
  const r = ctx.report;
  const out = {count:0, warnings:[], selections:[], inline:[]};
  if (!r || r.stale) {
    out.warnings.push(r ? "来源已更新，建议复测（报告过期）" : "暂无已选报告，请实测后在工作台应用。");
    return out;
  }
  const type = r.groupType;
  const params = type === "select" ? {} : {url:"https://www.gstatic.com/generate_204",interval:300};
  const base = r.groupName.trim();
  const sources = ctx.profileMeta.providerSources;
  for (const src of sources) {
    const keys = r.groups[src.sourceRef];
    if (!keys?.length) continue;
    const name = sources.length === 1 ? base : base+" · "+src.sourceRef.slice(4,16);
    out.selections.push({groupName:name,groupType:type,sourceRef:src.sourceRef,nodeRefs:keys,...params});
    out.count += keys.length;
    if(keys.length === 1) out.warnings.push(name+" 仅一条线路，无故障转移");
  }
  if (r.inline.length) {
    const proxies = r.inline.map(i => ctx.profileMeta.proxies[i].name);
    if (ctx.profileMeta.proxies.some(p => p.name === base)) out.warnings.push("策略组与节点重名");
    else if (!r.preview && ctx.profileMeta.proxyGroups.some(g => g.name === base))
      out.warnings.push("同名策略组冲突，拒绝覆盖现有策略组");
    else {
      out.inline.push({name:base,type,proxies,...params});
      out.count += proxies.length;
      if(proxies.length === 1) out.warnings.push("单节点无故障转移");
    }
  }
  if(!out.count) out.warnings.push("没有符合条件的节点。");
  return out;
}

function onProfileBuild(ctx) {
  const out = evaluate(ctx);
  return {warnings:out.warnings,providerSelections:out.selections,upsertProxyGroups:out.inline};
}

function onRenderCard(ctx) {
  const r = ctx.report;
  if (r && !r.stale && r.reportRef !== ctx.kv.reportRef) throw Error("报告引用已变化");
  const out = evaluate(ctx);
  return {
    title:"Egress Filter",subtitle:out.warnings[0] || "烂代理净化器 · 预览本次筛选",
    badgeTone:out.count ? "success":"warning",badgeText:out.count ? "已匹配":"无匹配",
    metrics:[
      {label:"命中节点",value:String(out.count)},
      {label:"实测地区",value:r?.areas?.slice(0,96)||"—"},
      {label:"已知类型 / 所测服务全通过",value:(r?.known||0)+" / "+(r?.unlocked||0)}
    ],
    table:{columns:["编号","地区","延迟","状态"],rows:(r?.preview||[]).map(([n,c,ms,reason])=>[n,c||"—",ms+" ms",reason])},
    actions:["probe_now"]
  };
}
