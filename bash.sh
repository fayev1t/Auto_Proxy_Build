#!/usr/bin/env bash
set -euo pipefail

script_path="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"

python_ready() {
  command -v python3 >/dev/null && python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null
}

# Help needs neither root nor dependencies.
wants_help=0
if [[ "${1:-}" == help ]]; then
  wants_help=1
fi
for arg in "$@"; do
  case "$arg" in
    -h|--help) wants_help=1 ;;
  esac
done

if ((wants_help)); then
  if ! python_ready; then
    cat <<'HELP'
用法：sudo bash bash.sh
运行后是菜单：安装和配置 HY2、VLESS+REALITY，配置 HY2 白名单，系统调优，
查看节点信息，导出和导入节点全部信息（含密钥），手动编辑完整配置。
支持 Debian/Ubuntu、systemd、amd64/arm64，需要 Python 3.9 或更新版本。
HELP
    exit 0
  fi
else
  if [[ "$(id -u)" != 0 ]]; then
    if ! command -v sudo >/dev/null; then
      printf '%s\n' '需要 root 权限，请切换 root 后运行。' >&2
      exit 1
    fi
    exec sudo -- bash "$script_path" "$@"
  fi

  if [[ ! -f /etc/os-release ]]; then
    printf '%s\n' '无法识别发行版，仅支持 Debian/Ubuntu。' >&2
    exit 1
  fi
  . /etc/os-release
  case "${ID:-}" in
    debian|ubuntu) ;;
    *) printf '%s\n' '仅支持 Debian/Ubuntu。' >&2; exit 1 ;;
  esac
  case "$(uname -m)" in
    x86_64|aarch64|arm64) ;;
    *) printf '%s\n' '仅支持 amd64/arm64。' >&2; exit 1 ;;
  esac
  if [[ ! -d /run/systemd/system ]] || ! systemctl show --property=Version --value >/dev/null 2>&1; then
    printf '%s\n' '需要正在运行的 systemd。' >&2
    exit 1
  fi

  packages=()
  for item in python3:python3 curl:curl openssl:openssl ss:iproute2; do
    if ! command -v "${item%%:*}" >/dev/null; then
      packages+=("${item#*:}")
    fi
  done
  if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    packages+=(ca-certificates)
  fi
  if ((${#packages[@]})); then
    printf '安装缺失依赖：%s\n' "${packages[*]}"
    apt-get update
    apt-get install -y --no-install-recommends "${packages[@]}"
  fi
  if ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))'; then
    printf '%s\n' '需要 Python 3.9 或更新版本（建议 Debian 11+ / Ubuntu 22.04+）。' >&2
    exit 1
  fi
fi

# Keep stdin connected to the terminal for interactive confirmations.
exec python3 /dev/fd/3 "$@" 3<<'AUTO_PROXY_PYTHON'
from __future__ import annotations

import argparse
import base64
import contextlib
import copy
import fcntl
import fnmatch
import grp
import hashlib
import ipaddress
import json
import os
import platform
import pwd
import re
import secrets
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import uuid
from dataclasses import dataclass, field, replace
from datetime import datetime, timezone
from pathlib import Path

SING_BOX_VERSION = "1.14.3"


class InstallError(Exception):
    """An operation cannot safely continue."""


class InputClosed(InstallError):
    """The terminal is gone, so nothing more can be asked."""


def say(*values, file=None) -> None:
    """Print status; a vanished terminal (dropped SSH) must never abort or skip a rollback."""
    try:
        print(*values, file=file or sys.stdout, flush=True)
    except (OSError, ValueError):
        pass


class Runner:
    def run(
        self,
        args: list[str],
        *,
        check: bool = True,
        cwd: Path | None = None,
        timeout: int = 40,
    ) -> subprocess.CompletedProcess:
        env = dict(
            os.environ,
            LC_ALL="C",
            SYSTEMD_COLORS="0",
            SYSTEMD_PAGER="cat",
            # Output is captured, so apt and needrestart must never wait on a hidden prompt.
            DEBIAN_FRONTEND="noninteractive",
            NEEDRESTART_SUSPEND="1",
        )
        # sing-box otherwise uses the invoking sudo user's ownership for new files.
        for name in ("SUDO_USER", "SUDO_UID", "SUDO_GID"):
            env.pop(name, None)
        try:
            result = subprocess.run(
                [str(arg) for arg in args],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                cwd=cwd,
                env=env,
                timeout=timeout,
                check=False,
                # Ctrl-C and SSH hangups reach only the installer, which decides whether
                # to stop, finish or roll back; a killed systemctl could break a rollback.
                start_new_session=True,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise InstallError(f"无法执行 {Path(args[0]).name}：{error}") from error
        if check and result.returncode:
            detail = (result.stderr or result.stdout).strip()[-2000:]
            raise InstallError(f"{Path(args[0]).name} 执行失败：{detail}")
        return result


class Prompt:
    def ask(self, message: str, default: str = "") -> str:
        suffix = f" [{default}]" if default else ""
        try:
            return input(f"{message}{suffix}：").strip() or default
        except EOFError as error:
            raise InputClosed("输入已结束，已取消。") from error

    def confirm(self, message: str, default: bool = True) -> bool:
        while True:
            answer = self.ask(message + " (y/n)", "y" if default else "n").lower()
            if answer in ("y", "yes"):
                return True
            if answer in ("n", "no"):
                return False
            print("请输入 y 或 n。")

    def choose(self, message: str, choices: list[str]) -> int:
        if len(choices) == 1:
            return 0
        print(message)
        for index, label in enumerate(choices, 1):
            print(f"  {index}. {label}")
        while True:
            answer = self.ask("选择编号", "1")
            if answer.isdigit() and 1 <= int(answer) <= len(choices):
                return int(answer) - 1
            print("请输入列表中的编号。")


class SignalGuard:
    """Ctrl-C, SIGTERM and SSH hangups stop the script, except while it deploys.

    While deploying, a signal only takes effect at the next checkpoint, so files and the
    service are never left half-changed and a rollback always runs to the end. A hangup
    alone is just recorded: nothing needs the terminal any more, so finishing is better.
    """

    signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

    def __init__(self) -> None:
        self.deferring = False
        self.received: list[int] = []
        self.previous: dict = {}

    def install(self) -> None:
        for signum in self.signals:
            self.previous[signum] = signal.signal(signum, self.handle)

    def restore(self) -> None:
        for signum, handler in self.previous.items():
            signal.signal(signum, handler)
        self.previous.clear()

    def handle(self, signum, frame) -> None:
        self.received.append(signum)
        if not self.deferring:
            raise InstallError(f"收到信号 {signum}，已停止。")

    @property
    def stop_requested(self) -> bool:
        return any(signum != signal.SIGHUP for signum in self.received)

    def checkpoint(self) -> None:
        if self.stop_requested:
            raise InstallError("收到中断信号，已停止。")

    @contextlib.contextmanager
    def deferred(self):
        # A signal already swallowed by an earlier best-effort step must not cancel this.
        self.received.clear()
        self.deferring = True
        try:
            yield
        finally:
            self.deferring = False


def json_bytes(value: dict) -> bytes:
    return (json.dumps(value, ensure_ascii=False, indent=2) + "\n").encode()


def check_config(value) -> dict:
    """The shapes the rest of this script relies on; sing-box check validates the rest."""
    if not isinstance(value, dict) or not isinstance(value.get("inbounds", []), list):
        raise InstallError("配置必须是 JSON 对象，inbounds 必须是数组。")
    if any(not isinstance(item, dict) for item in value.get("inbounds", [])):
        raise InstallError("配置包含无法识别的入站。")
    for section in ("route", "dns"):
        if section in value and not isinstance(value[section], dict):
            raise InstallError(f"配置的 {section} 必须是 JSON 对象。")
    for inbound in value.get("inbounds", []):
        tls = inbound.get("tls", {})
        if not isinstance(tls, dict) or not isinstance(tls.get("reality", {}), dict):
            raise InstallError("配置的 TLS/REALITY 格式无法识别。")
    return value


def load_config(path: Path) -> dict:
    if not path.exists():
        return {
            "log": {"level": "warn", "timestamp": True},
            "inbounds": [],
            "outbounds": [{"type": "direct", "tag": "out-direct"}],
            "route": {
                "rules": [{"ip_version": 6, "action": "reject"}],
                "final": "out-direct",
            },
        }
    try:
        value = json.loads(path.read_text())
    except (ValueError, OSError) as error:
        raise InstallError(f"无法读取 {path}，需要有效 JSON；原文件未修改。") from error
    return check_config(value)


def validate_name(value: str) -> str:
    if not isinstance(value, str):
        raise InstallError("请输入有效 IP 或域名。")
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        pass
    try:
        ascii_name = value.encode("idna").decode("ascii")
    except UnicodeError as error:
        raise InstallError("请输入有效 IP 或域名。") from error
    labels = ascii_name.rstrip(".").split(".")
    if len(ascii_name) > 253 or any(
        not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
        for label in labels
    ):
        raise InstallError("请输入有效 IP 或域名，不要包含协议、端口或路径。")
    return ascii_name.rstrip(".")


def validate_port(value: str | int) -> int:
    try:
        port = int(value)
    except (ValueError, TypeError) as error:
        raise InstallError("端口必须是 1～65535 的整数。") from error
    if str(port) != str(value) or not 1 <= port <= 65535:
        raise InstallError("端口必须是 1～65535 的整数。")
    return port


VLESS_TAG = "in-vless-direct"
VLESS_USER = "Direct"
VLESS_FLOW = "xtls-rprx-vision"
REALITY_TARGET = "www.cloudflare.com"  # the site REALITY borrows its TLS handshake from
# DER prefixes that wrap a raw 32-byte X25519 private or public key.
X25519_PRIVATE_DER = bytes.fromhex("302e020100300506032b656e04220420")
X25519_PUBLIC_DER = bytes.fromhex("302a300506032b656e032100")


def validate_site(value: str) -> str:
    """Clients send the REALITY site as their SNI, so it has to be a domain."""
    name = validate_name(value)
    try:
        ipaddress.ip_address(name)
    except ValueError:
        return name
    raise InstallError("伪装站点要填域名，客户端会把它用作 SNI。")


def is_reality(inbound: dict) -> bool:
    return inbound.get("type") == "vless" and bool(
        inbound.get("tls", {}).get("reality", {}).get("enabled")
    )


def inbound_label(inbound: dict, index: int) -> str:
    return inbound.get("tag") or f"inbounds[{index}]"


def prune_rule(rule: dict, removed_tags: set[str]) -> dict | None:
    """A removed inbound cannot match; never turn a narrow rule into a catch-all."""
    result = copy.deepcopy(rule)
    if result.get("type") == "logical":
        children = [prune_rule(child, removed_tags) for child in result["rules"]]
        if children == result["rules"]:
            return result
        if result.get("invert"):
            raise InstallError("有反向逻辑规则引用了要删除的入站，请先在“手动编辑完整配置”里处理。")
        if result.get("mode") == "and" and any(child is None for child in children):
            return None
        result["rules"] = [child for child in children if child is not None]
        return result if result["rules"] else None
    tags = result.get("inbound")
    if tags is None:
        return result
    tags = [tags] if isinstance(tags, str) else tags
    if not removed_tags.intersection(tags):
        return result
    if result.get("invert"):
        raise InstallError("有反向规则引用了要删除的入站，请先在“手动编辑完整配置”里处理。")
    remaining = [tag for tag in tags if tag not in removed_tags]
    if not remaining:
        return None
    result["inbound"] = remaining
    return result


def remove_inbounds(config: dict, indices: set[int]) -> dict:
    """Drop these inbounds, and their tags from route and DNS rules."""
    result = copy.deepcopy(config)
    inbounds = result.get("inbounds", [])
    removed = {
        item["tag"] for index, item in enumerate(inbounds) if index in indices and item.get("tag")
    }
    result["inbounds"] = [item for index, item in enumerate(inbounds) if index not in indices]
    for section in ("route", "dns"):
        if "rules" in result.get(section, {}):
            rules = [prune_rule(rule, removed) for rule in result[section]["rules"]]
            result[section]["rules"] = [rule for rule in rules if rule is not None]
    return result


def unique_tag(config: dict, base: str) -> str:
    tags = {item.get("tag") for item in config.get("inbounds", [])}
    tag = base
    while tag in tags:
        tag += "-new"
    return tag


def choose_inbound(config: dict, prompt) -> tuple[dict, int | None]:
    candidates = [
        (index, item)
        for index, item in enumerate(config.get("inbounds", []))
        if item.get("type") == "hysteria2"
    ]
    if candidates:
        choice = prompt.choose(
            "发现多个 HY2 入站，请选择要管理的入站：",
            [
                f"{item.get('tag', '(无 tag)')} / UDP {item.get('listen_port', '?')}"
                for _, item in candidates
            ],
        )
        index, inbound = candidates[choice]
        return copy.deepcopy(inbound), index
    return {
        "type": "hysteria2",
        "tag": unique_tag(config, "in-hy2-relay"),
        "listen": "0.0.0.0",
        "listen_port": 443,
        "users": [{"name": "HK-Relay"}],
        "tls": {"enabled": True},
        "bbr_profile": "standard",
    }, None


def choose_reality(config: dict, prompt) -> tuple[dict, int | None]:
    candidates = [
        (index, item) for index, item in enumerate(config.get("inbounds", [])) if is_reality(item)
    ]
    if candidates:
        choice = prompt.choose(
            "发现多个 VLESS+REALITY 入站，请选择要管理的入站：",
            [
                f"{item.get('tag', '(无 tag)')} / TCP {item.get('listen_port', '?')}"
                for _, item in candidates
            ],
        )
        index, inbound = candidates[choice]
        return copy.deepcopy(inbound), index
    return {
        "type": "vless",
        "tag": unique_tag(config, VLESS_TAG),
        "listen": "0.0.0.0",
        "listen_port": 443,
        "users": [{"name": VLESS_USER, "flow": VLESS_FLOW}],
        "tls": {"enabled": True, "reality": {"enabled": True}},
    }, None


def private_guard(config: dict, inbounds: list[dict]) -> bool:
    """Keep proxy clients off this host's loopback, LAN and cloud metadata addresses.

    Domains are resolved first so names that point at private addresses are caught too.
    A new pair goes first so earlier route rules cannot send such traffic out. An existing
    pair is rewritten where it stands: rules placed ahead of it by hand, such as one that
    hands a user to an upstream that resolves the domain itself, stay ahead. One pair
    covers every managed inbound. Returns whether the route changed.
    """
    for inbound in inbounds:
        if not inbound.get("tag"):
            base = "in-hy2-relay" if inbound.get("type") == "hysteria2" else VLESS_TAG
            inbound["tag"] = unique_tag(config, base)
    tags = [inbound["tag"] for inbound in inbounds]
    route = config.setdefault("route", {})
    rules = route.setdefault("rules", [])
    if not isinstance(rules, list):
        raise InstallError("旧配置的 route.rules 必须是数组。")
    resolve = {"inbound": tags, "action": "resolve"}
    if {"ip_version": 6, "action": "reject"} in rules:
        resolve["strategy"] = "ipv4_only"  # match a route that already rejects IPv6
    reject = {"inbound": tags, "ip_is_private": True, "action": "reject"}

    def managed(rule) -> bool:
        # Also matches older pairs covering only some of these inbounds, and a resolve rule
        # whose strategy changed.
        names = rule.get("inbound") if isinstance(rule, dict) else None
        if not isinstance(names, list) or not names or any(name not in tags for name in names):
            return False
        if rule.get("action") == "resolve":
            return set(rule) <= {"inbound", "action", "strategy"}
        return rule == {"inbound": names, "ip_is_private": True, "action": "reject"}

    # The new pair takes the place of the first old rule, or goes first if there is none.
    position = next((index for index, rule in enumerate(rules) if managed(rule)), 0)
    updated = [rule for rule in rules if not managed(rule)]
    updated[position:position] = [resolve, reject]
    if updated == rules:
        return False
    rules[:] = updated
    return True


def guarded(config: dict, tag) -> bool:
    """Whether some route rule rejects private addresses for this inbound."""
    route = config.get("route") if isinstance(config.get("route"), dict) else {}
    rules = route.get("rules") if isinstance(route.get("rules"), list) else []
    for rule in rules:
        if not isinstance(rule, dict) or not set(rule) <= {"inbound", "ip_is_private", "action"}:
            continue
        names = rule.get("inbound")
        names = [names] if isinstance(names, str) else names
        if (
            rule.get("action") == "reject"
            and rule.get("ip_is_private") is True
            and (names is None or (isinstance(names, list) and tag in names))
        ):
            return True
    return False


def certificate_blocks(text: str) -> str:
    # Some existing PEM files combine certificates and private keys.
    blocks = re.findall(
        r"-----BEGIN CERTIFICATE-----\s+[A-Za-z0-9+/=\s]+-----END CERTIFICATE-----", text
    )
    return "\n".join(blocks) + "\n" if blocks else ""


def report_certificate(inbound: dict, base_dir: Path, sources: dict) -> str:
    """The public certificate the relay pins, from an inline PEM or the certificate file."""
    tls = inbound.get("tls") if isinstance(inbound.get("tls"), dict) else {}
    inline = tls.get("certificate")
    if isinstance(inline, list):
        inline = "\n".join(line for line in inline if isinstance(line, str))
    if isinstance(inline, str) and inline:
        return certificate_blocks(inline)
    path = credential_path(tls.get("certificate_path"), base_dir)
    if path is None:
        return ""
    try:
        return certificate_blocks(Path(sources.get(path, path)).read_text())
    except (OSError, ValueError):
        return ""


def hy2_report(address: str, inbound: dict, certificate: str, title: str) -> str:
    tls = inbound.get("tls") if isinstance(inbound.get("tls"), dict) else {}
    details = [f"- 地址：`{address}`", f"- UDP 端口：`{inbound.get('listen_port', '')}`"]
    for user in inbound.get("users") or []:
        if isinstance(user, dict):
            name = f"（{user['name']}）" if user.get("name") else ""
            details.append(f"- 密码{name}：`{user.get('password', '')}`")
    details.append(f"- SNI：`{tls.get('server_name', '')}`")
    obfs = inbound.get("obfs")
    for name, value in obfs.items() if isinstance(obfs, dict) else ():
        details.append(f"- 混淆 {name}：`{value}`")
    alpn = tls.get("alpn")
    if alpn:
        details.append(f"- ALPN：`{alpn if isinstance(alpn, str) else ', '.join(alpn)}`")
    text = f"{title}\n\n" + "\n".join(details) + "\n"
    if certificate:
        text += f"\n## 公有证书\n\n```pem\n{certificate.strip()}\n```\n"
    return text


def vless_report(address: str, inbound: dict, public_key: str, title: str) -> str:
    """What a client needs to reach this host directly, in the formats the clients use."""
    tls, port = inbound["tls"], inbound.get("listen_port", "")
    short_ids = tls["reality"].get("short_id") or [""]
    short_ids = [short_ids] if isinstance(short_ids, str) else short_ids
    short_ids = [str(item) for item in short_ids] if isinstance(short_ids, list) else [""]
    short_id = short_ids[0] if short_ids else ""
    users = [user for user in inbound.get("users") or [] if isinstance(user, dict)]
    details = [
        f"- 地址：`{address}`",
        f"- TCP 端口：`{port}`",
        f"- SNI：`{tls.get('server_name', '')}`",
        f"- 公钥：`{public_key}`",
        "- Short ID：" + "、".join(f"`{item}`" for item in short_ids),
    ]
    for user in users:
        flow = user.get("flow") or ""
        details.append(
            f"- 用户 {user.get('name') or VLESS_USER}：UUID `{user.get('uuid', '')}`"
            + (f"，Flow `{flow}`" if flow else "")
        )
    text = f"{title}\n\n" + "\n".join(details) + "\n"
    quote = json.dumps  # a JSON string is also a valid double-quoted YAML scalar
    for user in users:
        name, flow = user.get("name") or VLESS_USER, user.get("flow") or ""
        suffix = f"（{name}）" if len(users) > 1 else ""
        outbound = {
            "type": "vless",
            "tag": "out-proxy",
            "server": address,
            "server_port": port,
            "uuid": user.get("uuid", ""),
            **({"flow": flow} if flow else {}),
            "packet_encoding": "xudp",
            "tls": {
                "enabled": True,
                "server_name": tls.get("server_name", ""),
                "utls": {"enabled": True, "fingerprint": "chrome"},
                "reality": {"enabled": True, "public_key": public_key, "short_id": short_id},
            },
        }
        clash = [
            f"- name: {quote(name)}",
            "  type: vless",
            f"  server: {quote(address)}",
            f"  port: {port}",
            f"  uuid: {quote(user.get('uuid', ''))}",
            "  udp: true",
            "  tls: true",
            *([f"  flow: {quote(flow)}"] if flow else []),
            "  network: tcp",
            "  packet-encoding: xudp",
            f"  servername: {quote(tls.get('server_name', ''))}",
            "  reality-opts:",
            f"    public-key: {quote(public_key)}",
            f"    short-id: {quote(short_id)}",
            "  client-fingerprint: chrome",
            "  smux:",
            "    enabled: false",
        ]
        text += (
            f"\n## sing-box 客户端出站{suffix}\n\n```json\n"
            + json.dumps(outbound, ensure_ascii=False, indent=4)
            + f"\n```\n\n## Clash Verge 节点{suffix}\n\n```yaml\n"
            + "\n".join(clash)
            + "\n```\n"
        )
    return text


def render_report(
    address: str,
    config: dict,
    base_dir: Path,
    public_keys: dict,
    sources: dict | None = None,
) -> str:
    """relay-info.md: what the relay and direct clients need, for every HY2 and REALITY inbound.

    `sources` maps certificate paths to staged copies not yet deployed.
    """
    sources = sources or {}
    inbounds = list(enumerate(config.get("inbounds", [])))
    hy2 = [inbound for _, inbound in inbounds if inbound.get("type") == "hysteria2"]
    reality = [(index, inbound) for index, inbound in inbounds if is_reality(inbound)]
    parts = []
    for inbound in hy2:
        title = "# HY2 上游对接信息" + (f"（{inbound.get('tag', '')}）" if len(hy2) > 1 else "")
        certificate = report_certificate(inbound, base_dir, sources)
        parts.append(hy2_report(address, inbound, certificate, title))
    for index, inbound in reality:
        label = inbound_label(inbound, index)
        title = "# VLESS+REALITY 直连信息" + (f"（{label}）" if len(reality) > 1 else "")
        parts.append(vless_report(address, inbound, public_keys.get(label, ""), title))
    if not parts:
        return f"# 对接信息\n\n- 地址：`{address}`\n\n配置里没有 HY2 或 VLESS+REALITY 入站。\n"
    return "\n".join(parts)


NFT_TABLE = "auto_proxy"  # "table inet auto_proxy" belongs to this script alone


def parse_networks(text: str) -> list:
    """Relay sources for the whitelist, merged because nft rejects overlapping intervals."""
    networks = []
    for item in re.split(r"[\s,，、;；]+", text.strip()):
        if not item:
            continue
        try:
            if "%" in item:  # an IPv6 zone only means something on one host
                raise ValueError(item)
            network = ipaddress.ip_network(item, strict=False)
        except ValueError as error:
            raise InstallError(f"{item} 不是有效的 IP 或网段，不支持域名。") from error
        if network.prefixlen == 0:
            raise InstallError(f"{item} 等于不限制来源；不需要白名单就关掉它。")
        if ipaddress.ip_interface(item).ip != network.network_address:
            raise InstallError(f"{item} 的主机位不为 0，网段应写成 {network}。")
        networks.append(network)
    if not networks:
        raise InstallError("至少输入一个中转机 IP 或网段。")
    return [
        network
        for version in (4, 6)
        for network in ipaddress.collapse_addresses(n for n in networks if n.version == version)
    ]


def network_list(networks: list) -> list[str]:
    return [
        str(item.network_address) if item.prefixlen == item.max_prefixlen else str(item)
        for item in networks
    ]


def format_networks(networks: list) -> str:
    return ", ".join(network_list(networks))


def read_whitelist(path: Path) -> tuple[int, list] | None:
    """The port and sources of a whitelist file written by whitelist_rules()."""
    try:
        text = path.read_text()
    except OSError:
        return None
    port = re.search(r"udp dport (\d+) counter drop", text)
    elements = ",".join(re.findall(r"elements = \{([^}]*)\}", text))
    try:
        return (int(port[1]), parse_networks(elements)) if port else None
    except InstallError:
        return None


def whitelist_rules(port: int, networks: list) -> str:
    """Drop HY2 packets from other sources; other tables, ports and TCP are left alone."""
    sets = ""
    for version in (4, 6):
        items = [item for item in networks if item.version == version]
        elements = f"    elements = {{ {format_networks(items)} }}\n" if items else ""
        sets += (
            f"  set hy2_allow_v{version} {{\n    type ipv{version}_addr\n    flags interval\n"
            f"{elements}  }}\n"
        )
    return (
        "#!/usr/sbin/nft -f\n"
        "# Managed by auto_proxy bash.sh: only these sources may reach the HY2 UDP port.\n"
        "# sing-box.service loads it before starting; rerun bash.sh to change or remove it.\n"
        # Declaring, deleting and redefining the table replaces it in one transaction.
        f"table inet {NFT_TABLE}\ndelete table inet {NFT_TABLE}\n"
        f"table inet {NFT_TABLE} {{\n{sets}  chain hy2_input {{\n"
        "    type filter hook input priority -10; policy accept;\n"
        f'    udp dport {port} iif "lo" accept\n'
        f"    udp dport {port} ip saddr @hy2_allow_v4 accept\n"
        f"    udp dport {port} ip6 saddr @hy2_allow_v6 accept\n"
        f"    udp dport {port} counter drop\n"
        "  }\n}\n"
    )


def find_hy2(config: dict, tag) -> dict | None:
    for inbound in config.get("inbounds", []):
        if tag and inbound.get("tag") == tag and inbound.get("type") == "hysteria2":
            return inbound
    return None


def hy2_port(config: dict, tag) -> int:
    """The UDP port of the HY2 inbound a whitelist protects."""
    inbound = find_hy2(config, tag)
    if inbound is None:
        raise InstallError(f"白名单指定的 {tag} 不是配置里的 HY2 入站。")
    try:
        return validate_port(inbound.get("listen_port"))
    except InstallError as error:
        raise InstallError(f"HY2 入站 {tag} 的 listen_port 无效：{error}") from error


SERVICE = "sing-box.service"


@dataclass
class Layout:
    root: Path = Path("/")

    def at(self, path: str) -> Path:
        return self.root / path.lstrip("/")

    @property
    def config(self) -> Path:
        return self.at("/etc/sing-box/config.json")

    @property
    def binary(self) -> Path:
        return self.at("/usr/local/bin/sing-box")

    @property
    def unit(self) -> Path:
        return self.at(f"/etc/systemd/system/{SERVICE}")

    @property
    def report(self) -> Path:
        return self.at("/etc/sing-box/relay-info.md")

    @property
    def whitelist(self) -> Path:
        return self.at("/etc/sing-box/hy2-whitelist.nft")

    @property
    def whitelist_dropin(self) -> Path:
        return self.at(f"/etc/systemd/system/{SERVICE}.d/auto-proxy-whitelist.conf")

    @property
    def backups(self) -> Path:
        return self.at("/var/backups/auto-proxy")


@dataclass
class Service:
    exists: bool
    binary: Path
    config: Path
    cwd: Path
    base_dir: Path
    active: bool = False
    enabled: str = "disabled"
    uid: int = 0
    gid: int = 0
    main_pid: int = 0
    control_group: str = ""
    files: list[Path] = field(default_factory=list)


def parse_exec_start(unit_text: str, cwd: Path) -> tuple[Path, Path, Path]:
    section = ""
    commands = []
    for line in re.sub(r"\\\n\s*", " ", unit_text).splitlines():
        line = line.strip()
        if not line or line.startswith(("#", ";")):
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1]
        elif section == "Service" and re.match(r"ExecStart\s*=", line):
            command = line.split("=", 1)[1].strip()
            if command:
                commands.append(command)
            else:
                commands.clear()
    if len(commands) != 1 or any(char in commands[0] for char in ("$", "%", "\x00", "\\")):
        raise InstallError(
            "无法安全识别 ExecStart（多命令、变量、转义或占位符），请先整理现有服务。"
        )
    try:
        args = shlex.split(commands[0])
    except ValueError as error:
        raise InstallError("ExecStart 引号格式无法识别。") from error
    if not args or not args[0].startswith("/") or Path(args[0]).name != "sing-box":
        raise InstallError("现有服务需要直接使用绝对路径启动 sing-box，暂不支持 shell 包装。")
    parser = argparse.ArgumentParser(add_help=False, exit_on_error=False, allow_abbrev=False)
    parser.add_argument("command", choices=["run"])
    parser.add_argument("-c", "--config", action="append", default=[])
    parser.add_argument("-C", "--config-directory", action="append", default=[])
    parser.add_argument("-D", "--directory")
    parser.add_argument("--disable-color", action="store_true")
    try:
        options, unknown = parser.parse_known_args(args[1:])
    except (argparse.ArgumentError, SystemExit) as error:
        raise InstallError("无法识别现有 sing-box 启动参数。") from error
    if unknown:
        raise InstallError("现有服务包含暂不支持的启动参数，请先整理现有服务。")
    base = Path(options.directory or cwd)
    if not base.is_absolute():
        base = cwd / base
    base = base.resolve()
    paths = [Path(path) if Path(path).is_absolute() else base / path for path in options.config]
    for directory in options.config_directory:
        directory = Path(directory)
        if not directory.is_absolute():
            directory = base / directory
        files = sorted(directory.glob("*.json"))
        paths.extend(files or [directory / "config.json"])
    if not paths:
        paths = [base / "config.json"]
    if len(paths) != 1:
        raise InstallError("检测到多文件/分片配置；请先合并为单个 JSON 文件再安装，原文件未修改。")
    return Path(args[0]), paths[0], base


def discover_service(runner: Runner, layout: Layout) -> Service:
    properties = (
        "LoadState,ActiveState,UnitFileState,MainPID,ControlGroup,User,Group,"
        "DynamicUser,RootDirectory,RootImage,WorkingDirectory,FragmentPath,DropInPaths,NeedDaemonReload"
    )
    result = runner.run(["systemctl", "show", SERVICE, f"--property={properties}"])
    values = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
    load_state = values.get("LoadState")
    if load_state == "not-found":
        if layout.unit.exists() or layout.unit.is_symlink():
            raise InstallError("服务文件已存在但 systemd 无法加载，请先检查服务文件。")
        return Service(False, layout.binary, layout.config, layout.root, layout.root)
    if load_state != "loaded":
        raise InstallError(f"现有服务状态为 {load_state}，请先解除屏蔽或修复服务。")
    if values.get("NeedDaemonReload") == "yes":
        raise InstallError("现有服务文件有尚未加载的变更，请先核对并运行 systemctl daemon-reload。")
    if values.get("UnitFileState") not in ("enabled", "enabled-runtime", "disabled"):
        raise InstallError("现有服务不是可正常 enable/disable 的常规服务，请先整理服务。")
    if values.get("ActiveState") not in ("active", "inactive", "failed"):
        raise InstallError("现有服务正在切换状态，请稍后重试。")
    if values.get("DynamicUser") == "yes" or values.get("RootDirectory") or values.get("RootImage"):
        raise InstallError("暂不支持 DynamicUser、RootDirectory 或 RootImage 服务。")
    cwd = Path(values.get("WorkingDirectory") or layout.root)
    if not cwd.is_absolute() or not cwd.is_dir():
        raise InstallError("无法识别现有服务的 WorkingDirectory。")
    text = runner.run(["systemctl", "cat", SERVICE]).stdout
    binary, config, base_dir = parse_exec_start(text, cwd)
    if not base_dir.is_dir():
        raise InstallError(f"现有服务工作目录不存在：{base_dir}")
    try:
        user = values.get("User") or "root"
        account = pwd.getpwuid(int(user)) if user.isdigit() else pwd.getpwnam(user)
        group = values.get("Group")
        gid = account.pw_gid
        if group:
            gid = int(group) if group.isdigit() else grp.getgrnam(group).gr_gid
    except KeyError as error:
        raise InstallError("现有服务的用户或组不存在。") from error
    files = shlex.split(values.get("DropInPaths", ""))
    if values.get("FragmentPath"):
        files.append(values["FragmentPath"])
    return Service(
        exists=True,
        binary=binary,
        config=config,
        cwd=cwd,
        base_dir=base_dir,
        active=values["ActiveState"] == "active",
        enabled=values["UnitFileState"],
        uid=account.pw_uid,
        gid=gid,
        main_pid=int(values.get("MainPID") or 0),
        control_group=values.get("ControlGroup", ""),
        files=[Path(path) for path in files],
    )


def process_belongs(pid: int, service: Service, proc: Path) -> bool:
    if not service.active or not pid:
        return False
    if pid == service.main_pid:
        return True
    if not service.control_group:
        return False
    try:
        groups = (proc / str(pid) / "cgroup").read_text().splitlines()
    except OSError:
        return False
    for line in groups:
        group = line.split(":", 2)[-1]
        if group == service.control_group or group.startswith(service.control_group + "/"):
            return True
    return False


def check_unmanaged_processes(service: Service, proc: Path) -> None:
    for item in proc.iterdir():
        if not item.name.isdigit():
            continue
        try:
            name = (item / "comm").read_text().strip()
        except OSError:
            continue
        if name == "sing-box" and not process_belongs(int(item.name), service, proc):
            raise InstallError(
                f"发现未由 {SERVICE} 管理的 sing-box（PID {item.name}），请先手动迁移或停止。"
            )


def check_port(
    runner: Runner,
    port: int,
    service: Service,
    proc: Path,
    *,
    required: bool = False,
    protocol: str = "udp",
) -> bool:
    flag = "-lunp" if protocol == "udp" else "-ltnp"
    result = runner.run(["ss", "-H", flag, f"sport = :{port}"])
    lines = result.stdout.strip().splitlines()
    if not lines:
        return not required
    for line in lines:
        pids = [int(pid) for pid in re.findall(r"pid=(\d+)", line)]
        if not pids or any(not process_belongs(pid, service, proc) for pid in pids):
            raise InstallError(
                f"{protocol.upper()} {port} 被当前 sing-box 服务以外的进程占用，原配置未覆盖。"
            )
    return True


UDP_INBOUNDS = ("hysteria2", "hysteria", "tuic")
TCP_INBOUNDS = ("vless", "vmess", "trojan", "anytls", "shadowtls")


def inbound_ports(config: dict) -> list[tuple[int, str]]:
    """Ports sing-box must listen on once restarted, for inbound types whose transport is known."""
    ports = []
    for inbound in config.get("inbounds", []):
        port, kind = inbound.get("listen_port"), inbound.get("type")
        if isinstance(port, bool) or not isinstance(port, int) or not 1 <= port <= 65535:
            continue
        transport = inbound.get("transport")
        quic = isinstance(transport, dict) and transport.get("type") == "quic"
        if kind in UDP_INBOUNDS or (kind in TCP_INBOUNDS and quic):
            ports.append((port, "udp"))
        elif kind in TCP_INBOUNDS:
            ports.append((port, "tcp"))
    return list(dict.fromkeys(ports))


def port_label(inbound: dict) -> str:
    ports = inbound_ports({"inbounds": [inbound]})
    if ports:
        return f"{ports[0][1].upper()} {ports[0][0]}"
    port = inbound.get("listen_port")
    return f"端口 {port}" if isinstance(port, int) and not isinstance(port, bool) else ""


@dataclass
class Change:
    path: Path
    source: Path | None
    mode: int = 0o600
    uid: int = 0
    gid: int = 0


@dataclass
class Whitelist:
    networks: list  # sources allowed to reach the HY2 port; empty means no whitelist
    existed: bool  # this script's whitelist files were already on the host
    nft: str = ""  # set whenever the kernel table may need loading or removing


@dataclass
class Deployment:
    """Everything one deployment writes, checked and applied as one transaction."""

    config: dict
    address: str
    files: list[Change] = field(default_factory=list)  # key and certificate files
    removals: list[Path] = field(default_factory=list)
    whitelist: Whitelist | None = None  # None leaves the whitelist files and table alone
    whitelist_tag: str | None = None  # the HY2 inbound the whitelist protects
    udp_buffer: dict = field(default_factory=dict)
    bbr: bool = False
    watched: list[Path] = field(default_factory=list)  # backed up for reference only


def atomic_copy(source: Path, target: Path, mode: int, uid: int, gid: int) -> None:
    descriptor, name = tempfile.mkstemp(prefix=".auto-proxy-", dir=target.parent)
    temp = Path(name)
    try:
        with os.fdopen(descriptor, "wb") as stream, source.open("rb") as incoming:
            shutil.copyfileobj(incoming, stream)
            stream.flush()
            os.fsync(stream.fileno())
        os.chown(temp, uid, gid)
        os.chmod(temp, mode)
        os.replace(temp, target)
        descriptor = os.open(target.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
    finally:
        temp.unlink(missing_ok=True)


class Transaction:
    def __init__(self, backup_root: Path, service: Service):
        self.service = service
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        self.backup = backup_root / f"{stamp}-{secrets.token_hex(4)}"
        self.records: dict[Path, dict] = {}
        self.applied: list[Change] = []
        self.created_dirs: list[Path] = []
        self.status = "prepared"
        self.extra: dict = {}

    def manifest(self) -> None:
        content = {
            "status": self.status,
            "service": {
                "existed": self.service.exists,
                "active": self.service.active,
                "enabled": self.service.enabled,
            },
            "files": list(self.records.values()),
            "created_directories": [str(path) for path in self.created_dirs],
            **self.extra,
        }
        path = self.backup / "manifest.json"
        path.write_bytes(json_bytes(content))
        path.chmod(0o600)

    def prepare(self, changes: list[Change], watched: list[Path]) -> None:
        self.backup.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.backup.parent.chmod(0o700)
        self.backup.mkdir(mode=0o700)
        for index, path in enumerate(dict.fromkeys([change.path for change in changes] + watched)):
            path = path.resolve()
            if path in self.records:
                continue
            record = {"path": str(path), "existed": path.exists()}
            if path.exists():
                info = path.stat()
                if not stat.S_ISREG(info.st_mode):
                    raise InstallError(f"目标不是普通文件：{path}")
                snapshot = f"{index:03d}.bak"
                shutil.copy2(path, self.backup / snapshot)
                (self.backup / snapshot).chmod(0o600)
                record.update(
                    snapshot=snapshot,
                    mode=stat.S_IMODE(info.st_mode),
                    uid=info.st_uid,
                    gid=info.st_gid,
                )
            self.records[path] = record
        self.manifest()

    def ensure_parent(self, path: Path) -> None:
        missing = []
        parent = path.parent
        while not parent.exists():
            missing.append(parent)
            parent = parent.parent
        for directory in reversed(missing):
            directory.mkdir(mode=0o755)
            directory.chmod(0o755)
            self.created_dirs.append(directory)

    def apply(self, changes: list[Change]) -> None:
        self.status = "applying"
        self.manifest()
        for change in changes:
            self.applied.append(change)
            self.ensure_parent(change.path)
            self.manifest()
            if change.source is None:
                change.path.unlink(missing_ok=True)
            else:
                atomic_copy(change.source, change.path, change.mode, change.uid, change.gid)

    def restore(self) -> list[str]:
        errors = []
        for change in reversed(self.applied):
            record = self.records[change.path]
            try:
                if record["existed"]:
                    atomic_copy(
                        self.backup / record["snapshot"],
                        change.path,
                        record["mode"],
                        record["uid"],
                        record["gid"],
                    )
                else:
                    change.path.unlink(missing_ok=True)
            except OSError as error:
                errors.append(f"恢复 {change.path} 失败：{error}")
        for directory in reversed(self.created_dirs):
            try:
                directory.rmdir()
            except OSError:
                pass  # Keep directories if the service created runtime files there.
        return errors


RELEASE_API = "https://api.github.com/repos/SagerNet/sing-box/releases/tags/"
RELEASE_DOWNLOAD = "https://github.com/SagerNet/sing-box/releases/download/"


def fetch(runner: Runner, url: str, destination: Path, *, metadata: bool = False) -> None:
    args = [
        "curl",
        "--fail",
        "--silent",
        "--show-error",
        "--location",
        "--proto",
        "=https",
        "--proto-redir",
        "=https",
        "--connect-timeout",
        "10",
        "--max-time",
        "180",
        "--retry",
        "3",
        "--retry-delay",
        "2",
        "--retry-all-errors",
        "--user-agent",
        "auto-proxy-installer",
        "--output",
        str(destination),
    ]
    if metadata:
        args.extend(["--header", "Accept: application/vnd.github+json"])
    runner.run(args + [url], timeout=780)


def binary_version(binary: Path, runner: Runner) -> str | None:
    if not binary.is_file() or not os.access(binary, os.X_OK):
        return None
    try:
        result = runner.run([str(binary), "version"], check=False, timeout=10)
    except InstallError:
        return None
    match = re.search(r"^sing-box version (\S+)", result.stdout, re.MULTILINE)
    return match[1] if result.returncode == 0 and match else None


def prepare_binary(runner: Runner, service: Service, architecture: str, stage: Path) -> Path:
    candidates = [service.binary]
    found = shutil.which("sing-box")
    if found:
        candidates.append(Path(found))
    for candidate in dict.fromkeys(candidates):
        if binary_version(candidate, runner) == SING_BOX_VERSION:
            if not service.exists or candidate != service.binary:
                say(f"复用已有 sing-box {SING_BOX_VERSION}：{candidate}")
            return candidate.resolve()
    say(f"下载并校验 sing-box {SING_BOX_VERSION} / {architecture}…")
    metadata = stage / "release.json"
    fetch(runner, RELEASE_API + "v" + SING_BOX_VERSION, metadata, metadata=True)
    try:
        release = json.loads(metadata.read_text())
        filename = f"sing-box-{SING_BOX_VERSION}-linux-{architecture}.tar.gz"
        matches = [asset for asset in release["assets"] if asset["name"] == filename]
        if release["tag_name"] != "v" + SING_BOX_VERSION or len(matches) != 1:
            raise ValueError("release/asset mismatch")
        digest = matches[0].get("digest", "")
        if not re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digest or ""):
            raise ValueError("missing SHA-256 digest")
    except (ValueError, KeyError, TypeError) as error:
        raise InstallError("官方发布信息缺少目标安装包或 SHA-256，已停止安装。") from error
    archive = stage / filename
    fetch(runner, f"{RELEASE_DOWNLOAD}v{SING_BOX_VERSION}/{filename}", archive)
    checksum = hashlib.sha256()
    with archive.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(block)
    if checksum.hexdigest() != digest.split(":", 1)[1].lower():
        raise InstallError("下载包 SHA-256 校验失败，原安装未修改。")
    binary = stage / "sing-box"
    try:
        with tarfile.open(archive, "r:gz") as package:
            members = [member for member in package if Path(member.name).name == "sing-box"]
            if (
                len(members) != 1
                or not members[0].isfile()
                or not 0 < members[0].size <= 300_000_000
            ):
                raise ValueError("invalid binary member")
            # Copy only the binary; archive paths and links are never extracted.
            incoming = package.extractfile(members[0])
            if incoming is None:
                raise ValueError("binary missing")
            with incoming, binary.open("wb") as output:
                shutil.copyfileobj(incoming, output)
    except (tarfile.TarError, ValueError) as error:
        raise InstallError("安装包格式不正确，原安装未修改。") from error
    binary.chmod(0o755)
    if binary_version(binary, runner) != SING_BOX_VERSION:
        raise InstallError("安装包程序版本与目标版本不一致。")
    return binary


def validate_credentials(runner: Runner, certificate: Path, key: Path, sni: str) -> None:
    if not certificate.is_file() or not key.is_file():
        raise InstallError("证书或私钥文件缺失。")
    extension = runner.run(
        [
            "openssl",
            "x509",
            "-in",
            str(certificate),
            "-noout",
            "-ext",
            "subjectAltName",
        ]
    ).stdout
    if not re.search(r"DNS:|IP Address:", extension):
        raise InstallError("证书缺少 SAN 名称，无法用于正常 TLS 名称校验。")
    try:
        ipaddress.ip_address(sni)
        flag = "-verify_ip"
    except ValueError:
        flag = "-verify_hostname"
    runner.run(
        [
            "openssl",
            "verify",
            "-CAfile",
            str(certificate),
            "-partial_chain",
            "-purpose",
            "sslserver",
            flag,
            sni,
            str(certificate),
        ]
    )
    public_cert = runner.run(
        ["openssl", "x509", "-in", str(certificate), "-noout", "-pubkey"]
    ).stdout
    public_key = runner.run(
        [
            "openssl",
            "pkey",
            "-in",
            str(key),
            "-passin",
            "pass:",
            "-pubout",
        ]
    ).stdout
    if public_cert.strip() != public_key.strip():
        raise InstallError("证书和私钥不匹配。")


def generate_credentials(runner: Runner, stage: Path, sni: str) -> tuple[Path, Path]:
    certificate, key = stage / "hy2.crt", stage / "hy2.key"
    try:
        ipaddress.ip_address(sni)
        san = f"IP:{sni}"
    except ValueError:
        san = f"DNS:{sni}"
    runner.run(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-sha256",
            "-nodes",
            "-days",
            "3650",
            "-subj",
            f"/CN={sni}",
            "-addext",
            f"subjectAltName={san}",
            "-keyout",
            str(key),
            "-out",
            str(certificate),
        ]
    )
    certificate.chmod(0o600)
    key.chmod(0o600)
    validate_credentials(runner, certificate, key, sni)
    return certificate, key


