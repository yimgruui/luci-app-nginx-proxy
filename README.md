# luci-app-nginx-proxy

[![release](https://img.shields.io/github/v/release/yimgruui/luci-app-nginx-proxy?label=release)](https://github.com/yimgruui/luci-app-nginx-proxy/releases)
[![license](https://img.shields.io/github/license/yimgruui/luci-app-nginx-proxy)](https://github.com/yimgruui/luci-app-nginx-proxy/blob/main/LICENSE)

在现有 nginx 上加「域名 / 端口 → 内网 `host:port`」反向代理的 LuCI 页面。
只生成 `/etc/nginx/conf.d/proxy.d/*.conf` 和本包自己的入口文件，
**保存时先跑 `nginx -t`，通过才 reload，失败自动回滚**，不碰 LuCI 主站配置。

```
客户端 ──https://nas.example.com:8443──▶ nginx ──▶ 192.168.1.10:8080
          （证书、认证、WebSocket 由本插件配置）
```

## 特性

- 一条规则 = 域名 + 监听端口 → 内网 `host:port`，支持 `http://` / `https://` 上游；
- TLS：上传证书或引用设备上已有证书，自动开 TLSv1.2/1.3 与 HSTS；
- WebSocket：自动补 `Upgrade` / `Connection` 头；
- Basic Auth：全局用户表，按规则开关，密码只存 apr1 哈希；
- IPv4 / IPv6 / 双栈监听；
- 可选「允许公网访问」：自动维护 `npxy_v4` / `npxy_v6` 防火墙规则；
- 可选「HTTP 跳 HTTPS」：为规则域名在 80 端口生成跳转；
- 可选「Fail2ban 防护」：只给勾选规则的站点写独立访问日志，401/403 超过阈值后把来源 IP 放进独立 nftables 集合，按时间自动解封；不依赖 Python/fail2ban 包；
- 可选「WAN 丢弃日志」：给 fw4 的 WAN zone 开启 `1/minute` 限速的丢弃日志；记录启用前的原值，关闭或卸载插件时恢复；
- 每条规则可加逐行 nginx `location` 指令，写错由 `nginx -t` 拦下并整份回滚；
- 保存时校验目标、端口、域名字符集和 `extra` 语法；证书路径必须在允许列表内；开启认证但用户表为空时所有请求都会被拒绝（fail-closed），不会出现「以为有认证其实没有」。

## 工作原理

1. 保存时把全部规则渲染到临时目录；
2. 备份当前 `proxy.d` 与 `last-good`；
3. 用新配置替换 `proxy.d`；
4. 执行 `nginx -t -c /etc/nginx/uci.conf`；
5. 通过则 `reload`，失败则恢复上一版并报错。

托管范围仅限：

```
/etc/nginx/conf.d/50-proxy.conf     本包入口（server_names_hash_bucket_size + include proxy.d）
/etc/nginx/conf.d/proxy.d/*.conf    每条规则一个文件
/etc/nginx-proxy/                   证书、htpasswd、last-good
```

`uci.conf`、`luci.locations`、LuCI 的 443 server 都不在托管范围内。

## 兼容性

| 项 | 要求 |
|---|---|
| 系统 | OpenWrt / ImmortalWrt 24.10（ipk）与 25.12（apk）；更老版本未测试 |
| nginx | **`nginx-ssl`**（带 SSL 模块）。不要同时装非 SSL 的 `nginx` |
| LuCI | `luci-compat` |
| 工具 | `openssl-util`（生成/校验 htpasswd）、`nftables`（fw4 自带，通常无需单独安装） |
| 架构 | `all`（纯脚本 + LuCI 页面） |

## 安装

从 [Releases](https://github.com/yimgruui/luci-app-nginx-proxy/releases) 下载对应格式：

```sh
# OpenWrt 24.10 / opkg
opkg install luci-app-nginx-proxy_*.ipk luci-i18n-nginx-proxy-zh-cn_*.ipk

# OpenWrt 25.12 / apk
apk add --allow-untrusted luci-app-nginx-proxy-*.apk luci-i18n-nginx-proxy-zh-cn-*.apk
```

依赖会由包管理器带上；如果系统里装的是非 SSL 版 nginx，先换成 `nginx-ssl`。
安装后刷新 LuCI，菜单在 **服务 → Nginx Reverse Proxy**。

卸载：

```sh
# 先删掉所有规则并「保存并应用」，再卸载包
opkg remove luci-app-nginx-proxy luci-i18n-nginx-proxy-zh-cn
# 或 apk del luci-app-nginx-proxy luci-i18n-nginx-proxy-zh-cn

rm -f /etc/nginx/conf.d/50-proxy.conf
rm -rf /etc/nginx/conf.d/proxy.d /etc/nginx-proxy
/etc/init.d/nginx reload
```

包本身不会删你的证书和配置，确认不再需要后再手动清理。正常卸载会先执行 `prerm`，自动调用 `wanlog off` 恢复 WAN 丢弃日志的原值；升级时若包管理器传递 `PKG_UPGRADE=1` 则保留，否则按卸载处理恢复一次，升级后重新开启即可。

## 快速开始

假设内网有一台 NAS：`192.168.1.10:8080`，想用 `https://nas.example.com:8443` 访问。

1. 打开 **服务 → Nginx Reverse Proxy → 添加**；
2. 填：
   - 名称：`nas`
   - 域名：`nas.example.com`
   - 监听端口：`8443`
   - 目标：`192.168.1.10:8080`
   - 证书：上传 `nas.example.com` 的证书和私钥（或选设备上已有证书）
   - 需要 WebSocket 就勾「WebSocket」；
3. 「保存并应用」；
4. 把 `nas.example.com` 解析到路由器 LAN 地址（测试可改本机 hosts）；
5. 浏览器打开 `https://nas.example.com:8443`。

需要从公网访问：

1. 规则里勾「允许公网访问」，保存并应用（插件会放行对应 TCP 端口）；
2. 确认上游服务只监听内网，不要把管理口直接暴露；
3. 建议同时开启 TLS 与 Basic Auth。

## 规则字段

| 字段 | 说明 |
|---|---|
| `name` | 规则标识，也是 `proxy.d/<name>.conf` 的文件名；只允许字母、数字、`_`、`-` |
| `domain` | 一个或多个域名，空格分隔；只用于 `server_name`，证书域名匹配需自行保证 |
| `listen` | 监听端口，默认 `443`；填 `80` 则明文（不建议） |
| `target` | `host:port`、`http://host:port` 或 `https://host:port`；https 上游自动开 SNI |
| `ip_family` | `both`（默认）/ `ipv4` / `ipv6` |
| `cert` | 证书：上传后的路径，或 `/etc/nginx-proxy/certs/<name>.crt`，或设备上已有绝对路径 |
| `websocket` | 补 `Upgrade` / `Connection: upgrade` 并强制 HTTP/1.1 |
| `auth` | 开启 Basic Auth；用户来自全局用户表 |
| `allow_wan` | 放行 WAN 到该监听端口（仅 TCP） |
| `redirect` | 生成 80 → 本规则 HTTPS 端口的跳转；需要域名和证书 |
| `f2b` | 开启该站点的 Fail2ban 防护；只影响日志与封禁，不影响代理本身 |
| `extra` | 逐行插入 `location` 的 nginx 指令；每行必须以 `;` 结尾，不能含 `{` `}` |
| `enabled` | 关闭后不渲染该规则，但保留配置 |

`target` 带 `https://` 时，插件会设置 `proxy_ssl_server_name on` 与 `proxy_ssl_name`，
适合上游本身是 HTTPS 的场景；上游是自签证书时目前不做校验跳过，需要自己在 `extra` 里补
`proxy_ssl_verify off;` 之类的指令。

## TLS

### 上传证书

页面「证书」里填名称并粘贴证书 / 私钥 PEM，保存后落在：

```
/etc/nginx-proxy/certs/<name>.crt
/etc/nginx-proxy/certs/<name>.key
```

证书链要完整（站点证书 + 中间证书），私钥不能带 passphrase。插件只检查 PEM 能否解析、
路径是否在允许列表内；证书与私钥是否匹配、链是否完整要自行保证，否则浏览器握手会失败。

### 使用已有证书

`cert` 也接受设备上的绝对路径，例如 acme.sh 签发的：

```
/etc/ssl/acme/nas.example.com.crt
```

对应私钥按 `.crt` → `.key` 推导。保存时证书与私钥必须同时存在才会出现在允许列表；如果文件是保存后才被删掉，渲染会跳过 SSL 配置，监听端口退化成明文，需要重新上传或改规则。

### 自签证书

```sh
mkdir -p /etc/nginx-proxy/certs
openssl req -x509 -nodes -newkey rsa:2048 -days 825 \
  -keyout /etc/nginx-proxy/certs/nas.example.com.key \
  -out    /etc/nginx-proxy/certs/nas.example.com.crt \
  -subj   "/CN=nas.example.com"
```

然后在规则里选这个证书。自签只适合内网，浏览器需要手动信任。

### 续期

插件**不负责证书续期**。用 acme.sh 时，把续期后的 deploy hook 指到本插件：

```sh
acme.sh --install-cert -d nas.example.com \
  --cert-file      /etc/nginx-proxy/certs/nas.example.com.crt \
  --key-file       /etc/nginx-proxy/certs/nas.example.com.key \
  --reloadcmd      "/usr/sbin/nginx-proxy apply"
```

`nginx-proxy apply` 会重新渲染、校验并 reload；只 reload 不会让 nginx 读到新证书文件的内容。

## Basic Auth

- 用户是**全局**的：在「认证用户」里增删，所有勾了 `auth` 的站点共用同一张表；
- 密码用 `openssl passwd -apr1` 存哈希，不保存明文；
- 应用时生成 `/etc/nginx-proxy/htpasswd/users`；
- 勾了 `auth` 但用户表为空时，所有请求都会被拒绝（fail-closed），不会出现「以为有认证其实没有」；
- 改用户或密码后要重新「保存并应用」才生效。

## Fail2ban 防护

内置一套轻量实现，不依赖 Python 版 `fail2ban`，也不需要额外装包。每条规则可以单独勾选
「Fail2ban 防护」；只有勾选的站点才会写访问日志。

- 日志：`/var/log/nginx-proxy/<section>.log`，格式只含来源 IP、时间、状态码、方法和 URI，不记录请求体或凭据；
- 触发：同一来源 IP 在 `findtime` 秒内出现 `maxretry` 次 401/403；
- 封禁：加入独立 nftables 表 `npxy_guard`，`bantime` 秒后自动过期；不写入 `fw4`，防火墙 reload 不会清掉；
- 白名单：私网、回环、链路本地和 CGNAT 地址永不封禁；路由器自身和 LAN 来源（包括 GUA 地址）也会在封禁前用路由表排除，不会把正常登录的管理员锁在外面；
- 静态资源（`/luci-static/`、`manifest.json`、常见 js/css/图片字体）的 401 不计入阈值，避免一打开登录页就被判成暴力破解；
- 日志超过 8 MB 自动轮转；`/var/log` 是 tmpfs，重启后清空；
- 页面可改阈值、选择统计哪些状态码、清空全部封禁；标准 fw4 固件自带 `nft`，精简固件若没有请先安装 `nftables`。

### 开销

- 没有规则勾选时：不启动守护进程，不写日志，零开销；
- 勾选后：主脚本、日志轮转子进程、`tail -F`、`awk` 共 4 个 busybox 进程，RSS 合计约 2–4 MB（VSZ 约 5–6 MB），空闲 CPU 接近 0；
- nginx 只对启用的站点写访问日志，使用 4 KB buffer / 5 秒 flush，单请求开销很小；
- 比安装 Python 版 `fail2ban`（包约 1.8 MB，另带 Python 运行时和 sqlite）轻得多。

### 注意

- 只适合客户端直连 nginx 的场景。如果前面还有 CDN/反向代理，`$remote_addr` 是上一跳地址，封禁会误伤；
- 401/403 是应用层状态，有些应用正常访问也会返回 403，请按站点谨慎勾选；
- 封禁表在重启或服务重启后清空；需要长期黑名单请用防火墙规则；
- 它不是 WAF，也不做限速，不能替代上游自身的认证和补丁。

## WAN 丢弃日志

这是 **系统级 fw4 设置**，不是按规则生效的防护：开启后记录 WAN 区域被拒绝/丢弃的包，
用于观察扫描和攻击面。默认限速 `1/minute`，避免刷爆 `logread` 的 512 KB 环形缓冲。

页面在「Fail2ban guard」下方有独立卡片；命令行：

```sh
nginx-proxy wanlog status    # 当前状态、WAN zone、原值
nginx-proxy wanlog on        # 记录原值，设置 log=1、log_limit=1/minute
nginx-proxy wanlog off       # 恢复原值
```

行为与边界：

- 按 `name=wan` 查找区域，不依赖 `@zone[N]` 顺序；
- 记录的是 `firewall.<wan>.log` 与 `log_limit` 的原值；`off` 时恢复，原值不存在则删除；
- 日志覆盖 input reject、forward reject 和 WAN outbound drop，三者共用同一个限速；
- 规则位于 `reject_from_wan` 链中，在 `npxy` 放行和 `ct status dnat accept` 之后，不会挡住反代端口或端口转发；
- 只适用于 fw4；fw3 固件请用 iptables 的 `-m limit` 自行实现；
- 它记录的是防火墙层丢弃，不记录 nginx 的 401/403；后者用上面的「Fail2ban 防护」。

查看：

```sh
logread | grep 'reject wan in:'
nft list table inet fw4 | grep -A3 'wan.log_limit'
```

卸载行为：

- 正常 `opkg remove` / `apk del` / LuCI 卸载会先执行 `prerm`，自动调用 `wanlog off` 恢复原值；
- 升级时包管理器若传递 `PKG_UPGRADE=1`，会跳过恢复并保留设置；若没有传递，则按卸载处理恢复原值（安全默认），升级后重新开启即可；
- 如果直接删文件、刷机或强制移除，`prerm` 不会执行；请在移除前手动运行 `nginx-proxy wanlog off`。

## 防火墙与公网访问

勾选「允许公网访问」后，插件维护两条防火墙规则：

```
npxy_v4 / npxy_v6：src=wan, proto=tcp, dest_port=<所有放行端口>, target=ACCEPT
```

注意：

- 只放行 TCP；UDP 服务不要用这个开关；
- 每次应用会先删掉所有 `npxy_*` 规则再重建，手动改这些规则会被覆盖；
- 这个开关只做防火墙放行，不是访问控制；公网暴露请叠加 TLS + Basic Auth，或只允许特定来源 IP。

## 命令行

```sh
nginx-proxy apply            # 渲染 + nginx -t + reload，失败回滚
nginx-proxy test             # 只渲染并 nginx -t，不改线上配置
nginx-proxy render <dir>     # 渲染到指定目录，便于比对
nginx-proxy show <section>   # 查看某条规则的渲染结果
nginx-proxy wanlog status    # WAN 丢弃日志状态
nginx-proxy wanlog on|off    # 开启 / 恢复 WAN 丢弃日志

nginx-proxy-guard status     # 防护状态、封禁数量、当前阈值
nginx-proxy-guard unban <ip> # 手动解封一个 IP
nginx-proxy-guard flush      # 清空全部封禁
```

改完 UCI 后也可以直接 `nginx-proxy apply`，适合脚本或 ansible 管理。

## 文件

```
/etc/config/nginx_proxy              规则与全局用户
/etc/nginx/conf.d/50-proxy.conf      本包入口
/etc/nginx/conf.d/proxy.d/*.conf     渲染后的站点
/etc/nginx-proxy/certs/              上传的证书
/etc/nginx-proxy/htpasswd/users      Basic Auth 用户
/etc/nginx-proxy/last-good/          上一次成功应用的配置
/usr/sbin/nginx-proxy-guard          Fail2ban 守护脚本
/usr/share/nginx-proxy/guard.awk     日志解析与封禁判断
/etc/init.d/nginx-proxy-guard        开机服务（有规则才启动）
/var/log/nginx-proxy/*.log           被保护站点的访问日志（tmpfs）
```

## 故障排查

| 现象 | 排查 |
|---|---|
| 502 Bad Gateway | 目标地址/端口不对，或上游只监听了 `127.0.0.1`；在路由器上 `nc -vz <host> <port>` |
| 404 / 默认站点 | 请求的 `Host` 与规则 `domain` 不一致；检查 DNS 或 hosts |
| 400 The plain HTTP request was sent to HTTPS port | 用了 `https://` 访问明文端口，或反了 |
| 401 | 规则开了 `auth` 但没带凭据；确认用户表非空并重新应用 |
| 证书错误 | 证书链不完整、域名不匹配，或选错了证书；`openssl x509 -noout -subject -ext subjectAltName -in <crt>` |
| 保存报 `nginx -t` 失败 | 看页面错误详情；常见是 `extra` 少了分号或含 `{}` |
| 改了没生效 | 必须点「保存并应用」；只「保存」不会渲染 |
| LuCI 打不开 | 本插件不碰 LuCI 配置；若固件带 `nginx-guard`，看 `logread \| grep nginx-guard` |
| 升级后规则没了 | 检查 `/etc/sysupgrade.conf` 是否保留 `/etc/nginx-proxy` 与 `/etc/config/nginx_proxy`；插件自身不写保留清单 |
| Fail2ban 显示已停止 | `nginx-proxy-guard needed; echo $?`；确认至少一条规则勾选并启用，再看 `logread \| grep nginx-proxy-guard` |
| WAN 丢弃日志没有输出 | `nginx-proxy wanlog status` 确认 `enabled=yes`；再 `nft list table inet fw4 \| grep wan.log_limit`，并确认有 WAN 入站流量 |
| 卸载后 WAN 日志设置还在 | `wanlog off` 未执行；先跑 `nginx-proxy wanlog off`，或检查包管理器的 `prerm` 是否被跳过 |
| 封禁不生效 | `nft list table inet npxy_guard`；确认请求确实返回 401/403，且来源不是私网/回环地址 |
| 正常用户被封 | 页面「清空全部封禁」，或 `nginx-proxy-guard unban <ip>`；再把该状态码从统计里去掉 |

## 限制

- 只做反向代理，不做负载均衡、缓存、WAF；
- Basic Auth 用户表是全局的，不能按站点隔离；
- 不管理证书续期；
- `extra` 是逃生口，写入的指令由使用者负责；
- 只支持 TCP 放行；
- Fail2ban 防护只解析 nginx 访问日志，不解析上游应用自己的日志；CDN 后面会封错地址；
- WAN 丢弃日志是全局 fw4 设置，会影响该区域所有丢弃流量，不是本插件独占；
- 依赖现有 nginx 的 `uci.conf` 结构（`include conf.d/*.conf`），换 Web 栈前先确认。

## 构建

```sh
# 在 OpenWrt SDK 根目录
ln -s /path/to/luci-app-nginx-proxy package/luci-app-nginx-proxy
make package/luci-app-nginx-proxy/compile V=s
```

或直接推 `v*` tag，由 GitHub Actions 同时构建 ipk（24.10.8）与 apk（25.12.6）。

## 许可

MIT
