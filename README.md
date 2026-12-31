# 高质量<免费>交流群

[IPQ技术讨论群](https://qm.qq.com/q/v7nMhzB4oU)

# 高质量<付费>中转站

[Krill-Code](https://www.krill-code.com/register?invite=959NHQCZGT)

# imm-packages · AI Edition

本仓库维护 OpenWrt / ImmortalWrt 插件和核心软件包，同时为 Armbian Resolute 提供 AxonHub 和 Magpie。软件包按个人使用需求适配，并借助 AI 完成维护、审计和自动化。

## 软件包下载

| 软件包 | 构建目标 | 软件包架构 |
| --- | --- | --- |
| [ImmortalWrt APK 软件包（ARM64）](https://github.com/VIKINGYFY/packages/releases/tag/apk-packages-arm64) | ImmortalWrt SDK `qualcommax/ipq60xx` | `aarch64_cortex-a53` |
| [ImmortalWrt APK 软件包（AMD64）](https://github.com/VIKINGYFY/packages/releases/tag/apk-packages-amd64) | ImmortalWrt SDK `x86/64` | `x86_64` |
| [Armbian DEB 软件包（ARM64）](https://github.com/VIKINGYFY/packages/releases/tag/deb-packages-arm64) | Armbian Resolute | `arm64` |

每个发布页仅保留各软件包的最新版本和一份最新 ZIP 整合包。ZIP 内含 `SHA256SUMS`。Armbian 用户可参阅[安装与 SSH 管理](armbian/README.md)。

## 插件简介

| 插件 | 版本 | 简介 | 源码来源 |
| --- | --- | --- | --- |
| `luci-app-axonhub` | `20261225-r1` | axonhub 核心的 LuCI 管理界面与 OpenWrt 集成。 | [looplj/axonhub](https://github.com/looplj/axonhub) |
| `luci-app-diskmanager` | `20261203-r1` | diskmanager 的 LuCI 管理界面与 OpenWrt 集成。 | [4IceG/luci-app-mini-diskmanager](https://github.com/4IceG/luci-app-mini-diskmanager) |
| `luci-app-gecoosac` | `20261016-r1` | gecoosac 核心的 LuCI 管理界面与 OpenWrt 集成。 | [www.cnrouter.com](http://www.cnrouter.com) |
| `luci-app-homeproxy` | `20261216-r6` | sing-box 核心的 LuCI 管理界面与 OpenWrt 集成。 | [VIKINGYFY/packages](https://github.com/VIKINGYFY/packages) |
| `luci-app-magpie` | `20261225-r1` | Magpie AI 网关的 LuCI 管理界面与 OpenWrt 集成。 | [yetone/magpie](https://github.com/yetone/magpie) |
| `luci-app-upnp` | `20261121-r7` | UPnP IGD、PCP/NAT-PMP 端口映射管理与状态查看。 | [immortalwrt/luci](https://github.com/immortalwrt/luci/tree/master/applications/luci-app-upnp) |
| `luci-app-wolultra` | `20261016-r1` | wol 功能的 LuCI 管理界面与 OpenWrt 集成。 | [VIKINGYFY/packages](https://github.com/VIKINGYFY/packages) |

### HomeProxy 订阅 DNS

启用「使用机场 DNS」后，HomeProxy 会从订阅的 Clash/Mihomo 配置中读取 `proxy-server-nameserver`、`nameserver` 与 `default-nameserver`，用于解析节点的服务器域名。其中 `proxy-server-nameserver` 优先——它是机场专门用来解析节点域名的解析器，常见为机场自建的 DoH；`nameserver` 只在前者缺失时使用；`default-nameserver` 用于引导解析解析器自身的域名。

部分 V2Board 系面板会按客户端标识下发不同的模板：默认的 `homeproxy` 标识只返回节点串，不含 DNS 段；`flag=clash` 是给老 Clash 客户端的旧模板，其中往往只有公共 DNS；`flag=meta` 才是 Mihomo 系客户端拿到的模板，带上述节点专用解析器。因此插件会为带有 `token=` 的订阅地址先追加 `flag=meta` 请求 DNS，取不到再退回 `flag=clash`，节点列表仍按原响应解析。订阅地址里已经带有 `flag=` 时按原样请求，不做改写。

节点的「节点 DNS」手动设置优先于订阅 DNS；未设置时按「使用机场 DNS」开关选择订阅 DNS 或国内回退 DNS。节点编辑窗口会只读回显「订阅 DNS」与「实际生效的节点 DNS」。

若订阅端点的 DNS 段不可用（例如订阅限流或格式不兼容），可为指定订阅配置独立的 DNS 覆盖：新增 `config dns_override` 段，用 `subscription_hash` 关联订阅地址（取订阅 URL 的 md5），并用 `list server` 列出解析器；这些解析器优先于订阅响应中的任何 DNS。覆盖项仅保存在设备本地配置中，不写入插件源码或文档。

Clash/Mihomo 订阅的节点既支持标准 JSON 风格的 `{ "name": ... }`，也支持 YAML 紧凑映射风格的 `{name: ..., port: 443, tls: true}`；后者键值不加引号，属于合法 YAML 但不是合法 JSON，插件会按 YAML 语义解析并还原布尔、整数、列表与嵌套映射类型。

节点延迟测试使用临时 sing-box 运行时，并由独占锁避免并发冲突。若已有测试在运行，新请求会短暂等待；等待超时后显示「已有测试正在运行」，不再误报为后端执行失败。

测试请求默认走直连：临时运行时固定使用 sing-box 的 auto-redirect 输出标记绕过主 TUN，访问控制器与探测地址的 curl 请求显式清除代理环境变量并禁用代理。若某个节点的配置导致共享运行时无法启动，或单节点出站不合法，该节点会被单独标记失败并降级到独立运行时重试，其余节点仍会正常完成测试；单个节点超时或异常不会使整批节点一起报错。

## 核心与依赖来源

| 软件包 | 版本 | 源码来源 |
| --- | --- | --- |
| `axonhub` | `20261231-r1` | [looplj/axonhub](https://github.com/looplj/axonhub) |
| `gecoosac` | `2.2.20251015-r1` | [www.cnrouter.com](http://www.cnrouter.com) |
| `magpie` | `20261231-r1` | [yetone/magpie](https://github.com/yetone/magpie) |
| `miniupnpd-nftables` | `20261223-r2` | [miniupnp/miniupnp](https://github.com/miniupnp/miniupnp) |
| `miniupnpd-iptables` | `20261223-r2` | [miniupnp/miniupnp](https://github.com/miniupnp/miniupnp) |
| `sing-box` | `1.15.0_beta7-r1` | [SagerNet/sing-box](https://github.com/SagerNet/sing-box) |

## 自动维护与手动编译

[每日维护](.github/workflows/Daily-Maintenance-Queue.yml)汇总本轮成功更新的软件包，使用最后一次成功提交统一编译。没有软件包更新时跳过编译。手动运行每日维护时可关闭 `build_packages`，只更新源码。

- [每日清理 CI 缓存与运行记录](.github/workflows/Cleanup-CI-History.yml) 按保留规则删除过期缓存、超出份数的缓存和旧运行记录。
- [每周清空 CI 构建缓存](.github/workflows/Cache-Clean.yml) 清空本仓库全部 Actions 缓存，保留运行记录。

在 GitHub Actions 选择「统一编译并发布软件包」，可以指定格式 `format`、软件包目录 `packages` 和源提交 `source_sha`。多个目录用逗号分隔，留空编译所选格式的全部软件包。

| 格式 | 编译范围 | 工作流 |
| --- | --- | --- |
| `all` | 按软件包支持的格式分别编译 APK 和 DEB | [Build-Packages.yml](.github/workflows/Build-Packages.yml) |
| `apk` | ImmortalWrt ARM64、AMD64，按各目录的 Makefile 发现软件包 | [Build-APK-Packages.yml](.github/workflows/Build-APK-Packages.yml) |
| `deb` | Armbian ARM64，支持 `axonhub` 和 `magpie` | [Build-DEB-Packages.yml](.github/workflows/Build-DEB-Packages.yml) |

使用 `all` 编译 `axonhub,magpie` 会生成两个平台的安装包。仅需 Armbian 版本时选择 `deb`。软件包版本、LuCI 插件列表和下载入口由[生成脚本](.github/scripts/generate-readme.sh)维护。

## License

本仓库自有的 CI、脚本、文档及未另行声明的原创内容采用 [MIT License](LICENSE)。各插件、核心程序和预置第三方资源继续遵循其目录或上游项目声明的许可证。