def reality_public_key(runner: Runner, private_key, stage: Path) -> str:
    """The public key clients need, derived from the private key sing-box keeps."""
    if not isinstance(private_key, str) or not re.fullmatch(r"[A-Za-z0-9_-]{43}", private_key):
        raise InstallError("REALITY 私钥格式无法识别。")
    source, target = stage / "reality-private.der", stage / "reality-public.der"
    source.write_bytes(X25519_PRIVATE_DER + base64.urlsafe_b64decode(private_key + "="))
    try:
        runner.run(
            ["openssl", "pkey", "-inform", "DER", "-in", source]
            + ["-pubout", "-outform", "DER", "-out", target]
        )
        public = target.read_bytes()
    finally:
        source.unlink(missing_ok=True)
        target.unlink(missing_ok=True)
    if len(public) != len(X25519_PUBLIC_DER) + 32 or not public.startswith(X25519_PUBLIC_DER):
        raise InstallError("无法从 REALITY 私钥推出公钥。")
    return base64.urlsafe_b64encode(public[len(X25519_PUBLIC_DER) :]).rstrip(b"=").decode()


def check_reality_target(runner: Runner, server: str, port: int, name: str) -> None:
    """REALITY hands probes to this site, which must offer TLS 1.3 over X25519 and h2."""
    host = f"[{server}]" if ":" in server else server
    result = runner.run(
        ["openssl", "s_client", "-connect", f"{host}:{port}", "-servername", name]
        + ["-tls1_3", "-groups", "X25519", "-alpn", "h2", "-verify_return_error"]
        + ["-verify_hostname", name, "-CAfile", "/etc/ssl/certs/ca-certificates.crt"],
        check=False,
        timeout=20,
    )
    if result.returncode or not re.search(r"^New, TLSv1\.3,", result.stdout, re.MULTILINE):
        lines = (result.stderr or result.stdout).strip().splitlines()
        raise InstallError(
            f"{name} 无法用 TLS 1.3（X25519）完成握手，或证书无效："
            + (lines[-1][-300:] if lines else "没有输出")
        )
    if not re.search(r"^ALPN protocol: h2$", result.stdout, re.MULTILINE):
        raise InstallError(f"{name} 不支持 h2。")


