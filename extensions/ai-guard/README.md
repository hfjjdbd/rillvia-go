# AI Guard

让 AI 服务和支付验证请求使用同一策略组。扩展在构建配置时添加域名后缀规则，方便排查登录与验证时出口不一致的问题。

## 使用步骤

1. 在「设置」中填写已有的目标策略组名称，或者留空自动选择。
2. 勾选需要的服务，保存后启用扩展。
3. 打开「状态与日志」，核对目标策略组、域名数和 DNS 状态。找不到组时不会写入规则。

## 配置说明

- `targetGroup` 留空时优先匹配名称含代理、海外或 Proxy 等字样的可见组，再选首个适用组。
- `enableOpenAI`、`enableAnthropic` 和 `enableGoogleAI` 分别控制 ChatGPT、Claude 和 Gemini 等服务。
- `enablePayment` 包含 Stripe 与人机验证域名。
- `enableNoEcsDoh` 为选中域名设置独立的 Cloudflare DoH。若需沿用原有 DNS 策略，请关闭。
- `customDomains` 每项填写一个域名，不带协议、路径或通配符。合并去重后最多 500 条。

### 自定义域名示例

```
api.example.org
```

---

## 权限说明

- `profile:read_meta` 读取脱敏的策略组和规则摘要。
- `profile:patch` 在原规则前添加分流规则，可修改选中域名的 DNS 策略。
- `ui:dashboard_card` 在概览中展示构建结果。

[查看项目源码](https://github.com/hfjjdbd/rillvia-go-extensions)
