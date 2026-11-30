# auto_proxy

面向 Debian/Ubuntu 的单机 `sing-box 1.14.3` 交互式 TUI 部署与运维脚本，同时支持 HY2、VLESS+REALITY 入站、多用户与上游转发代理链、独立入站端口放行以及目录化配置导入导出。

不用记命令，每次都是同一句：

```bash
sudo bash bash.sh
```

运行后进入分栏 TUI 菜单（方向键 `↑` / `↓` 移动选择，`Enter` 进入二级菜单或执行，`Esc` / `←` 返回主菜单，`q` 退出）：

```text
┌─────────────────────────────────────────────────────────────────────┐
│ Auto_Proxy_Build   sing-box 1.14.3 [运行中]   IP: 203.0.113.10      │
├──────────────────────────┬──────────────────────────────────────────┤
│ > HY2 代理链             │ [当前概览: HY2 代理链]                   │
│   Reality+VLESS 代理链   │ 状态: 运行中 (UDP :443)                  │
│   系统配置               │ 证书: hy2.crt                            │
│   端口放行               │ 用户: 2 个 (HK-Relay, Google-Relay)      │
│   配置导出               │ 转发出口: HK-Relay->out-direct           │
│   导入上游信息           │ SNI: hy2.internal                        │
├──────────────────────────┴──────────────────────────────────────────┤
│ 操作提示: 上下键选择  |  Enter 进入二级菜单  |  q 退出              │
└─────────────────────────────────────────────────────────────────────┘
```

菜单直接在当前终端窗口原位渲染，不切换独立屏幕；左侧展示六大功能入口，移动光标时右侧实时展示对应模块的当前配置与运行状态，执行二级菜单操作时直接在同一窗口接续输出与交互，完成后菜单继续在输出下方展开。

每个会改动服务或防火墙规则的操作均采用「临时目录预校验 + 自动备份 + 原子切换 + 失败回滚」事务模型（备份保存在 `/var/backups/auto-proxy/`，`sing-box` 程序仅在更换版本时才备份）。

## 六大菜单模块

### 1. HY2 代理链

用于中转对接或落地入站（UDP）。

- **安装 / 重配 HY2 入站**：自动检查系统（Debian/Ubuntu、amd64/arm64）与依赖、拉取并校验 `sing-box 1.14.3`、注册 systemd 开机自启；支持复用已有密码与证书或生成新自签证书；自动将私网/云元数据拒止规则加入路由。
- **管理接入用户**：支持新增用户（自动生成高强度随机密码或手动输入）、重置指定用户密码、删除多余用户并同步清理用户路由。
- **设置转发出口**：将指定用户或整条入站绑定到本机直出（`out-direct`）或「导入上游信息」添加的上游出站；绑定上游时的分流规则自动置于内网防护规则之前。单用户规则总排在整条入站规则之前；选「全部用户」会取代各用户单独设置的出口；整条入站走上游时把某个用户改回直出，会给该用户补一份 `resolve` + 内网拒绝规则，直出流量始终先过内网防护。
- **删除 HY2 入站**：移除入站及其关联路由引用。

### 2. Reality+VLESS 代理链

用于客户端直连或二级中转入站（TCP），无需先装 HY2 即可独立使用。

- **安装 / 重配 Reality 入站**：自动验证伪装站点支持 TLS 1.3（X25519）与 `h2`，支持复用或重新生成 UUID 与 REALITY 密钥对。
- **管理接入用户**：新增用户（自动生成 UUID v4 与 `xtls-rprx-vision`）、重置指定用户 UUID 或删除用户。
- **设置转发出口**：按用户或整条入站选择直出或转发至已导入上游出站。
- **删除 Reality 入站**：关闭入站并清理可选的旧版残留文件。

### 3. 系统配置

- **开启 / 检查 TCP BBR**：写入 `/etc/sysctl.d/99-zz-auto-proxy-bbr.conf` 并即时生效（容器环境自动跳过）。
- **调大 UDP 缓冲区**：将 `net.core.rmem_max` / `wmem_max` 调至 `7500000` 并写入 `/etc/sysctl.d/99-zz-auto-proxy-udp-buffer.conf`。
- **修改主机信息**：维护主机公网 IP、SSH 登录用户名与 SSH 端口（保存至 `/etc/sing-box/auto-proxy-host.json`，导出时自动写入 `node.json`）。
- **查看节点全部信息**：输出服务状态、主机信息、端口放行、内核调优及客户端/中转可用的连接凭据与配置片段（不展示私钥）。
- **手动编辑完整配置**：在 `/run`（tmpfs 内存目录）下打开编辑器修改 `config.json`、`port-allow.nft`、`sysctl.conf`、`node.json`、`reality.json`，退出后校验并列出变更确认部署。`port-allow.nft` 只认开头的 `# allow 协议 端口 来源` 行，下方 nft 规则按这些行重新生成，直接改规则会被拒绝并提示改写；只改 `node.json` 的 `address` 或 `host`（IP、用户、SSH 端口）时直接保存主机信息，不重启 sing-box。
- **整机配置导入还原**：从「全部导出」生成的目录包（`node.json`）迁移或还原整机配置与密钥。