def credential_path(value: str | None, base: Path) -> Path | None:
    if not value or not isinstance(value, str):
        return None
    path = Path(value)
    return (path if path.is_absolute() else base / path).resolve()


# Config fields naming files that hold keys or certificates, from sing-box's schema. Other
# "_path" fields name executables, caches or rule sets, which no export needs.
CREDENTIAL_PATH_KEYS = frozenset(
    (
        "certificate_path",
        "key_path",
        "client_certificate_path",
        "client_key_path",
        "certificate_authority_path",
        "crl_path",
        "config_path",
        "credential_path",
        "private_key_path",
        "static_key_path",
        "mca_certificate_path",
        "mca_key_path",
        "secret_path",
    )
)


def credential_refs(config) -> list[str]:
    """Every key or certificate file the config names, as written there."""
    found = []

    def walk(node) -> None:
        if isinstance(node, dict):
            for key, item in node.items():
                if key not in CREDENTIAL_PATH_KEYS:
                    walk(item)
                    continue
                for path in item if isinstance(item, list) else [item]:
                    if isinstance(path, str) and path:
                        found.append(path)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    walk(config)
    return list(dict.fromkeys(found))


def rewrite_refs(config: dict, base: Path, mapping: dict) -> dict:
    """A copy whose key and certificate paths point at staged files, to check before deploying."""
    result = copy.deepcopy(config)

    def swap(path):
        target = credential_path(path, base)
        return str(mapping[target]) if target in mapping else path

    def walk(node) -> None:
        if isinstance(node, dict):
            for key, item in node.items():
                if key not in CREDENTIAL_PATH_KEYS:
                    walk(item)
                elif isinstance(item, list):
                    node[key] = [swap(path) for path in item]
                else:
                    node[key] = swap(item)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    walk(result)
    return result


