# 高质量<免费>交流群

[IPQ技术讨论群](https://qm.qq.com/q/v7nMhzB4oU)

# 高质量<付费>中转站

[Krill-Code](https://www.krill-code.com/register?invite=959NHQCZGT)

# imm-packages · AI Edition

这是一个个人自用的 OpenWrt/ImmortalWrt 插件分享仓库。插件以实际使用需求为导向，并借助 AI 完成维护、适配、审计和自动化，因此统一标记为 **AI Edition**。

## 软件包下载

- [ARM64 软件包](https://github.com/VIKINGYFY/packages/releases/tag/apk-packages-arm64)
- [AMD64 软件包](https://github.com/VIKINGYFY/packages/releases/tag/apk-packages-amd64)

## 插件简介

| 插件 | 版本 | 简介 | 源码来源 |
| --- | --- | --- | --- |
| `luci-app-axonhub` | `20261125-r1` | axonhub 核心的 LuCI 管理界面与 OpenWrt 集成。 | [looplj/axonhub](https://github.com/looplj/axonhub) |
| `luci-app-diskmanager` | `20261203-r1` | diskmanager 的 LuCI 管理界面与 OpenWrt 集成。 | [4IceG/luci-app-mini-diskmanager](https://github.com/4IceG/luci-app-mini-diskmanager) |
| `luci-app-gecoosac` | `20261016-r1` | gecoosac 核心的 LuCI 管理界面与 OpenWrt 集成。 | [www.cnrouter.com](http://www.cnrouter.com) |
| `luci-app-homeproxy` | `20261212-r5` | sing-box 核心的 LuCI 管理界面与 OpenWrt 集成。 | [VIKINGYFY/packages](https://github.com/VIKINGYFY/packages) |
| `luci-app-upnp` | `20261121-r7` | UPnP IGD、PCP/NAT-PMP 端口映射管理与状态查看。 | [immortalwrt/luci](https://github.com/immortalwrt/luci/tree/master/applications/luci-app-upnp) |
| `luci-app-wolultra` | `20261016-r1` | wol 功能的 LuCI 管理界面与 OpenWrt 集成。 | [VIKINGYFY/packages](https://github.com/VIKINGYFY/packages) |

### HomeProxy 订阅 DNS

启用「使用机场 DNS」后，HomeProxy 会从订阅的 Clash/Mihomo 配置中读取 `proxy-server-nameserver`、`nameserver` 与 `default-nameserver`，用于解析节点的服务器域名。部分 V2Board 系订阅会按 User-Agent 分流：默认的 `homeproxy` 标识只返回节点串，不包含 DNS 段。此时插件会为带有 `token=` 的订阅地址追加 `flag=clash`，并以 Clash 标识请求同一地址以获取 DNS，节点列表仍按原响应解析。

节点的「节点 DNS」手动设置优先于订阅 DNS；未设置时按「使用机场 DNS」开关选择订阅 DNS 或国内回退 DNS。节点编辑窗口会只读回显「订阅 DNS」与「实际生效的节点 DNS」。

若订阅端点的 DNS 段不可用（例如订阅限流或格式不兼容），可为指定订阅配置独立的 DNS 覆盖：新增 `config dns_override` 段，用 `subscription_hash` 关联订阅地址（取订阅 URL 的 md5），并用 `list server` 列出解析器；这些解析器优先于订阅响应中的任何 DNS。覆盖项仅保存在设备本地配置中，不写入插件源码或文档。

Clash/Mihomo 订阅的节点既支持标准 JSON 风格的 `{ "name": ... }`，也支持 YAML 紧凑映射风格的 `{name: ..., port: 443, tls: true}`；后者键值不加引号，属于合法 YAML 但不是合法 JSON，插件会按 YAML 语义解析并还原布尔、整数、列表与嵌套映射类型。

节点延迟测试使用临时 sing-box 运行时，并由独占锁避免并发冲突。若已有测试在运行，新请求会短暂等待；等待超时后显示「已有测试正在运行」，不再误报为后端执行失败。

测试请求默认走直连：临时运行时固定使用 sing-box 的 auto-redirect 输出标记绕过主 TUN，访问控制器与探测地址的 curl 请求显式清除代理环境变量并禁用代理。若某个节点的配置导致共享运行时无法启动，或单节点出站不合法，该节点会被单独标记失败并降级到独立运行时重试，其余节点仍会正常完成测试；单个节点超时或异常不会使整批节点一起报错。

## 核心与依赖来源

| 软件包 | 版本 | 源码来源 |
| --- | --- | --- |
| `axonhub` | `20261203-r2` | [looplj/axonhub](https://github.com/looplj/axonhub) |
| `gecoosac` | `2.2.20251015-r1` | [www.cnrouter.com](http://www.cnrouter.com) |
| `miniupnpd-nftables` | `20261203-r1` | [miniupnp/miniupnp](https://github.com/miniupnp/miniupnp) |
| `miniupnpd-iptables` | `20261203-r1` | [miniupnp/miniupnp](https://github.com/miniupnp/miniupnp) |
| `sing-box` | `1.15.0_alpha16-r1` | [SagerNet/sing-box](https://github.com/SagerNet/sing-box) |

## 自动维护

CI 每日逐项检查上游并分别提交更新；仅在本次新提交涉及软件包时，才触发一次统一编译和发布。无更新时不触发编译，也不将已有提交计为本次更新。

支持手动运行更新检查并选择是否编译，也可独立手动编译指定提交和软件包。

每周一 01:30（UTC+8）独立清空全部 CI 缓存，计划在每日 02:00 维护前执行，避免旧缓存长期累积。

软件包目录通过 Makefile 自动发现；新增或删除软件包后，构建范围和发布资产清理会自动调整，LuCI 插件列表也会自动更新。

APK 发布按 ARM64 和 AMD64 分开维护；每个包名仅保留最新版本，并提供包含各软件包最新版的整合包。

## License

本仓库自有的 CI、脚本、文档及未另行声明的原创内容采用 [MIT License](LICENSE)。各插件、核心程序和预置第三方资源继续遵循其目录或上游项目声明的许可证。