### 4. 端口放行

独立于 `sing-box` 是否安装即可使用的主机入站端口放行管理，帮助新购机器快速收口端口。

- **规则语义**：在入站链默认拦截（`policy drop`，放行 `lo`、`established,related` 与 ICMP）的基础上，对所有已录入的「协议 + 端口 -> 放行 IP（全部放行或指定 IP/网段）」放行；所有端口与来源 IP 限制统一归口本模块管理展示。
- **默认预置与防锁死**：默认预置 `TCP 22`（以及检测到的非 22 当前 SSH 端口）为全部放行；收紧 SSH 端口放行 IP 时自动核对当前 `SSH_CONNECTION` 来源，避免操作失联。
- **自定义增删改**：支持新增任意 `TCP` / `UDP` / `TCP+UDP` 端口、切换「全部放行」或增删指定 IP/网段；安装或修改 HY2 / Reality 端口时如已开启端口放行会提示联动放行。
- **防火墙协同**：规则保存在 `/etc/sing-box/port-allow.nft` 并由 `auto-proxy-firewall.service` 持久化；若检测到启用了 `ufw`，确认后在确定 nftables 可用、真正应用规则时才关闭它，应用失败回滚时自动重新启用；检测到云厂商预设 `iptables INPUT` 拦截规则会给出提示（绝不执行 `flush ruleset` 也不会影响 Docker `forward` 链）。

### 5. 配置导出

- **全部导出（完整目录包）**：导出至指定目录（默认 `node/`，权限 `0600`），包含 `node.json`（含机器 `host` 信息）、`config.json`、`reality.json`、`port-allow.nft`、`sysctl.conf` 及全部证书与私钥，便于仓库归档、AI 核对排查最佳代理配置及整机还原。
- **下游导出（脱敏对接包）**：导出至指定目录（默认 `downstream/`），包含 `downstream.json`、仅含公开证书块的 `.crt` 文件以及可直接粘贴给客户端的 `connect-info.md`，**不包含任何服务端私钥**，支持导出全部用户或仅导出指定用户。

### 6. 导入上游信息

- **从下游 / 节点目录导入**：读取上游导出的 `downstream.json` 或 `node.json` 目录包，自动复制公钥 `.crt` 证书（不读取私钥）、添加 HY2 或 VLESS+REALITY 出站到 `outbounds` 并通过 `sing-box check` 校验部署，可顺便绑定至本机入站用户。
- **手动添加 HY2 上游**：交互录入上游出站 tag、地址、端口、密码、SNI 与可选公钥证书。
- **删除已导入上游**：移除指定上游出站及指向该出站的分流/DNS 规则。

## 导出目录格式

### 全部导出目录（`version: 2`）

```text
node/
├── node.json          # 元信息、host 机器信息与 ./ 相对路径索引
├── config.json        # 完整的 sing-box 配置
├── reality.json       # REALITY 公钥等对接参数（无 REALITY 入站时不生成）
├── port-allow.nft     # 端口放行 nftables 规则（未启用端口放行时不生成）
├── sysctl.conf        # TCP BBR 与 UDP 缓冲区 4 项内核参数
├── hy2.crt            # config.json 引用的证书与私钥文件
└── hy2.key
```

`node.json` 示例：

```json
{
    "format": "auto-proxy",
    "version": 2,
    "exported_at": "2026-11-29T05:00:00Z",
    "sing_box_version": "1.14.3",
    "address": "203.0.113.10",
    "host": {
        "ip": "203.0.113.10",
        "user": "root",
        "ssh_port": 22,
        "hostname": "proxy-node",
        "os": "Debian GNU/Linux 12 (bookworm)",
        "arch": "amd64"
    },
    "config": "./config.json",
    "reality": "./reality.json",
    "ports": "./port-allow.nft",
    "sysctl": "./sysctl.conf",
    "files": {
        "/etc/sing-box/hy2.crt": "./hy2.crt",
        "/etc/sing-box/hy2.key": "./hy2.key"
    }
}
```

### 下游导出目录（`auto-proxy-downstream` `version: 1`）

```text
downstream/
├── downstream.json    # 脱敏上游接入清单（端口、用户凭据、REALITY 公钥等）
├── hy2.crt            # 仅包含公开证书块（不含服务端私钥）
└── connect-info.md    # 汇总连接参数与 sing-box / Clash Verge 配置片段
```

向后兼容：本脚本继续兼容导入旧版含 `"whitelist": "./hy2-whitelist.nft"` 或不含 `"host"` / `"ports"` 字段的 `version: 2` 目录包；导入旧版 `hy2-whitelist.nft` 时会自动补全 `TCP 22` 与当前入站放行并升级为 `port-allow.nft`。