def unit_quote(path: Path | str) -> str:
    return '"' + str(path).replace("\\", "\\\\").replace('"', '\\"') + '"'


def managed_unit(binary: Path, config: Path) -> str:
    return (
        "[Unit]\nDescription=sing-box HY2 upstream\nAfter=network-online.target\n"
        "Wants=network-online.target\n\n[Service]\nType=exec\nUser=root\n"
        f"ExecStart={unit_quote(binary)} run -c {unit_quote(config)}\n"
        "Restart=on-failure\nRestartSec=2\nTimeoutStartSec=30\nTimeoutStopSec=30\n"
        "LimitNOFILE=1048576\n\n[Install]\nWantedBy=multi-user.target\n"
    )


def whitelist_dropin(nft: str, rules: Path) -> str:
    # "+" runs nft as root even if the service drops privileges. When the rules cannot
    # load, sing-box stays down rather than serving everyone.
    return (
        "# Managed by auto_proxy bash.sh: load the HY2 IP whitelist before sing-box starts.\n"
        f"[Service]\nExecStartPre=+{unit_quote(nft)} -f {unit_quote(rules)}\n"
    )


BBR_FILE = "/etc/sysctl.d/99-zz-auto-proxy-bbr.conf"  # sorts after 99-sysctl.conf
BBR_SETTINGS = {"net.core.default_qdisc": "fq", "net.ipv4.tcp_congestion_control": "bbr"}
BBR_CONF = (
    "# Managed by auto_proxy bash.sh: kernel TCP BBR. HY2 runs over UDP and is unaffected.\n"
    "# Delete this file to undo after the next reboot.\n"
    + "".join(f"{key} = {value}\n" for key, value in BBR_SETTINGS.items())
)
# Read by systemd-sysctl at boot. Debian 13 no longer reads /etc/sysctl.conf unless a
# file here links to it, as 99-sysctl.conf still does on Debian 12 and Ubuntu.
SYSCTL_DIRS = (
    "/etc/sysctl.d",
    "/run/sysctl.d",
    "/usr/local/lib/sysctl.d",
    "/usr/lib/sysctl.d",
    "/lib/sysctl.d",
)
VENDOR_SYSCTL_DIRS = ("/usr/lib/sysctl.d", "/lib/sysctl.d")
UDP_BUFFER_FILE = "/etc/sysctl.d/99-zz-auto-proxy-udp-buffer.conf"
# quic-go asks for about 7 MiB socket buffers; the kernel default caps them at 208 KiB.
UDP_BUFFER_SIZE = 7500000
UDP_BUFFER_KEYS = ("net.core.rmem_max", "net.core.wmem_max")
UDP_BUFFER_HEADER = (
    "# Managed by auto_proxy bash.sh: room for the HY2 (QUIC) UDP socket buffers.\n"
    "# Delete this file to undo after the next reboot.\n"
)


def proc_sys(layout: Layout, key: str) -> Path:
    return layout.at("/proc/sys/" + key.replace(".", "/"))


def as_int(value: str | None) -> int:
    try:
        return int(value or 0)
    except ValueError:
        return 0


def boot_sysctl(
    layout: Layout, skip: Path | None = None, keys=tuple(BBR_SETTINGS)
) -> dict[str, tuple[str, Path]]:
    """The value systemd-sysctl applies at boot for each key, and the file setting it."""
    files: dict[str, Path] = {}
    for directory in SYSCTL_DIRS:
        folder = layout.at(directory)
        if folder.is_dir():
            for path in folder.glob("*.conf"):
                files.setdefault(path.name, path)  # /etc overrides /run, which overrides /usr
    found = {}
    for name in sorted(files):  # the latest name wins, whichever directory it is in
        if files[name] == skip:
            continue
        try:
            lines = files[name].read_text(errors="replace").splitlines()
        except OSError:
            continue
        for line in lines:
            line = line.strip()
            if not line or line.startswith(("#", ";")) or "=" not in line:
                continue
            pattern, value = (part.strip() for part in line.split("=", 1))
            pattern = pattern.lstrip("-").replace("/", ".")
            for key in keys:
                if fnmatch.fnmatchcase(key, pattern):
                    found[key] = (value, files[name])
    return found


def detect_container(runner: Runner) -> str:
    try:
        result = runner.run(["systemd-detect-virt", "--container"], check=False)
    except InstallError:
        return ""
    name = result.stdout.strip()
    return name if result.returncode == 0 and name != "none" else ""


def bbr_supported(runner: Runner, available: list[str]) -> bool:
    if "bbr" in available:
        return True
    try:
        return runner.run(["modprobe", "-n", "-q", "tcp_bbr"], check=False).returncode == 0
    except InstallError:
        return False


# An export: the whole sing-box config, the key and certificate files it names, and the
# host settings around it, in one JSON file that the menu's import deploys again.
PROFILE_FORMAT = "auto-proxy"
PROFILE_VERSION = 1
PROFILE_FIELDS = (
    "format",
    "version",
    "exported_at",
    "sing_box_version",
    "address",
    "whitelist",
    "tuning",
    "reality_public_keys",
    "config",
    "files",
)


@dataclass
class Profile:
    """A checked export."""

    config: dict
    files: dict  # path as written in the config -> content
    address: str = ""
    whitelist: tuple | None = None  # (HY2 inbound tag, allowed networks)
    bbr: bool = False
    udp_buffer: bool = False
    public_keys: dict = field(default_factory=dict)
    sing_box_version: str = ""

    def same_setup(self, current: Profile) -> bool:
        """Whether deploying this changes nothing on a host that exports `current`.

        Tuning set to false leaves the host as it is, so only a missing true counts.
        """
        return (
            (self.config, self.files, self.address, self.whitelist)
            == (current.config, current.files, current.address, current.whitelist)
            and (current.bbr or not self.bbr)
            and (current.udp_buffer or not self.udp_buffer)
        )


def encode_file(data: bytes):
    """Text as an array of lines, like sing-box's inline certificates; anything else base64."""
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        text = ""
    if not text or "\x00" in text:
        return {"base64": base64.b64encode(data).decode()}
    return (text[:-1] if text.endswith("\n") else text).split("\n")


def decode_file(name: str, value) -> bytes:
    if isinstance(value, list) and all(isinstance(line, str) for line in value):
        return ("\n".join(value) + "\n").encode()
    if isinstance(value, dict) and set(value) == {"base64"} and isinstance(value["base64"], str):
        try:
            return base64.b64decode(value["base64"], validate=True)
        except ValueError as error:
            raise InstallError(f"files 里 {name} 的 base64 无效。") from error
    raise InstallError(f'files 里 {name} 要写成字符串数组（每行一项）或 {{"base64": "..."}}。')


def check_profile(value) -> Profile:
    if not isinstance(value, dict) or value.get("format") != PROFILE_FORMAT:
        raise InstallError(f'不是 auto-proxy 配置文件：format 必须是 "{PROFILE_FORMAT}"。')
    version = value.get("version")
    if isinstance(version, bool) or version != PROFILE_VERSION:
        raise InstallError(f"不支持配置文件版本 {version!r}，这个版本的 bash.sh 只认 {PROFILE_VERSION}。")
    unknown = [key for key in value if key not in PROFILE_FIELDS]
    if unknown:
        raise InstallError("配置文件有无法识别的字段：" + "、".join(unknown))
    for key in ("exported_at", "sing_box_version", "address"):
        if not isinstance(value.get(key) or "", str):
            raise InstallError(f"{key} 必须是字符串。")
    if "config" not in value:
        raise InstallError("配置文件缺少 config。")
    try:
        config = check_config(copy.deepcopy(value["config"]))
    except InstallError as error:
        raise InstallError(f"config 无效：{error}") from error
    if not isinstance(value.get("files", {}), dict):
        raise InstallError("files 必须是对象：文件路径 → 内容。")
    files = {}
    for name, content in value.get("files", {}).items():
        if not name:
            raise InstallError("files 里有空的文件路径。")
        files[name] = decode_file(name, content)
    address = value.get("address") or ""
    if address:
        try:
            address = validate_name(address)
        except InstallError as error:
            raise InstallError(f"address 无效：{error}") from error
    whitelist = value.get("whitelist")
    if whitelist is not None:
        if (
            not isinstance(whitelist, dict)
            or set(whitelist) != {"inbound", "allow"}
            or not isinstance(whitelist["inbound"], str)
            or not whitelist["inbound"]
            or not isinstance(whitelist["allow"], list)
            or any(not isinstance(item, str) for item in whitelist["allow"])
        ):
            raise InstallError(
                'whitelist 要写成 null 或 {"inbound": "HY2 入站 tag", "allow": ["IP 或网段"]}。'
            )
        try:
            networks = parse_networks(" ".join(whitelist["allow"]))
        except InstallError as error:
            raise InstallError(f"whitelist.allow 无效：{error}") from error
        whitelist = (whitelist["inbound"], networks)
    tuning = value.get("tuning", {})
    if not isinstance(tuning, dict) or any(
        key not in ("bbr", "udp_buffer") or not isinstance(item, bool)
        for key, item in tuning.items()
    ):
        raise InstallError('tuning 只能有 "bbr" 和 "udp_buffer"，值是 true 或 false。')
    keys = value.get("reality_public_keys", {})
    if not isinstance(keys, dict) or any(not isinstance(item, str) for item in keys.values()):
        raise InstallError("reality_public_keys 必须是对象：入站 tag → 公钥。")
    return Profile(
        config=config,
        files=files,
        address=address,
        whitelist=whitelist,
        bbr=tuning.get("bbr", False),
        udp_buffer=tuning.get("udp_buffer", False),
        public_keys=dict(keys),
        sing_box_version=value.get("sing_box_version") or "",
    )


def profile_text(profile: dict) -> str:
    return json.dumps(profile, ensure_ascii=False, indent=4) + "\n"


# Changing these does not change what gets deployed: they are notes or derived values.
DIFF_SKIP = ("exported_at", "sing_box_version", "tuning", "reality_public_keys")


def masked(value):
    if isinstance(value, dict):
        return {key: "***" if key == "private_key" else masked(item) for key, item in value.items()}
    if isinstance(value, list):
        return [masked(item) for item in value]
    return value


def brief(value) -> str:
    text = json.dumps(masked(value), ensure_ascii=False)
    return text if len(text) <= 80 else text[:79] + "…"


def describe_changes(old, new, path: str = "") -> list[str]:
    """One line per changed value, by JSON path; private keys and file contents stay hidden."""
    if path == "files" and isinstance(old, dict) and isinstance(new, dict):
        lines = []
        for name in dict.fromkeys([*old, *new]):
            if name not in new:
                lines.append(f"files.{name}：删除")
            elif name not in old:
                lines.append(f"files.{name}：新增")
            elif old[name] != new[name]:
                lines.append(f"files.{name}：内容变化")
        return lines
    if isinstance(old, dict) and isinstance(new, dict):
        lines = []
        for key in dict.fromkeys([*old, *new]):
            if not path and key in DIFF_SKIP:
                continue
            child = f"{path}.{key}" if path else key
            if key not in new:
                lines.append(f"{child}：删除 {brief(old[key])}")
            elif key not in old:
                lines.append(f"{child}：新增 {brief(new[key])}")
            else:
                lines.extend(describe_changes(old[key], new[key], child))
        return lines
    if isinstance(old, list) and isinstance(new, list):
        lines = []
        for index in range(max(len(old), len(new))):
            child = f"{path}[{index}]"
            if index >= len(new):
                lines.append(f"{child}：删除 {brief(old[index])}")
            elif index >= len(old):
                lines.append(f"{child}：新增 {brief(new[index])}")
            else:
                lines.extend(describe_changes(old[index], new[index], child))
        return lines
    if type(old) is type(new) and old == new:
        return []
    if path.rsplit(".", 1)[-1] == "private_key":
        return [f"{path}：已更换"]
    return [f"{path}：{brief(old)} → {brief(new)}"]


KIND_NAMES = {"hysteria2": "HY2"}


def describe_plan(plan: Deployment, profile: Profile) -> list[str]:
    """An overview of what an import or edit deploys."""
    lines = [f"地址：{plan.address}"]
    for index, inbound in enumerate(plan.config.get("inbounds", [])):
        kind = inbound.get("type")
        parts = ["VLESS+REALITY" if is_reality(inbound) else KIND_NAMES.get(kind, str(kind))]
        if port_label(inbound):
            parts.append(port_label(inbound))
        users = [
            str(user.get("name") or "未命名")
            for user in inbound.get("users") or []
            if isinstance(user, dict)
        ]
        if users:
            parts.append("用户 " + "、".join(users))
        lines.append(f"入站 {inbound_label(inbound, index)}：" + "，".join(parts))
    outbounds = []
    for outbound in plan.config.get("outbounds") or []:
        if isinstance(outbound, dict):
            text = f"{outbound.get('tag', '未命名')}（{outbound.get('type', '?')}"
            if outbound.get("server"):
                text += f" → {outbound['server']}:{outbound.get('server_port', '')}"
            outbounds.append(text + "）")
    if outbounds:
        lines.append("出站：" + "、".join(outbounds))
    if plan.whitelist is None:
        lines.append("HY2 白名单：不改动")
    elif plan.whitelist.networks:
        allowed = format_networks(plan.whitelist.networks)
        lines.append(f"HY2 白名单：{plan.whitelist_tag} 只放行 {allowed}")
    else:
        lines.append("HY2 白名单：不启用" + ("，删除现有白名单" if plan.whitelist.existed else ""))
    if profile.files:
        names = "、".join(profile.files)
        lines.append(f"密钥和证书文件：{names}（需要写入 {len(plan.files)} 个）")
    lines.append(
        "TCP BBR："
        + ("开启" if plan.bbr else "不改动")
        + "；UDP 缓冲区："
        + ("调大" if plan.udp_buffer else "不改动")
    )
    return lines


