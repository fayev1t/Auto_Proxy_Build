# auto_proxy

手里小鸡太多了，每次买新机器都要手动配置，VB了一个落地机上用的部署脚本，用sing-box走HY2协议，也可以顺带开一个 VLESS+REALITY 入站给客户端直连。

不用记命令，每次都是同一句：

```bash
sudo bash bash.sh
```

运行后是菜单，装好以后想看、想改、想导出，再运行一次选就行：

```text
========== auto_proxy ==========
sing-box 1.14.3，运行中；BBR 已开，UDP 缓冲区已调大
HY2 UDP 443，白名单 198.51.100.7；VLESS+REALITY TCP 443

  1. 配置 HY2
  2. 配置 VLESS+REALITY
  3. 配置 HY2 白名单
  4. 系统调优（BBR、UDP 缓冲区）
  5. 查看节点信息
  6. 导出节点全部信息（含密钥）
  7. 导入节点信息
  8. 手动编辑完整配置
  0. 退出
```

顶上两行是当前状态。没装的时候 1、2 显示“安装 HY2”“安装 VLESS+REALITY”，装好后变成“配置”，进去可以修改或删除。在某一步里按 Ctrl-C 只取消这一步、回到菜单，在菜单上按 Ctrl-C 或选 0 退出。

每个会改动机器的选项都一样：先跑 `sing-box check` 校验，再备份原文件、写入配置、重启 sing-box 并确认在监听；启动或监听失败自动回滚。部署途中 SSH 断了会自己跑完，按 Ctrl-C 会回滚到原样。备份在 `/var/backups/auto-proxy/`，sing-box 程序只在被替换时才备份。

## 菜单里的各项

**安装 / 配置 HY2**：中转机连这台用的入站。

- 第一次装会检查系统环境（Debian/Ubuntu、amd64/arm64）、补齐依赖，自动拉取对应架构的 sing-box 1.14.3（本地已有同版本就直接复用），并注册 systemd 开机自启。新装机器的日志级别默认 `warn`，不逐条记录连接。
- 问 UDP 端口（默认 443，被别的程序占着会让你换一个）和公网地址，默认打开 HY2 自带的 BBR（配置里的 `bbr_profile`）。
- 检测机器上原有的 HY2 密码和证书，有效的话询问是否直接复用（省得中转机还要改配置）；不复用或新机器就自动生成随机密码和自签名证书。
- 顺带问要不要调大 UDP 缓冲区上限（`net.core.rmem_max`、`net.core.wmem_max` 调到 `7500000`）。HY2 走 QUIC，系统默认只有 208KB，会限制吞吐。设置写在 `/etc/sysctl.d/99-zz-auto-proxy-udp-buffer.conf`，在 sing-box 重启前生效，脚本会打印撤销命令。现有值已经够大就不问，不会把调得更大的值改小；容器小鸡（OpenVZ/LXC）自动跳过。安装失败回滚时这项保留，调大上限本身不影响原服务。
- 改了端口的话白名单会跟着走。也可以在这里删除 HY2 入站，白名单只保护它的话一起删掉。

**安装 / 配置 VLESS+REALITY**：让客户端不经中转、走 TCP 直连本机，比如中转机挂了的时候，出口 IP 还是这台。可以单独装，不需要先装 HY2。

- 问 TCP 端口（默认 443，和 HY2 的 UDP 443 不冲突）和伪装站点（默认 `www.cloudflare.com`）。伪装站点要填域名，会先在本机用 openssl 检查它能不能用 TLS 1.3（X25519）和 h2 握手、证书对不对，不行就换一个。
- 已有的 UUID 和 REALITY 密钥有效的话询问是否复用（公钥由配置里的私钥推出，不再需要 `keypair.txt`），不复用或新开就生成新的。
- 顺带问要不要开系统 TCP BBR，设置写在 `/etc/sysctl.d/99-zz-auto-proxy-bbr.conf`，删掉它重启就恢复，脚本也会打印立即撤销的命令。容器小鸡改不了内核参数，会自动跳过。它只管 TCP，HY2 走 UDP 不受影响。
- TCP 端口对所有 IP 开放（没有密钥的连接会被 REALITY 转给伪装站点），有云防火墙或安全组的机器要自己在控制台放行这个 TCP 端口。
- 也可以在这里关闭 VLESS+REALITY（删除入站），检测到旧的 `keypair.txt`、`uuid.txt` 会顺便问要不要清理。

装 HY2 或 VLESS+REALITY 时，会自动给这两种入站加两条路由规则：先解析目标域名，再拒绝本机、内网和云元数据（如 `169.254.169.254`）这类非公网地址，免得通过代理反过来摸到落地机自己的内部服务。路由里已有拒绝 IPv6 的规则时，域名只解析 IPv4。第一次加放在路由规则最前面；之后重新配置只在原位置更新，不重复加也不挪位置，旧版本的规则同样在原位置合并。所以自己放在它们前面的规则会一直排在前面，比如把某个用户整体转给上游、让上游解析域名；这类规则不受内网拦截，只适合转给上游，别把直连出站放到前面。白名单、系统调优、导入和手动编辑不会动路由规则。

