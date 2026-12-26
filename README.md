# Adblock Rules for dnsmasq

自动更新的广告/追踪域名过滤规则，dnsmasq 格式，适用于 OpenWrt / QWRT / 通用 dnsmasq。

## 重要：规则写法

本仓库输出的是 **`address=/域名/`（空地址）**，不是常见的 `address=/域名/0.0.0.0`。

原因：dnsmasq 的 `address=` 只会为**它所给出地址族**合成应答。只给 IPv4 时，**AAAA 查询仍会转发上游并返回真实 IPv6 地址**，导致在 IPv6 可用的网络里被大面积绕过。实测（dnsmasq 2.93）：

| 写法 | A 查询 | AAAA 查询 |
|:--|:--|:--|
| `address=/dom/0.0.0.0` | `0.0.0.0`（拦住） | **返回真实 IPv6（漏封）** |
| `address=/dom/` | **NXDOMAIN** | **NXDOMAIN** |

抽样 120 个被拦域名中有 **37.5%** 存在 AAAA 记录，因此空地址写法在双栈环境下才是真正生效的。此外它更省内存（实测 VmRSS 21 MB，而 31.8 万条 `/0.0.0.0` 为 31.8 MB）。

## 使用方式

### 1. 先确认 dnsmasq 会加载规则目录

**这一步是必需的。** 很多固件（含 OpenWrt/QWRT）默认**不会**读取 `/etc/dnsmasq.d/`，直接往里放文件是无效的。

方法 A —— 写入 `/etc/dnsmasq.conf`（该文件几乎所有 OpenWrt 变体都会加载）：

```sh
mkdir -p /etc/dnsmasq.d
grep -q '^conf-dir=/etc/dnsmasq.d' /etc/dnsmasq.conf || echo 'conf-dir=/etc/dnsmasq.d' >> /etc/dnsmasq.conf
```

方法 B —— UCI 指定 confdir（注意会覆盖默认值，需把原目录一并列出）：

```sh
uci set dhcp.@dnsmasq[0].confdir='/etc/dnsmasq.d'
uci commit dhcp
```

### 2. 下载并生效（原子替换，避免半截文件）

```sh
wget -q -O /tmp/adblock.new \
  https://raw.githubusercontent.com/lecheng2018/adblock-rules/main/rules/adblock.conf \
  && [ -s /tmp/adblock.new ] \
  && mv /tmp/adblock.new /etc/dnsmasq.d/adblock.conf \
  && /etc/init.d/dnsmasq restart
```

⚠️ 两个坑：

- **必须 `restart`，不能用 `reload`。** 在 procd 管理的 OpenWrt 上，`reload` 只在被跟踪的生成配置（如 `/var/etc/dnsmasq.conf.*`）发生变化时才会重启；往 conf-dir 里新增文件不改变它，而 dnsmasq 收到 SIGHUP 只会重读 hosts/ethers，**不会重读配置文件** —— 结果是 reload 看起来成功、规则却根本没生效。
- **不要 `wget -O 目标文件` 直写。** 下载中断会留下截断文件，dnsmasq 解析到半行可能启动失败，导致整机 DNS 不可用。先写临时文件再 `mv` 才是安全的。

### 3. 验证是否真的生效

```sh
nslookup doubleclick.net 127.0.0.1        # 期望 NXDOMAIN
nslookup -type=AAAA doubleclick.net 127.0.0.1   # 期望同样是 NXDOMAIN
nslookup baidu.com 127.0.0.1              # 期望正常解析（证明没把 dnsmasq 弄坏）
```

### 4. 定时更新

```cron
30 14 * * * wget -q -O /tmp/adblock.new https://raw.githubusercontent.com/lecheng2018/adblock-rules/main/rules/adblock.conf && [ -s /tmp/adblock.new ] && mv /tmp/adblock.new /etc/dnsmasq.d/adblock.conf && /etc/init.d/dnsmasq restart
```

中国大陆网络访问 `raw.githubusercontent.com` 可能很慢或失败，建议自行镜像同步，或给 `wget` 配置代理。

## 规则来源

- [AdGuard DNS filter](https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt)
- [anti-AD](https://anti-ad.net/easylist.txt)
- [StevenBlack hosts](https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts)
- [秋风广告规则 (AWAvenue)](https://github.com/TG-Twilight/AWAvenue-Ads-Rule)

## 处理逻辑

1. **抓取失败即中止**：任一源 HTTP 失败、返回空、或抽取量低于阈值时，脚本以非零码退出，**不会产出文件覆盖线上规则**。
2. **域名合法性校验**：拒绝单标签域名（会炸掉整个顶级域）、纯 IP 字面量、IP 反写残渣、超长标签、非法字符。
3. **扣除上游 `@@` 例外白名单**：规则源中明确加白的域名不会被拦（含其子域）。
4. **父域折叠**：`address=/父域/` 本身已覆盖所有子域，因此同时存在的子域条目属于纯冗余，予以删除（约省 15%）。
5. **全局去重**（`LC_ALL=C` 保证跨环境稳定输出）。
6. 产物头部含 `# Entries: N` 便于核对，且不含时间戳，内容未变化时不会产生无意义的提交。

## 体积与开销

约 27 万条、8 MB 文本。dnsmasq 实测常驻内存约 21 MB（在 512 MB 级别的家用路由器上可用，但请留意低内存设备的 reload 期间耗时）。

## 更新频率

每天 UTC 06:00（北京时间 14:00）由 GitHub Actions 自动更新。