def find_editor() -> list[str]:
    """sudo drops $EDITOR, so Debian's "editor" alternative is the usual pick."""
    candidates = [os.environ.get("VISUAL"), os.environ.get("EDITOR"), "editor", "nano", "vim", "vi"]
    for candidate in candidates:
        try:
            command = shlex.split(candidate or "")
        except ValueError:
            continue
        if command and shutil.which(command[0]):
            return command
    raise InstallError("找不到编辑器，请先安装 nano（apt-get install nano）。")


def sudo_owner() -> tuple[int, int] | None:
    try:
        uid, gid = int(os.environ["SUDO_UID"]), int(os.environ["SUDO_GID"])
    except (KeyError, ValueError):
        return None
    return (uid, gid) if uid else None


def write_export(path: Path, text: str, *, force: bool) -> Path:
    """A 0600 file owned by whoever ran sudo, so they can copy it off the host."""
    if path.is_dir():
        raise InstallError(f"{path} 是目录，请给出文件名。")
    if (path.exists() or path.is_symlink()) and not force:
        raise InstallError(f"{path} 已存在，没有覆盖。")
    try:
        descriptor, name = tempfile.mkstemp(prefix=".auto-proxy-export-", dir=path.parent)
    except OSError as error:
        raise InstallError(f"无法写入 {path.parent}：{error}") from error
    temp = Path(name)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(text.encode())
            stream.flush()
            os.fsync(stream.fileno())
        owner = sudo_owner()
        if owner:
            os.chown(temp, *owner)
        os.chmod(temp, 0o600)
        os.replace(temp, path)  # replaces a symlink itself instead of writing through it
    finally:
        temp.unlink(missing_ok=True)
    return path.absolute()