**配置 HY2 白名单**：没有云安全组的小鸡建议开。输入中转机的 IP 或网段，多个用逗号或空格隔开（不支持域名），没装 nftables 会自动装。

- 规则是 nftables 里单独一张 `inet auto_proxy` 表，只拦发到 HY2 UDP 端口的名单外来源，SSH 和其他端口不受影响。
- 规则文件在 `/etc/sing-box/hy2-whitelist.nft`，每次 sing-box 启动前加载，加载不上 sing-box 就不启动，免得裸奔。加减 IP 或者关掉，再选一次这项就行。
- 它只拦不开：本机开着 ufw 之类的防火墙的话端口还得自己放行；要是有东西清空了整套 nftables 规则（比如 nftables.service 默认配置里的 flush ruleset），重启一下 sing-box 白名单就回来了。

**系统调优**：单独开系统 TCP BBR 和调大 UDP 缓冲区，已经开了的不会再问。

**查看节点信息**：服务状态、公网地址、白名单、系统调优，以及中转机和客户端要用的对接信息：地址、端口、每个用户的密码或 UUID、SNI、公有证书、REALITY 公钥和 Short ID，还有每个 VLESS 用户可以直接粘贴的 sing-box 出站和 Clash Verge 节点。私钥不在这里显示。同样的内容每次部署后都会存到 `/etc/sing-box/relay-info.md`（0600）。

**导出节点全部信息**：把这台节点的一切导出成一个 JSON 文件（格式见下），默认写到当前目录的 `node.json`。文件权限 0600，属主是执行 sudo 的用户，方便 scp 走；文件里有全部私钥和密码，拿走后保管好。

**导入节点信息**：把导出的文件部署到这台机器，换机器时整台搬过去，中转机和客户端都不用改密钥。会先校验、列出跟本机现有配置的差别（私钥和文件内容不显示），确认后才部署。配置里的 IP 和本机公网 IP 对不上会提示你确认新地址。跟本机现有配置完全一样时直接跳过。

**手动编辑完整配置**：在编辑器里打开和导出一样的完整文件，保存退出后校验、列出改动，确认后部署；改错了可以回到编辑器接着改。依次尝试 `$VISUAL`、`$EDITOR`、`editor`、`nano`、`vim`、`vi`（sudo 一般会清掉 `EDITOR`，Debian/Ubuntu 默认就是 nano）。临时文件放在 `/run`（内存里），改完就删。

## 导出文件的格式

导出、导入、手动编辑用的是同一种 JSON 文件，每台落地机都一样：

```json
{
    "format": "auto-proxy",
    "version": 1,
    "exported_at": "2026-11-29T05:00:00Z",
    "sing_box_version": "1.14.3",
    "address": "203.0.113.10",
    "whitelist": {
        "inbound": "in-hy2-relay",
        "allow": ["198.51.100.7"]
    },
    "tuning": {
        "bbr": true,
        "udp_buffer": true
    },
    "reality_public_keys": {
        "in-vless-direct": "<REALITY 公钥>"
    },
    "config": {
        "...": "/etc/sing-box/config.json 原样放在这里"
    },
    "files": {
        "/etc/sing-box/hy2.crt": ["-----BEGIN CERTIFICATE-----", "...", "-----END CERTIFICATE-----"],
        "/etc/sing-box/hy2.key": ["-----BEGIN PRIVATE KEY-----", "...", "-----END PRIVATE KEY-----"]
    }
}
```

| 字段 | 内容 |
| --- | --- |
| `format`、`version` | 固定值，版本不认识的文件直接拒绝。 |
| `exported_at`、`sing_box_version` | 只做记录，导入时不用。 |
| `address` | 中转机和客户端连接用的公网 IP 或域名，只写进对接信息。 |
| `whitelist` | HY2 白名单，`null` 表示不开。`inbound` 是受保护的 HY2 入站 tag，端口跟着这个入站走；`allow` 是放行的 IP 或网段。 |
| `tuning` | `true` 表示确保开启系统 TCP BBR / 调大 UDP 缓冲区；`false` 表示不动，不会帮你关掉。 |
| `reality_public_keys` | 由私钥推出来的 REALITY 公钥，按入站 tag 列。导入和修改时会核对，对不上直接报错。 |
| `config` | 完整的 sing-box 配置，原样保存，自己加的出站、路由规则、多个用户都不会丢。HY2 密码、VLESS UUID、REALITY 私钥和 Short ID 都在这里。 |
| `files` | `config` 里 `certificate_path`、`key_path` 这类字段引用的证书和私钥文件，按行存成字符串数组；不是文本的存成 `{"base64": "..."}`。规则集、缓存这些不是密钥的文件不导出。 |

导入和手动编辑时按文件原样部署：不会挪动路由规则，哪个 HY2/VLESS 入站完全没有拒绝内网地址的规则会提醒；`files` 里的文件只写进配置所在目录（一般是 `/etc/sing-box`），不会覆盖别的系统文件，没被 `config` 引用的忽略，内容没变的不重写。
