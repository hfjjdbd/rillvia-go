// SPDX-License-Identifier: GPL-3.0
const gib = 1073741824;
const used = row => row.upload + row.download;
const size = n => (n / gib).toFixed(2) + " GiB";
function level(row, s) {
  if (!s.monthlyQuotaGiB) return 0;
  const percent = used(row) * 100 / (s.monthlyQuotaGiB * gib);
  return percent >= s.criticalPercent ? 2 : percent >= s.warnPercent ? 1 : 0;
}
function onAction(ctx) {
  const s = ctx.settings;
  if (ctx.actionId === "reset_alerts")
    return {done:true,message:"已重置本周期提醒，账本保持不变",kvDeletes:["result"]};
  if (!ctx.step) return {done:false,call:{primitive:"core.getTrafficStats",args:{}}};
  const finish = message => ({done:true,message,kvUpdates:{result:{profile:ctx.profileMeta.profileRef,message}}});
  if (ctx.step === 2) {
    const status = {switched:"已切新连接",manual_locked:"因手动锁定跳过",ledger_incomplete:"因账本不完整跳过",
      cooldown:"冷却期内跳过",unchanged:"已选备用成员",stale_route:"路线已变，跳过",
      not_authorized:"仅提醒 · 未逐组授权",denied:"仅提醒 · 成员不可选",failed:"仅提醒 · 切换未确认"};
    return finish("临界 · " + (status[ctx.stepResult.status] || "仅提醒"));
  }
  const all = ctx.stepResult.sources;
  const rows = ctx.thresholdSources ? all.filter(r => ctx.thresholdSources.includes(r.sourceRef)) : all;
  if (!rows.length) return finish("暂无来源");
  const critical = rows.find(r => level(r,s) === 2);
  if (!critical) return finish(rows.some(r => level(r,s)) ? "预警 · 仅提醒" : "已刷新月度账单");
  if (ctx.actionId !== "apply_switch_now" || !s.enableAutoSwitch || !s.targetGroup || !s.backupMember)
    return finish("临界 · 仅提醒");
  if (all.some(r => !r.complete)) return finish("因账本不完整跳过");
  return {done:false,call:{primitive:"core.selectProxy",args:{
    sourceRef:critical.sourceRef,groupName:s.targetGroup,memberName:s.backupMember}}};
}
function onRenderCard(ctx) {
  const rows = ctx.trafficStats || [], s = ctx.settings;
  const high = Math.max(0,...rows.map(r=>level(r,s)));
  const incomplete = rows.some(r=>!r.complete);
  const last = ctx.kv.result;
  const limit = s.monthlyQuotaGiB * gib;
  return {
    title:"月度配额守卫",
    subtitle:incomplete ? "账本不完整 · 仅提醒" :
      (last && last.profile === ctx.profileMeta?.profileRef ? last.message : "按来源独立计量 · 远程头不计入进度"),
    badgeText:rows.length ? ["计量中","预警","临界"][high] : "等待来源",
    badgeTone:incomplete ? "warning" : ["neutral","warning","error"][high],
    bars:rows.slice(0,8).map((r,i)=>({label:"来源 "+(i+1)+" · 每月 "+r.resetDay+" 日",usedText:size(used(r)),
      limitText:limit ? size(limit) : "不限",ratio:limit ? Math.min(1,used(r)/limit) : 0,tone:["neutral","warning","error"][level(r,s)]})),
    table:{columns:["来源","本机","远程已用","远程上限"],rows:rows.slice(0,100).map((r,i)=>
      [String(i+1),size(used(r)),r.remote?size(used(r.remote)):"—",r.remote?.total?size(r.remote.total):"—"])},
    actions:["refresh_ledger","apply_switch_now","reset_alerts"]
  };
}