class Installer:
    def __init__(
        self,
        runner: Runner | None = None,
        prompt: Prompt | None = None,
        layout: Layout | None = None,
        signals: SignalGuard | None = None,
    ):
        self.runner = runner or Runner()
        self.prompt = prompt or Prompt()
        self.layout = layout or Layout()
        self.signals = signals or SignalGuard()

    def command_check(self, binary: Path, config: Path, service: Service) -> None:
        self.runner.run(
            [
                str(binary),
                "check",
                "-c",
                str(config),
                "-D",
                str(service.base_dir),
                "--disable-color",
            ],
            cwd=service.cwd,
        )

    def detect_address(self) -> str:
        try:
            result = self.runner.run(
                [
                    "curl",
                    "-4",
                    "--fail",
                    "--silent",
                    "--show-error",
                    "--proto",
                    "=https",
                    "--connect-timeout",
                    "3",
                    "--max-time",
                    "8",
                    "https://api.ipify.org",
                ],
                timeout=10,
            )
            return str(ipaddress.IPv4Address(result.stdout.strip()))
        except (InstallError, ValueError):
            self.signals.checkpoint()  # Ctrl-C during the probe still stops
            return ""

    def address(self, default: str | None) -> str:
        if not default:
            default = self.detect_address()
            if not default:
                say("无法自动探测公网 IPv4，请手动输入中转机使用的地址。")
        while True:
            # Only a bad answer asks again; Ctrl-C or a closed terminal must still stop.
            answer = self.prompt.ask("确认上游公网 IP 或域名", default or "")
            try:
                return validate_name(answer)
            except InstallError as error:
                say(error)

    def saved_address(self) -> str:
        """The address the last deployment wrote into relay-info.md."""
        try:
            text = self.layout.report.read_text()
        except (OSError, ValueError):
            return ""
        match = re.search(r"^- 地址：`([^`\n]+)`", text, re.MULTILINE)
        try:
            return validate_name(match[1]) if match else ""
        except InstallError:
            return ""

    def credentials(
        self,
        inbound: dict,
        service: Service,
        stage: Path,
        sni: str,
    ) -> tuple[dict, Path, Path, bool, list[Path]]:
        users = inbound.get("users", [])
        if not isinstance(users, list) or any(not isinstance(user, dict) for user in users):
            raise InstallError("旧 HY2 users 格式无法识别，原配置未修改。")
        if not users:
            users = [{"name": "HK-Relay"}]
            inbound["users"] = users
        choice = self.prompt.choose(
            "请选择需要复用或更新密码的 HY2 用户：",
            [str(user.get("name") or f"用户 {index + 1}") for index, user in enumerate(users)],
        )
        user = users[choice]
        tls = inbound.setdefault("tls", {})
        certificate = credential_path(tls.get("certificate_path"), service.base_dir)
        key = credential_path(tls.get("key_path"), service.base_dir)
        watched = [path for path in (certificate, key) if path is not None]
        valid = False
        if user.get("password") and isinstance(user["password"], str) and certificate and key:
            try:
                if any(ord(char) < 32 or ord(char) == 127 for char in user["password"]):
                    raise InstallError("旧密码包含控制字符，无法安全导出。")
                validate_credentials(self.runner, certificate, key, sni)
                valid = True
            except InstallError as error:
                say(f"旧凭据无法复用：{error}")
        elif certificate or key or user.get("password"):
            say("旧 HY2 密码、证书或私钥不完整，不能整套复用。")
        if valid and self.prompt.confirm("复用已有 HY2 密码和证书？"):
            tls.update(
                enabled=True, server_name=sni, certificate_path=str(certificate), key_path=str(key)
            )
            return user, certificate, key, True, watched
        if watched or user.get("password"):
            if len(users) > 1:
                say("更换此入站证书会影响该入站的所有用户；其他用户的密码会保留。")
            if not self.prompt.confirm("生成新密码和自签名证书？中转机需要同步更新。"):
                raise InstallError("已取消凭据更新。")
        certificate, key = generate_credentials(self.runner, stage, sni)
        user["password"] = secrets.token_hex(32)
        for tls_field in ("certificate", "key", "acme", "certificate_provider"):
            tls.pop(tls_field, None)
        tls.update(enabled=True, server_name=sni)
        return user, certificate, key, False, watched

    def ask_port(self, message: str, default, protocol: str, service: Service) -> int:
        while True:
            answer = self.prompt.ask(message, str(default))
            try:
                port = validate_port(answer)
                check_port(self.runner, port, service, self.layout.at("/proc"), protocol=protocol)
                return port
            except InstallError as error:
                self.signals.checkpoint()  # an interrupted ss stops, a taken port asks again
                say(error)

    def reality_target(self, inbound: dict, default: str | None) -> None:
        """Pick the site REALITY borrows its handshake from, checked from this host."""
        tls = inbound["tls"]
        reality = tls["reality"]
        handshake = reality.get("handshake")
        handshake = handshake if isinstance(handshake, dict) else {}
        current = tls.get("server_name")
        while True:
            answer = self.prompt.ask(
                "REALITY 伪装站点（需支持 TLS 1.3 和 h2）", default or current or REALITY_TARGET
            )
            try:
                name = validate_site(answer)
            except InstallError as error:
                say(error)
                continue
            server, port = name, 443
            if name == current and handshake.get("server"):
                # Keep a custom handshake, such as a local web server answering for this name.
                server = str(handshake["server"])
                port = validate_port(handshake.get("server_port", 443))
            say(f"从本机检查伪装站点 {name}…")
            try:
                check_reality_target(self.runner, server, port, name)
                break
            except InstallError as error:
                self.signals.checkpoint()
                say(error)
                if not self.prompt.confirm("换一个伪装站点？选 n 放弃", True):
                    raise InstallError("已放弃，原配置未修改。") from error
        handshake.update(server=server, server_port=port)
        tls.update(enabled=True, server_name=name)
        reality.update(enabled=True, handshake=handshake)

    def reality_credentials(self, inbound: dict, stage: Path) -> tuple[dict, str]:
        """Keep the UUID and keys direct clients already use, or make new ones."""
        users = inbound.get("users", [])
        if not isinstance(users, list) or any(not isinstance(user, dict) for user in users):
            raise InstallError("旧 VLESS users 格式无法识别，原配置未修改。")
        if not users:
            users = [{"name": VLESS_USER, "flow": VLESS_FLOW}]
            inbound["users"] = users
        choice = self.prompt.choose(
            "请选择需要复用或更新 UUID 的 VLESS 用户：",
            [str(user.get("name") or f"用户 {index + 1}") for index, user in enumerate(users)],
        )
        user = users[choice]
        reality = inbound["tls"]["reality"]
        short_ids = reality.get("short_id")
        old = bool(user.get("uuid") or reality.get("private_key") or short_ids)
        public_key = ""
        if old:
            try:
                if not isinstance(user.get("uuid"), str) or not re.fullmatch(
                    r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", user["uuid"]
                ):
                    raise InstallError("UUID 格式无法识别。")
                if (
                    not isinstance(short_ids, list)
                    or not short_ids
                    or any(
                        not isinstance(item, str)
                        or not re.fullmatch(r"(?:[0-9a-fA-F]{2}){0,8}", item)
                        for item in short_ids
                    )
                ):
                    raise InstallError("short_id 格式无法识别。")
                public_key = reality_public_key(self.runner, reality.get("private_key"), stage)
            except InstallError as error:
                self.signals.checkpoint()
                say(f"旧 VLESS 凭据无法复用：{error}")
        if public_key and self.prompt.confirm("复用已有 VLESS UUID 和 REALITY 密钥？"):
            return user, public_key
        if old:
            if len(users) > 1:
                say("更换 REALITY 密钥会影响该入站的所有用户；其他用户的 UUID 会保留。")
            if not self.prompt.confirm("生成新的 UUID 和 REALITY 密钥？直连客户端需要同步更新。"):
                raise InstallError("已取消凭据更新。")
        user.update(uuid=str(uuid.uuid4()), flow=VLESS_FLOW)
        reality.update(
            private_key=base64.urlsafe_b64encode(secrets.token_bytes(32)).rstrip(b"=").decode(),
            short_id=[secrets.token_hex(8)],
        )
        return user, reality_public_key(self.runner, reality["private_key"], stage)

    def reality_keys(self, config: dict) -> dict[str, str]:
        """The public key of every REALITY inbound, by tag."""
        keys = {}
        with tempfile.TemporaryDirectory(prefix="auto-proxy-") as directory:
            for index, inbound in enumerate(config.get("inbounds", [])):
                if not is_reality(inbound):
                    continue
                label = inbound_label(inbound, index)
                private_key = inbound["tls"]["reality"].get("private_key")
                try:
                    keys[label] = reality_public_key(self.runner, private_key, Path(directory))
                except InstallError as error:
                    raise InstallError(f"入站 {label}：{error}") from error
        return keys

    def runtime_service(self, service: Service) -> Service:
        result = self.runner.run(
            [
                "systemctl",
                "show",
                SERVICE,
                "--property=ActiveState,MainPID,ControlGroup",
            ]
        )
        values = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
        return replace(
            service,
            active=values.get("ActiveState") == "active",
            main_pid=int(values.get("MainPID") or 0),
            control_group=values.get("ControlGroup", ""),
        )

    def wait_ready(self, service: Service, ports: list[tuple[int, str]]) -> None:
        proc = self.layout.at("/proc")
        stable = 0
        for _ in range(20):
            current = self.runtime_service(service)
            listening = current.active and all(
                check_port(self.runner, port, current, proc, required=True, protocol=protocol)
                for port, protocol in ports
            )
            stable = stable + 1 if listening else 0
            if stable == 3:
                names = "、".join(f"{protocol.upper()} {port}" for port, protocol in ports)
                say(
                    "本机检查通过：配置有效，服务运行中"
                    + (f"，{names} 由该服务监听。" if names else "。")
                )
                return
            time.sleep(0.5)
        raise InstallError("服务未能持续运行并监听目标端口。")

    def rollback(
        self,
        transaction: Transaction,
        service: Service,
        whitelist: Whitelist,
        touched_service: bool,
        enabling_attempted: bool,
    ) -> list[str]:
        errors = []

        def attempt(args: list[str]) -> None:
            try:
                self.runner.run(["systemctl", *args])
            except InstallError as error:
                errors.append(str(error))

        if touched_service:
            attempt(["stop", SERVICE])
        if enabling_attempted and service.enabled != "enabled":
            attempt(["disable", SERVICE])
        errors.extend(transaction.restore())
        if touched_service and whitelist.nft:
            errors.extend(self.restore_whitelist(whitelist.nft))
        if touched_service:
            attempt(["daemon-reload"])
            if enabling_attempted:
                if service.enabled == "enabled":
                    attempt(["enable", SERVICE])
                elif service.enabled == "enabled-runtime":
                    attempt(["enable", "--runtime", SERVICE])
            if service.active:
                attempt(["restart", SERVICE])
                try:
                    if not self.runtime_service(service).active:
                        errors.append("原服务恢复后未处于运行状态。")
                except InstallError as error:
                    errors.append(str(error))
        transaction.status = "rollback-incomplete" if errors else "rolled-back"
        try:
            transaction.manifest()
        except OSError as error:
            errors.append(f"回滚状态记录失败：{error}")
        return errors

    def ensure_nft(self) -> str:
        nft = shutil.which("nft")
        if not nft:
            say("安装 nftables…")
            apt = [
                "apt-get",
                "-y",
                "--no-install-recommends",
                "-o",
                "DPkg::Lock::Timeout=60",
                "-o",
                "Dpkg::Options::=--force-confdef",
                "-o",
                "Dpkg::Options::=--force-confold",
            ]
            try:
                self.runner.run([*apt, "install", "nftables"], timeout=600)
            except InstallError:
                self.runner.run([*apt, "update"], timeout=600)
                self.runner.run([*apt, "install", "nftables"], timeout=600)
            nft = shutil.which("nft")
            if not nft:
                raise InstallError("装完 nftables 仍找不到 nft。")
        self.runner.run([nft, "list", "tables"])  # containers often lack nf_tables
        return nft

    def plan_whitelist(self, port: int) -> Whitelist:
        """Ask before deploying which sources may reach the HY2 port."""
        rules, dropin = self.layout.whitelist, self.layout.whitelist_dropin
        existed = rules.exists() or dropin.exists()
        current: list = []
        if existed:
            found = read_whitelist(rules)
            if found:
                current = found[1]
                say(f"现有 HY2 白名单（UDP {found[0]}）：{format_networks(current)}")
            else:
                say(f"现有白名单文件 {rules} 无法识别，保留的话按这次输入重写。")

        if not self.prompt.confirm(
            f"HY2 UDP {port} 启用 IP 白名单？只放行中转机，没有云安全组的机器建议开", existed
        ):
            # Removing an old whitelist needs nft too, to drop its kernel table.
            return Whitelist([], existed, (shutil.which("nft") or "") if existed else "")
        # A killed dpkg leaves apt broken until repaired, so Ctrl-C waits for this step.
        # Only signals from this step count; earlier probes may have swallowed one.
        try:
            with self.signals.deferred():
                nft = self.ensure_nft()
        except InstallError as error:
            self.signals.checkpoint()  # interrupted: stop instead of calling nft unusable
            raise InstallError(f"白名单要用的 nftables 用不了，没有改动：{error}") from error
        self.signals.checkpoint()
        while True:
            answer = self.prompt.ask(
                "放行的中转机 IP 或网段，多个用逗号或空格隔开", format_networks(current)
            )
            try:
                networks = parse_networks(answer)
                break
            except InstallError as error:
                say(error)
        say(f"白名单：{format_networks(networks)}")
        return Whitelist(networks, existed, nft)

    def whitelist_changes(
        self, whitelist: Whitelist, port: int | None, stage: Path
    ) -> list[Change]:
        paths = (self.layout.whitelist, self.layout.whitelist_dropin)
        if not whitelist.networks:
            return [Change(path, None) for path in paths if path.exists()]
        rules, dropin = stage / "hy2-whitelist.nft", stage / "whitelist.conf"
        rules.write_text(whitelist_rules(port, whitelist.networks))
        self.runner.run([whitelist.nft, "--check", "-f", str(rules)])
        dropin.write_text(whitelist_dropin(whitelist.nft, paths[0]))
        return [Change(paths[0], rules), Change(paths[1], dropin, 0o644)]

    def sync_whitelist(self, whitelist: Whitelist, port: int | None) -> None:
        """sing-box loaded the new rules before starting: confirm them, or drop a removed table."""
        if not whitelist.nft:
            return
        listing = self.runner.run([whitelist.nft, "list", "table", "inet", NFT_TABLE], check=False)
        if whitelist.networks:
            if listing.returncode or f"udp dport {port} counter" not in listing.stdout:
                raise InstallError("HY2 白名单没有加载到内核。")
        elif listing.returncode == 0:
            self.runner.run([whitelist.nft, "delete", "table", "inet", NFT_TABLE])

    def restore_whitelist(self, nft: str) -> list[str]:
        """Bring the kernel table back in line with the restored whitelist file."""
        table = [nft, "list", "table", "inet", NFT_TABLE]
        try:
            if self.layout.whitelist.exists():
                self.runner.run([nft, "-f", str(self.layout.whitelist)])
            elif self.runner.run(table, check=False).returncode == 0:
                self.runner.run([nft, "delete", "table", "inet", NFT_TABLE])
        except InstallError as error:
            return [f"恢复 HY2 白名单失败：{error}"]
        return []

    def current_whitelist(self, config: dict, warn=say) -> dict | None:
        """The deployed whitelist as a profile entry, tied to the HY2 inbound it protects."""
        rules, dropin = self.layout.whitelist, self.layout.whitelist_dropin
        if not rules.exists() and not dropin.exists():
            return None
        found = read_whitelist(rules)
        if not found:
            warn(f"注意：白名单文件 {rules} 无法识别，没有导出。")
            return None
        port, networks = found
        for inbound in config.get("inbounds", []):
            if (
                inbound.get("type") == "hysteria2"
                and inbound.get("listen_port") == port
                and inbound.get("tag")
            ):
                return {"inbound": inbound["tag"], "allow": network_list(networks)}
        warn(f"注意：白名单管的是 UDP {port}，配置里没有带 tag 的 HY2 入站用这个端口，没有导出。")
        return None

    def bbr_enabled(self) -> bool:
        try:
            current = {key: proc_sys(self.layout, key).read_text().strip() for key in BBR_SETTINGS}
        except OSError:
            return False
        boot = {key: value for key, (value, _) in boot_sysctl(self.layout).items()}
        return current == BBR_SETTINGS and boot == BBR_SETTINGS

    def bbr_check(self) -> tuple[bool, str, list[str]]:
        """Whether system BBR can be turned on: (possible, why not, settings it overrides)."""
        if self.bbr_enabled():
            return False, "系统 TCP BBR 已开启，保持不变。", []
        try:
            for key in BBR_SETTINGS:
                proc_sys(self.layout, key).read_text()
            available = proc_sys(self.layout, "net.ipv4.tcp_available_congestion_control")
            choices = available.read_text().split()
        except OSError:
            return False, "读取不到内核网络参数，跳过系统 BBR。", []
        container = detect_container(self.runner)
        if container:
            return False, f"容器环境（{container}）的内核参数归宿主机管，跳过系统 BBR。", []
        if not bbr_supported(self.runner, choices):
            return False, "当前内核没有 BBR 模块，跳过系统 BBR。", []
        vendor = {self.layout.at(directory) for directory in VENDOR_SYSCTL_DIRS}
        conflicts = [
            f"  {path}：{key} = {value}"
            for key, (value, path) in boot_sysctl(self.layout, self.layout.at(BBR_FILE)).items()
            if value != BBR_SETTINGS[key] and path.parent not in vendor
        ]
        return True, "", conflicts

    def plan_bbr(self, vless: bool = False) -> bool:
        """Ask before deploying, so nothing after the deployment waits for the terminal."""
        possible, reason, conflicts = self.bbr_check()
        if not possible:
            say(reason)
            return False
        if conflicts:
            say("现有配置里设了别的值，开启后会被覆盖：\n" + "\n".join(conflicts))
        note = "VLESS 走 TCP 会受益" if vless else "只影响本机 TCP"
        return self.prompt.confirm(f"开启系统 TCP BBR？{note}，HY2 走 UDP 不受影响", not conflicts)

    def apply_bbr(self, transaction: Transaction, stage: Path) -> None:
        """Best effort: a BBR problem never rolls back the committed sing-box install."""
        if self.signals.stop_requested:
            say("收到中断信号，跳过系统 BBR。")
            return
        target = self.layout.at(BBR_FILE)
        existed = target.exists()
        previous: dict[str, str] = {}
        try:
            for key, value in BBR_SETTINGS.items():
                path = proc_sys(self.layout, key)
                previous[key] = path.read_text().strip()
                path.write_text(value + "\n")
                if path.read_text().strip() != value:
                    raise InstallError(f"{key} 写入后没有生效")
            source = stage / "bbr.conf"
            source.write_text(BBR_CONF)
            if not target.parent.is_dir():
                target.parent.mkdir(parents=True)
                target.parent.chmod(0o755)
            atomic_copy(source, target, 0o644, 0, 0)
        except (InstallError, OSError) as error:
            for key, value in previous.items():
                with contextlib.suppress(OSError):
                    proc_sys(self.layout, key).write_text(value + "\n")
            if not existed:
                with contextlib.suppress(OSError):
                    target.unlink(missing_ok=True)
            say(f"系统 BBR 没开成，已恢复原设置：{error}")
            return
        undo = f"rm {BBR_FILE} && sysctl -w " + " ".join(
            f"{key}={value}" for key, value in previous.items()
        )
        transaction.extra["bbr"] = {"file": str(target), "previous": previous, "undo": undo}
        with contextlib.suppress(OSError):
            transaction.manifest()
        say("系统 TCP BBR 已开启，新连接立即生效；fq 队列重启后才会用到现有网卡上。")
        say(f"撤销命令：{undo}")
        for key, (value, path) in boot_sysctl(self.layout).items():
            if value != BBR_SETTINGS[key]:
                say(f"注意：{path} 排在后面，重启后 {key} 会变成 {value}。")

    def udp_buffer_enabled(self) -> bool:
        try:
            current = {
                key: as_int(proc_sys(self.layout, key).read_text().strip())
                for key in UDP_BUFFER_KEYS
            }
        except OSError:
            return False
        boot = {
            key: as_int(value)
            for key, (value, _) in boot_sysctl(self.layout, keys=UDP_BUFFER_KEYS).items()
        }
        return all(
            current[key] >= UDP_BUFFER_SIZE and boot.get(key, 0) >= UDP_BUFFER_SIZE
            for key in UDP_BUFFER_KEYS
        )

    def udp_buffer_check(self) -> tuple[dict[str, str], str]:
        """The limits to set, never lowering an existing one, or why there are none."""
        if self.udp_buffer_enabled():
            return {}, "UDP 缓冲区上限已足够，保持不变。"
        try:
            current = {
                key: as_int(proc_sys(self.layout, key).read_text().strip())
                for key in UDP_BUFFER_KEYS
            }
        except OSError:
            return {}, "读取不到内核网络参数，跳过 UDP 缓冲区。"
        boot = {
            key: as_int(value)
            for key, (value, _) in boot_sysctl(self.layout, keys=UDP_BUFFER_KEYS).items()
        }
        container = detect_container(self.runner)
        if container:
            return {}, f"容器环境（{container}）的内核参数归宿主机管，跳过 UDP 缓冲区。"
        return {
            key: str(max(UDP_BUFFER_SIZE, current[key], boot.get(key, 0)))
            for key in UDP_BUFFER_KEYS
        }, ""

    def plan_udp_buffer(self) -> dict[str, str]:
        """Ask before deploying. Returns the limits to set; never lowers an existing one."""
        settings, reason = self.udp_buffer_check()
        if not settings:
            say(reason)
            return {}
        if not self.prompt.confirm("调大 UDP 缓冲区上限？HY2 走 QUIC，系统默认 208KB 会限制吞吐"):
            return {}
        return settings

    def apply_udp_buffer(self, transaction: Transaction, stage: Path, settings: dict) -> None:
        """Best effort, before sing-box restarts so HY2 opens its sockets with the new limits.

        A failed install leaves it in place: higher limits only allow larger buffers.
        """
        if self.signals.stop_requested:
            say("收到中断信号，跳过 UDP 缓冲区。")
            return
        target = self.layout.at(UDP_BUFFER_FILE)
        existed = target.exists()
        previous: dict[str, str] = {}
        try:
            for key, value in settings.items():
                path = proc_sys(self.layout, key)
                previous[key] = path.read_text().strip()
                path.write_text(value + "\n")
                if path.read_text().strip() != value:
                    raise InstallError(f"{key} 写入后没有生效")
            source = stage / "udp-buffer.conf"
            source.write_text(
                UDP_BUFFER_HEADER + "".join(f"{key} = {value}\n" for key, value in settings.items())
            )
            if not target.parent.is_dir():
                target.parent.mkdir(parents=True)
                target.parent.chmod(0o755)
            atomic_copy(source, target, 0o644, 0, 0)
        except (InstallError, OSError) as error:
            for key, value in previous.items():
                with contextlib.suppress(OSError):
                    proc_sys(self.layout, key).write_text(value + "\n")
            if not existed:
                with contextlib.suppress(OSError):
                    target.unlink(missing_ok=True)
            say(f"UDP 缓冲区没调成，已恢复原设置：{error}")
            return
        undo = f"rm {UDP_BUFFER_FILE} && sysctl -w " + " ".join(
            f"{key}={value}" for key, value in previous.items()
        )
        transaction.extra["udp_buffer"] = {"file": str(target), "previous": previous, "undo": undo}
        with contextlib.suppress(OSError):
            transaction.manifest()
        say("UDP 缓冲区上限已调大，HY2 随 sing-box 重启生效。")
        say(f"撤销命令：{undo}")
        for key, (value, path) in boot_sysctl(self.layout, keys=UDP_BUFFER_KEYS).items():
            if as_int(value) < as_int(settings[key]):
                say(f"注意：{path} 排在后面，重启后 {key} 会变成 {value}。")

    def deploy(
        self,
        plan: Deployment,
        service: Service,
        binary: Path,
        stage: Path,
        *,
        title: str,
        confirm=None,
        show_report: bool = True,
    ) -> Path:
        """Check the staged result, then back up, apply, restart and verify, or roll back.

        `confirm`, when given, is asked after the checks and before anything changes.
        """
        proc = self.layout.at("/proc")
        ports = inbound_ports(plan.config)
        for port, protocol in ports:
            check_port(self.runner, port, service, proc, protocol=protocol)
        # Without one, the deployed whitelist stays exactly as it is.
        whitelist = plan.whitelist or Whitelist([], False)
        whitelist_port = hy2_port(plan.config, plan.whitelist_tag) if whitelist.networks else None
        sources = {change.path.resolve(): change.source for change in plan.files}
        validation_file = stage / "validate.json"
        validation_file.write_bytes(json_bytes(rewrite_refs(plan.config, service.base_dir, sources)))
        self.command_check(binary, validation_file, service)
        say("临时配置检查通过。")
        if confirm is not None and not confirm():
            raise InstallError("已取消，原配置未修改。")
        if whitelist.networks and not whitelist.nft:
            # A killed dpkg leaves apt broken until repaired, so Ctrl-C waits for this step.
            try:
                with self.signals.deferred():
                    whitelist.nft = self.ensure_nft()
            except InstallError as error:
                self.signals.checkpoint()
                raise InstallError(f"白名单要用的 nftables 用不了，原配置未修改：{error}") from error
            self.signals.checkpoint()
        changes = []
        if plan.whitelist is not None:
            changes = self.whitelist_changes(whitelist, whitelist_port, stage)
        changes.extend(plan.files)
        config_file = stage / "config.json"
        config_file.write_bytes(json_bytes(plan.config))
        changes.append(Change(service.config, config_file, uid=service.uid, gid=service.gid))
        if binary.resolve() != service.binary.resolve():
            changes.insert(0, Change(service.binary, binary, 0o755))
        if not service.exists:
            unit = stage / SERVICE
            unit.write_text(managed_unit(service.binary, service.config))
            changes.append(Change(self.layout.unit, unit, 0o644))
        report = stage / "relay-info.md"
        keys = self.reality_keys(plan.config)
        report.write_text(render_report(plan.address, plan.config, service.base_dir, keys, sources))
        changes.append(Change(self.layout.report, report))
        changes.extend(Change(path, None) for path in plan.removals)
        for change in changes:
            change.path = change.path.resolve()
        if len({change.path for change in changes}) != len(changes):
            raise InstallError("配置、证书或输出路径发生冲突，已停止。")
        try:
            previous = load_config(service.config) if service.config.is_file() else {}
        except InstallError:
            previous = {}
        old_reality = {
            item.get("listen_port") for item in previous.get("inbounds", []) if is_reality(item)
        }
        opened = [
            item.get("listen_port")
            for item in plan.config.get("inbounds", [])
            if is_reality(item) and item.get("listen_port") not in old_reality
        ]
        transaction = Transaction(self.layout.backups, service)
        # The binary is only backed up when it is replaced: repeated runs stay small.
        transaction.prepare(changes, [service.config, *service.files, *plan.watched])
        touched_service = False
        enabling_attempted = False
        # From here on nothing waits for the terminal; signals wait for a checkpoint.
        with self.signals.deferred():
            try:
                transaction.apply(changes)
                self.command_check(service.binary, service.config, service)
                self.signals.checkpoint()
                if plan.udp_buffer:
                    self.apply_udp_buffer(transaction, stage, plan.udp_buffer)
                touched_service = True
                self.runner.run(["systemctl", "daemon-reload"])
                self.runner.run(["systemctl", "restart", SERVICE])
                self.wait_ready(service, ports)
                self.sync_whitelist(whitelist, whitelist_port)
                if service.enabled != "enabled":
                    enabling_attempted = True
                    self.runner.run(["systemctl", "enable", SERVICE])
                enabled = self.runner.run(["systemctl", "is-enabled", SERVICE]).stdout.strip()
                if enabled != "enabled":
                    raise InstallError("未能确认服务已设置为持久开机自启。")
                self.signals.checkpoint()
                transaction.status = "committed"
                transaction.manifest()
            except BaseException as error:
                say(f"{title}未完成，正在恢复原文件和服务状态…", file=sys.stderr)
                failures = self.rollback(
                    transaction, service, whitelist, touched_service, enabling_attempted
                )
                if failures:
                    raise InstallError(
                        f"{error}\n回滚未完整完成，备份位于 {transaction.backup}\n"
                        + "\n".join(failures)
                    ) from error
                raise InstallError(
                    f"{error}\n已回滚本次部署变更；备份位于 {transaction.backup}"
                ) from error
            if whitelist.networks:
                allowed = format_networks(whitelist.networks)
                say(f"HY2 白名单已生效：UDP {whitelist_port} 只放行 {allowed}。")
            elif whitelist.existed:
                inbound = find_hy2(plan.config, plan.whitelist_tag)
                if inbound:
                    say(f"已删除 HY2 白名单，UDP {inbound.get('listen_port')} 对所有 IP 开放。")
                else:
                    say("已删除 HY2 白名单。")
            for port in opened:
                say(
                    f"VLESS+REALITY 直连已开启：TCP {port} 对所有 IP 开放；"
                    f"有云防火墙或安全组的机器，记得在控制台放行 TCP {port}。"
                )
            if plan.bbr:
                self.apply_bbr(transaction, stage)
            started = f"，sing-box {SING_BOX_VERSION} 已设置开机自启" if not service.exists else ""
            say(f"\n{title}完成{started}。备份：{transaction.backup}")
            say(f"对接文件：{self.layout.report}（0600）\n")
            if show_report:
                say(report.read_text())
        return transaction.backup

    def open_host(self, require: bool = False) -> tuple[Service, dict]:
        """The sing-box service and its config, checked before a menu action changes them."""
        service = discover_service(self.runner, self.layout)
        check_unmanaged_processes(service, self.layout.at("/proc"))
        if service.active and not service.config.is_file():
            raise InstallError("正在运行的服务配置文件缺失，无法安全保留现有配置。")
        if require and not service.config.is_file():
            raise InstallError("还没有安装，先在菜单里安装 HY2 或 VLESS+REALITY。")
        return service, load_config(service.config)

    def known_address(self) -> str:
        """The address for relay-info.md, asked only when no earlier run recorded one."""
        return self.saved_address() or self.address(None)

    def redeploy(
        self, service: Service, architecture: str, plan: Deployment, *, title: str, **options
    ) -> None:
        with tempfile.TemporaryDirectory(prefix="auto-proxy-") as directory:
            stage = Path(directory)
            binary = prepare_binary(self.runner, service, architecture, stage)
            self.deploy(plan, service, binary, stage, title=title, **options)

    def guard(self, config: dict) -> None:
        """Keep every HY2 and REALITY inbound behind the private-address rules."""
        managed = [
            inbound
            for inbound in config.get("inbounds", [])
            if inbound.get("type") == "hysteria2" or is_reality(inbound)
        ]
        if managed and private_guard(config, managed):
            kinds = dict.fromkeys(
                "HY2" if inbound.get("type") == "hysteria2" else "VLESS" for inbound in managed
            )
            names = " 和 ".join(kinds)
            say(f"已为 {names} 入站加上路由规则：拒绝访问本机、内网和云元数据地址。")

    def kept_whitelist(self, config: dict, fallback: str | None) -> tuple[Whitelist | None, str | None]:
        """The deployed whitelist, rebuilt for the HY2 inbound it protects after a change.

        A whitelist whose port no HY2 inbound uses any more moves to `fallback`, the inbound
        being configured; with nothing left to protect it is removed.
        """
        rules, dropin = self.layout.whitelist, self.layout.whitelist_dropin
        if not rules.exists() and not dropin.exists():
            return None, None
        found = read_whitelist(rules)
        if not found:
            raise InstallError(f"白名单文件 {rules} 无法识别，先在菜单里重新配置白名单。")
        port, networks = found
        nft = shutil.which("nft") or ""
        for inbound in config.get("inbounds", []):
            if inbound.get("type") == "hysteria2" and inbound.get("listen_port") == port:
                if inbound.get("tag"):
                    return Whitelist(networks, True, nft), inbound["tag"]
        if fallback and find_hy2(config, fallback):
            return Whitelist(networks, True, nft), fallback
        say("白名单保护的 HY2 入站没有了，白名单一起删除。")
        return Whitelist([], True, nft), None

    def hy2_files(
        self, inbound: dict, service: Service, certificate: Path, key: Path
    ) -> list[Change]:
        """Put a new HY2 certificate pair beside the config, never over existing files."""
        folder = service.config.parent
        target_cert, target_key = folder / "hy2.crt", folder / "hy2.key"
        if any(path.exists() or path.is_symlink() for path in (target_cert, target_key)):
            stem = "hy2-" + secrets.token_hex(6)
            target_cert, target_key = folder / f"{stem}.crt", folder / f"{stem}.key"
        inbound["tls"].update(certificate_path=str(target_cert), key_path=str(target_key))
        return [
            Change(target_cert, certificate, uid=service.uid, gid=service.gid),
            Change(target_key, key, uid=service.uid, gid=service.gid),
        ]

    def install_hy2(self, architecture: str) -> None:
        """Install the HY2 inbound the relay connects to, or reconfigure it."""
        service, config = self.open_host()
        inbound, index = choose_inbound(config, self.prompt)
        inbound["listen_port"] = self.ask_port(
            "HY2 UDP 端口", inbound.get("listen_port", 443), "udp", service
        )
        sni = validate_name(inbound.get("tls", {}).get("server_name") or "hy2.internal")
        address = self.address(self.saved_address() or None)
        with tempfile.TemporaryDirectory(prefix="auto-proxy-") as directory:
            stage = Path(directory)
            binary = prepare_binary(self.runner, service, architecture, stage)
            _, certificate, key, reuse, watched = self.credentials(inbound, service, stage, sni)
            udp_buffer = self.plan_udp_buffer()
            files = [] if reuse else self.hy2_files(inbound, service, certificate, key)
            inbounds = config.setdefault("inbounds", [])
            if index is None:
                inbounds.append(inbound)
            else:
                inbounds[index] = inbound
            self.guard(config)
            whitelist, tag = self.kept_whitelist(config, inbound["tag"])
            plan = Deployment(
                config=config,
                address=address,
                files=files,
                whitelist=whitelist,
                whitelist_tag=tag,
                udp_buffer=udp_buffer,
                watched=watched,
            )
            self.deploy(
                plan, service, binary, stage, title="HY2 安装" if index is None else "HY2 配置"
            )
        if whitelist is None:
            say("没有云安全组的机器，建议在菜单里给 HY2 配置白名单，只放行中转机。")

    def remove_hy2(self, architecture: str) -> None:
        service, config = self.open_host(require=True)
        inbound, index = choose_inbound(config, self.prompt)
        if index is None:
            raise InstallError("没有 HY2 入站。")
        label, port = inbound_label(inbound, index), inbound.get("listen_port", "?")
        if not self.prompt.confirm(f"删除 HY2 入站 {label}（UDP {port}）？中转机会连不上这台机器", False):
            say("没有删除。")
            return
        config = remove_inbounds(config, {index})
        whitelist, tag = self.kept_whitelist(config, None)
        plan = Deployment(
            config=config, address=self.known_address(), whitelist=whitelist, whitelist_tag=tag
        )
        self.redeploy(service, architecture, plan, title="HY2 删除")

    def install_reality(self, architecture: str) -> None:
        """Install the VLESS+REALITY inbound clients reach this host on directly, or reconfigure it."""
        service, config = self.open_host()
        inbound, index = choose_reality(config, self.prompt)
        inbound["listen_port"] = self.ask_port(
            "VLESS+REALITY TCP 端口", inbound.get("listen_port", 443), "tcp", service
        )
        self.reality_target(inbound, None)
        address = self.address(self.saved_address() or None)
        with tempfile.TemporaryDirectory(prefix="auto-proxy-") as directory:
            stage = Path(directory)
            binary = prepare_binary(self.runner, service, architecture, stage)
            self.reality_credentials(inbound, stage)
            bbr = self.plan_bbr(vless=True)
            inbounds = config.setdefault("inbounds", [])
            if index is None:
                inbounds.append(inbound)
            else:
                inbounds[index] = inbound
            self.guard(config)
            plan = Deployment(config=config, address=address, bbr=bbr)
            title = "VLESS+REALITY 安装" if index is None else "VLESS+REALITY 配置"
            self.deploy(plan, service, binary, stage, title=title)

    def remove_reality(self, architecture: str) -> None:
        service, config = self.open_host(require=True)
        inbound, index = choose_reality(config, self.prompt)
        if index is None:
            raise InstallError("没有 VLESS+REALITY 入站。")
        label, port = inbound_label(inbound, index), inbound.get("listen_port", "?")
        if not self.prompt.confirm(
            f"关闭 VLESS+REALITY 入站 {label}（TCP {port}）？直连的客户端会连不上", False
        ):
            say("没有改动。")
            return
        config = remove_inbounds(config, {index})
        legacy = [
            path
            for path in (service.config.parent / name for name in ("keypair.txt", "uuid.txt"))
            if path.exists()
        ]
        removals = []
        if legacy and self.prompt.confirm("顺便清理旧的 keypair.txt、uuid.txt？", False):
            serialized = json.dumps(config)
            for path in legacy:
                if path.name in serialized:
                    raise InstallError(f"配置仍引用 {path.name}，请先保留旧文件。")
                removals.append(path)
        plan = Deployment(config=config, address=self.known_address(), removals=removals)
        self.redeploy(service, architecture, plan, title="VLESS+REALITY 关闭")

    def configure_whitelist(self, architecture: str) -> None:
        service, config = self.open_host(require=True)
        if not any(item.get("type") == "hysteria2" for item in config.get("inbounds", [])):
            raise InstallError("还没有 HY2 入站，先在菜单里安装 HY2。")
        inbound, index = choose_inbound(config, self.prompt)
        if not inbound.get("tag"):
            inbound["tag"] = unique_tag(config, "in-hy2-relay")
            config["inbounds"][index] = inbound
        port = validate_port(inbound.get("listen_port"))
        found = read_whitelist(self.layout.whitelist)
        whitelist = self.plan_whitelist(port)
        both = self.layout.whitelist.exists() and self.layout.whitelist_dropin.exists()
        if (whitelist.networks and both and found == (port, whitelist.networks)) or (
            not whitelist.networks and not whitelist.existed
        ):
            say("白名单没有变化。")
            return
        plan = Deployment(
            config=config,
            address=self.known_address(),
            whitelist=whitelist,
            whitelist_tag=inbound["tag"],
        )
        self.redeploy(service, architecture, plan, title="白名单配置", show_report=False)

    def configure_tuning(self, architecture: str) -> None:
        service, config = self.open_host(require=True)
        inbounds = config.get("inbounds", [])
        bbr = self.plan_bbr(any(is_reality(item) for item in inbounds))
        udp_buffer = {}
        if any(item.get("type") == "hysteria2" for item in inbounds):
            udp_buffer = self.plan_udp_buffer()
        if not bbr and not udp_buffer:
            say("没有需要改的。")
            return
        plan = Deployment(
            config=config, address=self.known_address(), udp_buffer=udp_buffer, bbr=bbr
        )
        self.redeploy(service, architecture, plan, title="系统调优", show_report=False)

    def hy2_menu(self, architecture: str) -> None:
        _, config = self.open_host()
        if not any(item.get("type") == "hysteria2" for item in config.get("inbounds", [])):
            self.install_hy2(architecture)
            return
        choice = self.prompt.choose(
            "HY2 已经装好了：",
            ["修改端口，复用或重新生成密码和证书", "删除 HY2 入站", "返回菜单"],
        )
        if choice == 0:
            self.install_hy2(architecture)
        elif choice == 1:
            self.remove_hy2(architecture)

    def reality_menu(self, architecture: str) -> None:
        _, config = self.open_host()
        if not any(is_reality(item) for item in config.get("inbounds", [])):
            self.install_reality(architecture)
            return
        choice = self.prompt.choose(
            "VLESS+REALITY 已经装好了：",
            ["修改端口、伪装站点，复用或重新生成 UUID 和密钥", "关闭 VLESS+REALITY（删除入站）", "返回菜单"],
        )
        if choice == 0:
            self.install_reality(architecture)
        elif choice == 1:
            self.remove_reality(architecture)

    def build_profile(self, service: Service, warn=say) -> dict:
        """Export everything this host's proxy needs, private keys included."""
        if not service.config.is_file():
            raise InstallError(
                f"没有找到 sing-box 配置 {service.config}，"
                "先在菜单里安装 HY2 或 VLESS+REALITY，或者导入节点信息。"
            )
        config = load_config(service.config)
        files = {}
        for ref in credential_refs(config):
            path = credential_path(ref, service.base_dir)
            try:
                info = path.stat()
            except FileNotFoundError:
                warn(f"注意：config 引用的 {ref} 不存在，没有导出。")
                continue
            except OSError as error:
                raise InstallError(f"无法读取 {ref}：{error}") from error
            if not stat.S_ISREG(info.st_mode):
                raise InstallError(f"{ref} 不是普通文件，无法导出。")
            try:
                files[ref] = encode_file(path.read_bytes())
            except OSError as error:
                raise InstallError(f"无法读取 {ref}：{error}") from error
        address = self.saved_address()
        if not address:
            warn(f"注意：{self.layout.report} 里没有记录公网地址，address 留空，导入时再填。")
        return {
            "format": PROFILE_FORMAT,
            "version": PROFILE_VERSION,
            "exported_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "sing_box_version": binary_version(service.binary, self.runner) or "",
            "address": address,
            "whitelist": self.current_whitelist(config, warn),
            "tuning": {"bbr": self.bbr_enabled(), "udp_buffer": self.udp_buffer_enabled()},
            "reality_public_keys": self.reality_keys(config),
            "config": config,
            "files": files,
        }

    def check_public_keys(self, profile: Profile) -> None:
        """reality_public_keys is derived, but clients get set up from it, so it must match."""
        keys = self.reality_keys(profile.config)
        for label, value in profile.public_keys.items():
            if label not in keys:
                say(f"reality_public_keys 里的 {label} 不是 REALITY 入站，已忽略。")
            elif value != keys[label]:
                raise InstallError(
                    f"reality_public_keys.{label} 和 config 里的私钥对不上；"
                    "换了私钥就删掉这一项或填上新公钥。"
                )

    def profile_address(self, saved: str, *, compare: bool) -> str:
        """The public address for relay-info.md; an import onto a new host asks for its own."""
        if saved:
            try:
                literal = ipaddress.ip_address(saved).version == 4
            except ValueError:
                literal = False  # a domain follows the host by itself
            if not compare or not literal:
                return saved
            detected = self.detect_address()
            if detected and detected != saved:
                say(f"注意：配置里的地址是 {saved}，本机公网 IPv4 是 {detected}，换了机器就用本机的。")
                return self.address(detected)
            return saved
        return self.address(None)

    def plan_profile(
        self,
        profile: Profile,
        service: Service,
        stage: Path,
        *,
        compare_address: bool,
    ) -> Deployment:
        """Turn a checked profile into a deployment for this host, staging its files."""
        config = copy.deepcopy(profile.config)
        if profile.sing_box_version and profile.sing_box_version != SING_BOX_VERSION:
            say(
                f"注意：配置来自 sing-box {profile.sing_box_version}，"
                f"这里用 {SING_BOX_VERSION} 运行，以 sing-box check 结果为准。"
            )
        config_dir = service.config.resolve().parent
        references = {}
        for ref in credential_refs(config):
            references.setdefault(credential_path(ref, service.base_dir), ref)
        files: list[Change] = []
        for index, (name, data) in enumerate(profile.files.items()):
            target = credential_path(name, service.base_dir)
            if target not in references:
                say(f"files 里的 {name} 没有被 config 引用，已忽略。")
                continue
            try:
                current = target.read_bytes() if target.is_file() else None
            except OSError:
                current = None
            if current == data:
                continue
            # Imported files only land next to the config, never over other system files.
            if not target.is_relative_to(config_dir):
                raise InstallError(
                    f"{name} 不在 {config_dir} 里，导入只写这个目录下的文件；"
                    "请改用这个目录，或先手动放好内容相同的文件。"
                )
            if target.exists() and not target.is_file():
                raise InstallError(f"{target} 不是普通文件。")
            source = stage / f"file-{index:03d}"
            source.write_bytes(data)
            if current is None:
                mode, uid, gid = 0o600, service.uid, service.gid
            else:
                info = target.stat()
                mode, uid, gid = stat.S_IMODE(info.st_mode), info.st_uid, info.st_gid
            files.append(Change(target, source, mode, uid, gid))
        embedded = {credential_path(name, service.base_dir) for name in profile.files}
        for target, ref in references.items():
            if target not in embedded and not target.is_file():
                raise InstallError(f"config 引用的 {ref} 不在 files 里，本机也没有这个文件。")
        staged = {change.path: change.source for change in files}
        for index, inbound in enumerate(config.get("inbounds", [])):
            label = inbound_label(inbound, index)
            if (inbound.get("type") == "hysteria2" or is_reality(inbound)) and not guarded(
                config, inbound.get("tag")
            ):
                say(f"注意：入站 {label} 没有拒绝内网地址的路由规则，客户端能访问本机和内网服务。")
            tls = inbound.get("tls") or {}
            certificate = credential_path(tls.get("certificate_path"), service.base_dir)
            key = credential_path(tls.get("key_path"), service.base_dir)
            if inbound.get("type") == "hysteria2" and tls.get("server_name") and certificate and key:
                try:
                    validate_credentials(
                        self.runner,
                        staged.get(certificate, certificate),
                        staged.get(key, key),
                        tls["server_name"],
                    )
                except InstallError as error:
                    self.signals.checkpoint()
                    say(f"注意：入站 {label} 的证书校验没通过，中转机可能连不上：{error}")
        existed = self.layout.whitelist.exists() or self.layout.whitelist_dropin.exists()
        if profile.whitelist:
            tag, networks = profile.whitelist
            hy2_port(config, tag)
            whitelist = Whitelist(networks, existed, shutil.which("nft") or "")
        else:
            tag = None
            whitelist = Whitelist([], existed, (shutil.which("nft") or "") if existed else "")
        bbr = False
        if profile.bbr:
            bbr, reason, conflicts = self.bbr_check()
            if not bbr:
                say(reason)
            elif conflicts:
                say("现有配置里设了别的值，开启 BBR 后会被覆盖：\n" + "\n".join(conflicts))
        udp_buffer: dict = {}
        if profile.udp_buffer:
            udp_buffer, reason = self.udp_buffer_check()
            if not udp_buffer:
                say(reason)
        return Deployment(
            config=config,
            address=self.profile_address(profile.address, compare=compare_address),
            files=files,
            whitelist=whitelist,
            whitelist_tag=tag,
            udp_buffer=udp_buffer,
            bbr=bbr,
        )

    def apply_profile(
        self,
        raw: dict,
        architecture: str,
        *,
        title: str,
        baseline: dict | None,
        compare_address: bool = True,
        show_report: bool = True,
    ) -> Path:
        """Deploy a profile: check it all, show what changes, confirm, then deploy."""
        profile = check_profile(raw)
        service = discover_service(self.runner, self.layout)
        check_unmanaged_processes(service, self.layout.at("/proc"))
        if service.active and not service.config.is_file():
            raise InstallError("正在运行的服务配置文件缺失，无法安全替换现有配置。")
        with tempfile.TemporaryDirectory(prefix="auto-proxy-") as directory:
            stage = Path(directory)
            plan = self.plan_profile(profile, service, stage, compare_address=compare_address)
            binary = prepare_binary(self.runner, service, architecture, stage)
            final = dict(raw, address=plan.address)

            def confirm() -> bool:
                say("\n将要部署：")
                for line in describe_plan(plan, profile):
                    say(f"  {line}")
                if baseline is not None:
                    changes = describe_changes(baseline, final)
                    say("\n和本机现在的配置相比：" if changes else "\n和本机现在的配置相比，config 和文件都没有变化。")
                    for line in changes[:40]:
                        say(f"  {line}")
                    if len(changes) > 40:
                        say(f"  …还有 {len(changes) - 40} 处")
                say("")
                return self.prompt.confirm(f"确认{title}？")

            return self.deploy(
                plan, service, binary, stage, title=title, confirm=confirm, show_report=show_report
            )

    def show(self) -> None:
        service = discover_service(self.runner, self.layout)
        version = binary_version(service.binary, self.runner)
        if not service.config.is_file():
            say(
                f"sing-box：{version or '未安装'}，还没有配置。"
                "先在菜单里安装 HY2 或 VLESS+REALITY，或者导入节点信息。"
            )
            return
        config = load_config(service.config)
        if service.exists:
            state = "运行中" if service.active else "未运行"
            autostart = "已设开机自启" if service.enabled == "enabled" else "未设开机自启"
            say(f"sing-box：{version or '版本未知'}，{state}，{autostart}")
        else:
            say(f"sing-box：{version or '未安装'}，没有 {SERVICE}")
        address = self.saved_address()
        found = read_whitelist(self.layout.whitelist)
        if found:
            whitelist = f"UDP {found[0]} 只放行 {format_networks(found[1])}"
        else:
            whitelist = "文件无法识别" if self.layout.whitelist.exists() else "未启用"
        say(f"配置文件：{service.config}")
        say(f"公网地址：{address or '没有记录，在菜单里重新配置 HY2 或 VLESS+REALITY 时填写'}")
        say(f"HY2 白名单：{whitelist}")
        say(
            f"TCP BBR：{'已开启' if self.bbr_enabled() else '未开启'}；"
            f"UDP 缓冲区：{'已调大' if self.udp_buffer_enabled() else '系统默认'}\n"
        )
        keys = self.reality_keys(config)
        say(render_report(address or "<公网地址>", config, service.base_dir, keys))
        say("私钥不在这里显示；要全部密钥就在菜单里选“导出节点全部信息”。")

    def export_file(self, path: Path, *, force: bool) -> Path:
        profile = self.build_profile(discover_service(self.runner, self.layout))
        target = write_export(path, profile_text(profile), force=force)
        say(f"已导出到 {target}（权限 0600）。文件里有全部私钥和密码，拿走后注意保管。")
        return target

    def import_file(self, path: Path, architecture: str) -> None:
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
        except OSError as error:
            raise InstallError(f"无法读取 {path}：{error}") from error
        except ValueError as error:
            raise InstallError(f"{path} 不是有效 JSON：{error}") from error
        profile = check_profile(raw)
        say(f"读取 {path}：导出时间 {raw.get('exported_at') or '未知'}。")
        self.check_public_keys(profile)
        service = discover_service(self.runner, self.layout)
        baseline = None
        if service.config.is_file():
            try:
                baseline = self.build_profile(service, warn=lambda message: None)
            except InstallError:
                pass  # the diff is a courtesy; the import itself checks everything
        if baseline is not None and profile.same_setup(check_profile(baseline)):
            say("和本机现有配置一致，不需要导入。")
            return
        self.apply_profile(raw, architecture, title="导入", baseline=baseline)

    def run_editor(self, command: list[str], path: Path) -> None:
        # Ctrl-C belongs to the editor; a hangup or SIGTERM still ends the edit.
        with self.signals.deferred():
            try:
                result = subprocess.run([*command, str(path)], check=False)
            except OSError as error:
                raise InstallError(f"无法启动编辑器 {command[0]}：{error}") from error
        stopped = [signum for signum in self.signals.received if signum != signal.SIGINT]
        self.signals.received.clear()
        if stopped:
            raise InstallError("编辑时收到终止信号，放弃修改。")
        if result.returncode:
            raise InstallError(f"编辑器异常退出（{result.returncode}），放弃修改。")

    def edit(self, architecture: str) -> None:
        """Open the full profile in an editor, then check and deploy what changed."""
        command = find_editor()
        service = discover_service(self.runner, self.layout)
        baseline = self.build_profile(service)
        original = profile_text(baseline)
        current = check_profile(baseline)
        run = self.layout.at("/run")  # tmpfs: the keys never reach a disk
        with tempfile.TemporaryDirectory(
            prefix="auto-proxy-edit-", dir=run if run.is_dir() else None
        ) as directory:
            path = Path(directory) / "auto-proxy.json"
            path.write_text(original, encoding="utf-8")
            while True:
                self.run_editor(command, path)
                text = path.read_text(encoding="utf-8")
                try:
                    try:
                        raw = json.loads(text)
                    except ValueError as error:
                        raise InstallError(f"不是有效 JSON：{error}") from error
                    profile = check_profile(raw)
                    self.check_public_keys(profile)
                    for name, before, after in (
                        ("bbr", current.bbr, profile.bbr),
                        ("udp_buffer", current.udp_buffer, profile.udp_buffer),
                    ):
                        if before and not after:
                            say(f"注意：tuning.{name} 改成 false 不会关闭已开的设置，撤销命令见开启时的输出。")
                    if text == original or profile.same_setup(current):
                        say("没有改动。")
                        return
                    self.apply_profile(
                        raw,
                        architecture,
                        title="修改",
                        baseline=baseline,
                        compare_address=False,
                        show_report=False,
                    )
                    return
                except InstallError as error:
                    if self.signals.stop_requested or isinstance(error, InputClosed):
                        raise
                    say(f"\n{error}")
                    if not self.prompt.confirm("回到编辑器继续改？选 n 放弃这次修改", True):
                        raise InstallError("已放弃修改，原配置没有变。") from None

    def overview(self) -> tuple[list[str], bool, bool]:
        """Status lines for the menu, and whether HY2 and REALITY inbounds exist."""
        try:
            service = discover_service(self.runner, self.layout)
            config = load_config(service.config) if service.config.is_file() else None
        except InstallError as error:
            return [f"状态无法识别：{error}"], False, False
        if config is None:
            return ["还没有安装。"], False, False
        version = binary_version(service.binary, self.runner) or "版本未知"
        state = "运行中" if service.active else "未运行"
        bbr = "BBR 已开" if self.bbr_enabled() else "BBR 未开"
        udp = "UDP 缓冲区已调大" if self.udp_buffer_enabled() else "UDP 缓冲区默认"
        inbounds = config.get("inbounds", [])
        hy2 = [inbound for inbound in inbounds if inbound.get("type") == "hysteria2"]
        reality = [inbound for inbound in inbounds if is_reality(inbound)]
        found = read_whitelist(self.layout.whitelist)
        parts = []
        for inbound in hy2:
            port = inbound.get("listen_port")
            limit = f"，白名单 {format_networks(found[1])}" if found and found[0] == port else ""
            parts.append(f"HY2 UDP {port}{limit}")
        parts.extend(f"VLESS+REALITY TCP {inbound.get('listen_port')}" for inbound in reality)
        lines = [
            f"sing-box {version}，{state}；{bbr}，{udp}",
            "；".join(parts) or "还没有 HY2 或 VLESS+REALITY 入站",
        ]
        return lines, bool(hy2), bool(reality)

    def menu(self, architecture: str) -> None:
        def export() -> None:
            path = Path(self.prompt.ask("导出到文件", "node.json"))
            force = path.exists() or path.is_symlink()
            if force and not self.prompt.confirm(f"{path} 已存在，覆盖？", False):
                say("没有导出。")
                return
            self.export_file(path, force=force)

        def import_() -> None:
            name = self.prompt.ask("要导入的文件")
            if not name:
                raise InstallError("没有输入文件路径。")
            self.import_file(Path(name), architecture)

        while True:
            # Signals that reached a deployment after its last checkpoint: Ctrl-C had nothing
            # left to cancel, so it must not cancel the next action; SIGTERM still ends here.
            if any(signum != signal.SIGINT for signum in self.signals.received):
                raise InstallError("收到信号，已退出。")
            self.signals.received.clear()
            lines, has_hy2, has_reality = self.overview()
            actions = [
                ("配置 HY2" if has_hy2 else "安装 HY2", lambda: self.hy2_menu(architecture)),
                (
                    "配置 VLESS+REALITY" if has_reality else "安装 VLESS+REALITY",
                    lambda: self.reality_menu(architecture),
                ),
                ("配置 HY2 白名单", lambda: self.configure_whitelist(architecture)),
                ("系统调优（BBR、UDP 缓冲区）", lambda: self.configure_tuning(architecture)),
                ("查看节点信息", self.show),
                ("导出节点全部信息（含密钥）", export),
                ("导入节点信息", import_),
                ("手动编辑完整配置", lambda: self.edit(architecture)),
            ]
            say("\n========== auto_proxy ==========\n" + "\n".join(lines) + "\n")
            for index, (name, _) in enumerate(actions, 1):
                say(f"  {index}. {name}")
            say("  0. 退出\n")
            answer = self.prompt.ask("选择编号")
            if answer in ("0", "q"):
                return
            if not answer.isdigit() or not 1 <= int(answer) <= len(actions):
                say("请输入列表里的编号。")
                continue
            name, action = actions[int(answer) - 1]
            try:
                action()
            except InstallError as error:
                if isinstance(error, InputClosed) or any(
                    signum != signal.SIGINT for signum in self.signals.received
                ):
                    raise
                if self.signals.received:  # Ctrl-C ends this action, not the menu
                    self.signals.received.clear()
                    say(f"\n已取消：{error}")
                else:
                    say(f"\n{name}没有完成：{error}", file=sys.stderr)


def preflight(layout: Layout, runner: Runner) -> str:
    if os.geteuid() != 0:
        raise InstallError("请用 sudo 运行。")
    if platform.system() != "Linux":
        raise InstallError("仅支持 Linux Debian/Ubuntu。")
    release = layout.at("/etc/os-release").read_text()
    match = re.search(r'^ID=["\']?([^"\'\n]+)', release, re.MULTILINE)
    if not match or match[1] not in ("debian", "ubuntu"):
        raise InstallError("仅支持 Debian/Ubuntu。")
    architectures = {"x86_64": "amd64", "aarch64": "arm64", "arm64": "arm64"}
    architecture = architectures.get(platform.machine())
    if not architecture:
        raise InstallError("仅支持 amd64/arm64。")
    if not layout.at("/run/systemd/system").is_dir():
        raise InstallError("需要正在运行的 systemd。")
    for dependency in ("curl", "openssl", "ss", "systemctl"):
        if not shutil.which(dependency):
            raise InstallError(f"缺少 {dependency}，请通过 bash.sh 安装依赖。")
    runner.run(["systemctl", "show", "--property=Version", "--value"])
    return architecture


HELP = (
    "用法：sudo bash bash.sh\n"
    "运行后是菜单：安装和配置 HY2、VLESS+REALITY，配置 HY2 白名单，系统调优，\n"
    "查看节点信息，导出和导入节点全部信息（含密钥），手动编辑完整配置。\n"
    f"sing-box {SING_BOX_VERSION}；支持 Debian/Ubuntu、systemd、amd64/arm64。"
)


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv[:1] in (["-h"], ["--help"], ["help"]):
        print(HELP)
        return 0
    if argv:
        say("不需要参数：直接运行 sudo bash bash.sh，在菜单里选。", file=sys.stderr)
        return 2
    signals = SignalGuard()
    try:
        if not sys.stdin.isatty():
            raise InstallError("菜单需要交互，请在终端里运行。")
        layout, runner = Layout(), Runner()
        architecture = preflight(layout, runner)
        lock_path = layout.at("/run/lock/auto-proxy.lock")
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        with lock_path.open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise InstallError("已有另一个 bash.sh 正在运行，请稍后重试。") from error
            os.umask(0o077)
            signals.install()
            Installer(runner=runner, layout=layout, signals=signals).menu(architecture)
    except InputClosed:
        say("\n已退出。")
    except (InstallError, OSError, ValueError) as error:
        if signals.received:
            plain = str(error).startswith("收到信号")  # Ctrl-C at the menu itself
            say("\n已退出。" if plain else f"\n已退出：{error}", file=sys.stderr)
            return 130
        say(f"出错了：{error}", file=sys.stderr)
        return 1
    finally:
        signals.restore()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
AUTO_PROXY_PYTHON
