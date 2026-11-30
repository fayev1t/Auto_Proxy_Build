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
运行后进入分栏 TUI 菜单：HY2 代理链、Reality+VLESS 代理链、系统配置、
端口放行、配置导出（全部导出 / 下游导出）、导入上游信息。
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
    exec sudo -- env AUTO_PROXY_SSH="${SSH_CONNECTION:-}" bash "$script_path" "$@"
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
import select
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import termios
import time
import tty
import unicodedata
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
    return (json.dumps(value, ensure_ascii=False, indent=4) + "\n").encode()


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


BUILTIN_OUTBOUNDS = frozenset(("direct", "block", "dns"))


def list_upstream_outbounds(config: dict) -> list[dict]:
    """Non-builtin outbounds that act as upstream relays."""
    return [
        item
        for item in config.get("outbounds") or []
        if isinstance(item, dict) and item.get("type") not in BUILTIN_OUTBOUNDS and item.get("tag")
    ]


def outbound_summary(outbound: dict) -> str:
    tag = outbound.get("tag", "未命名")
    kind = outbound.get("type", "?")
    if outbound.get("server"):
        return f"{tag} ({kind} -> {outbound['server']}:{outbound.get('server_port', '')})"
    return f"{tag} ({kind})"


def _rule_inbounds(rule: dict) -> list[str]:
    names = rule.get("inbound")
    if isinstance(names, str):
        return [names]
    return list(names) if isinstance(names, list) else []


def _rule_users(rule: dict) -> list[str]:
    users = rule.get("auth_user")
    if isinstance(users, str):
        return [users]
    return list(users) if isinstance(users, list) else []


def user_outbound_map(config: dict, inbound_tag: str) -> dict[str, str]:
    """Map each user name (and '*' fallback) of an inbound to its effective outbound tag."""
    route = config.get("route") if isinstance(config.get("route"), dict) else {}
    final_tag = route.get("final") or "out-direct"
    mapping: dict[str, str] = {"*": final_tag}
    for rule in route.get("rules") or []:
        if not isinstance(rule, dict) or rule.get("action") != "route" or not rule.get("outbound"):
            continue
        inbounds = _rule_inbounds(rule)
        if inbound_tag not in inbounds:
            continue
        users = _rule_users(rule)
        if users:
            for name in users:
                mapping.setdefault(name, str(rule["outbound"]))
        else:
            mapping["*"] = str(rule["outbound"])
            break
    return mapping


ROUTE_RULE_KEYS = frozenset(("inbound", "auth_user", "action", "outbound"))
# Fields that leave a resolve or private-address reject rule matching all its users' traffic.
RESOLVE_RULE_KEYS = frozenset(
    (
        "inbound",
        "auth_user",
        "action",
        "server",
        "strategy",
        "disable_cache",
        "rewrite_ttl",
        "client_subnet",
    )
)
REJECT_RULE_KEYS = frozenset(("inbound", "auth_user", "action", "ip_is_private", "method", "no_drop"))


def _is_resolve(rule) -> bool:
    return isinstance(rule, dict) and rule.get("action") == "resolve" and set(rule) <= RESOLVE_RULE_KEYS


def _is_private_reject(rule) -> bool:
    return (
        isinstance(rule, dict)
        and rule.get("action") == "reject"
        and rule.get("ip_is_private") is True
        and set(rule) <= REJECT_RULE_KEYS
    )


def _rule_covers(rule: dict, inbound_tag: str, users: list[str] | None) -> bool:
    """Whether a rule matches these users of the inbound (None: all of its users)."""
    if "inbound" in rule and inbound_tag not in _rule_inbounds(rule):
        return False
    scope = _rule_users(rule)
    return not scope or (users is not None and set(users) <= set(scope))


def _guarded_from(rules: list, inbound_tag: str, users: list[str] | None) -> int | None:
    """The first position by which these users' destinations are resolved and private ones rejected."""
    resolved = False
    for index, rule in enumerate(rules):
        if not isinstance(rule, dict) or not _rule_covers(rule, inbound_tag, users):
            continue
        if _is_resolve(rule):
            resolved = True
        elif resolved and _is_private_reject(rule):
            return index + 1
    return None


def _guard_copy(rules: list, inbound_tag: str, users: list[str] | None) -> list[dict]:
    """The inbound's resolve and private-address reject pair, for these users only."""
    resolves = [rule for rule in rules if _is_resolve(rule) and inbound_tag in _rule_inbounds(rule)]
    resolves.sort(key=lambda rule: bool(_rule_users(rule)))  # the whole inbound's own first
    if resolves:
        options = {
            key: value
            for key, value in resolves[0].items()
            if key not in ("inbound", "auth_user", "action")
        }
    elif {"ip_version": 6, "action": "reject"} in rules:
        options = {"strategy": "ipv4_only"}  # as private_guard() does
    else:
        options = {}
    scope: dict = {"inbound": [inbound_tag]}
    if users is not None:
        scope["auth_user"] = list(users)
    return [
        {**scope, "action": "resolve", **options},
        {**scope, "ip_is_private": True, "action": "reject"},
    ]


def set_user_outbound_route(
    config: dict,
    inbound_tag: str,
    user_names: list[str] | None,
    outbound_tag: str,
) -> bool:
    """Point these users (None: the whole inbound) at outbound_tag; return whether rules changed.

    A user's rule goes ahead of a whole-inbound rule, which would take the user first, and
    the whole inbound replaces every user rule. A rule to an upstream stays ahead of the
    private-address guard so the upstream resolves domains itself. Traffic leaving from here
    always meets a guard first: a rule that has to sit ahead of the inbound's guard brings
    a copy of it for its users.
    """
    route = config.setdefault("route", {})
    rules = route.setdefault("rules", [])
    if not isinstance(rules, list):
        raise InstallError("旧配置的 route.rules 必须是数组。")
    final_tag = route.get("final") or "out-direct"
    kind = next(
        (
            item.get("type")
            for item in config.get("outbounds") or []
            if isinstance(item, dict) and item.get("tag") == outbound_tag
        ),
        None,
    )
    direct = kind in (None, "direct")  # an unknown outbound gets the guard too
    moving = None if user_names is None else set(user_names)
    # A guard copy makes this host resolve what an upstream should resolve itself. Direct
    # traffic keeps it, unless the whole inbound moves and its own guard covers everyone.
    drop_guards = not direct or (
        user_names is None and _guarded_from(rules, inbound_tag, None) is not None
    )
    has_dns_hijack = any(
        isinstance(rule, dict)
        and rule.get("action") == "hijack-dns"
        and inbound_tag in _rule_inbounds(rule)
        for rule in rules
    )

    def own(rule) -> bool:
        return isinstance(rule, dict) and _rule_inbounds(rule) == [inbound_tag]

    updated: list = []
    replaced_pos: int | None = None
    for rule in rules:
        users = _rule_users(rule) if isinstance(rule, dict) else []
        is_route = own(rule) and rule.get("action") == "route" and set(rule) <= ROUTE_RULE_KEYS
        is_guard = (
            own(rule)
            and bool(users)
            and drop_guards
            and (_is_resolve(rule) or _is_private_reject(rule))
        )
        if (is_route and (moving is None or users)) or is_guard:
            kept = [] if moving is None else [name for name in users if name not in moving]
            if not users or len(kept) != len(users):
                if is_route and replaced_pos is None:
                    replaced_pos = len(updated)
                if kept:
                    copied = copy.deepcopy(rule)
                    copied["auth_user"] = kept
                    updated.append(copied)
                continue
        updated.append(rule)

    def takes_all(rule) -> bool:
        """A rule that takes these users before any rule after it could."""
        if not isinstance(rule, dict) or inbound_tag not in _rule_inbounds(rule) or _rule_users(rule):
            return False
        if rule.get("action") == "reject":
            return set(rule) <= {"inbound", "action", "method", "no_drop"}
        return rule.get("action") == "route" and set(rule) <= ROUTE_RULE_KEYS

    limit = next((index for index, rule in enumerate(updated) if takes_all(rule)), len(updated))
    if limit == len(updated):
        current = final_tag
    else:
        current = updated[limit].get("outbound") if updated[limit].get("action") == "route" else None
    if outbound_tag != current:
        new_rule: dict = {"inbound": [inbound_tag]}
        if user_names is not None:
            new_rule["auth_user"] = list(user_names)
        new_rule["action"] = "route"
        new_rule["outbound"] = outbound_tag
        if not direct:
            if replaced_pos is not None:
                pos = replaced_pos
            elif has_dns_hijack:
                pos = limit
            else:
                pos = next(
                    (
                        index
                        for index, rule in enumerate(updated)
                        if isinstance(rule, dict)
                        and inbound_tag in _rule_inbounds(rule)
                        and (_is_resolve(rule) or _is_private_reject(rule))
                    ),
                    0,
                )
            updated.insert(min(pos, limit), new_rule)
        else:
            safe = _guarded_from(updated, inbound_tag, user_names)
            if safe is not None and safe <= limit:
                stay = replaced_pos is not None and safe <= replaced_pos <= limit
                updated.insert(replaced_pos if stay else safe, new_rule)
            else:
                pos = limit if replaced_pos is None else min(replaced_pos, limit)
                updated[pos:pos] = [*_guard_copy(updated, inbound_tag, user_names), new_rule]

    if updated == rules:
        return False
    rules[:] = updated
    return True


def remove_user_from_routes(config: dict, inbound_tag: str, user_name: str) -> None:
    """Remove references to a deleted inbound user from route.rules and dns.rules."""
    for section in ("route", "dns"):
        rules = config.get(section, {}).get("rules")
        if not isinstance(rules, list):
            continue
        kept = []
        for rule in rules:
            if not isinstance(rule, dict) or inbound_tag not in _rule_inbounds(rule):
                kept.append(rule)
                continue
            users = _rule_users(rule)
            if user_name in users:
                remaining = [u for u in users if u != user_name]
                if not remaining:
                    continue
                copied = copy.deepcopy(rule)
                copied["auth_user"] = remaining
                kept.append(copied)
            else:
                kept.append(rule)
        rules[:] = kept


def remove_outbound_and_routes(config: dict, outbound_tag: str) -> dict:
    """Drop an outbound and any route/DNS rules targeting it."""
    result = copy.deepcopy(config)
    result["outbounds"] = [
        item
        for item in result.get("outbounds") or []
        if not (isinstance(item, dict) and item.get("tag") == outbound_tag)
    ]
    if "rules" in result.get("route", {}):
        result["route"]["rules"] = [
            rule
            for rule in result["route"]["rules"]
            if not (
                isinstance(rule, dict)
                and rule.get("action") == "route"
                and rule.get("outbound") == outbound_tag
            )
        ]
        if result["route"].get("final") == outbound_tag:
            result["route"]["final"] = "out-direct"
    if "servers" in result.get("dns", {}):
        removed_dns = {
            srv["tag"]
            for srv in result["dns"]["servers"]
            if isinstance(srv, dict) and srv.get("detour") == outbound_tag and srv.get("tag")
        }
        if removed_dns:
            result["dns"]["servers"] = [
                srv
                for srv in result["dns"]["servers"]
                if not (isinstance(srv, dict) and srv.get("tag") in removed_dns)
            ]
            if "rules" in result["dns"]:
                result["dns"]["rules"] = [
                    rule
                    for rule in result["dns"]["rules"]
                    if not (isinstance(rule, dict) and rule.get("server") in removed_dns)
                ]
    return result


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
PORT_ALLOW_HEADER = "# auto-proxy-port-allow v1"
FIREWALL_SERVICE = "auto-proxy-firewall.service"


@dataclass
class PortRule:
    proto: str  # "tcp" or "udp"
    port: int
    networks: list = field(default_factory=list)  # empty means allow all IPs

    def key(self) -> tuple[str, int]:
        return (self.proto, self.port)

    def label(self) -> str:
        return f"{self.proto.upper()} {self.port}"


@dataclass
class PortPolicy:
    enabled: bool
    rules: list[PortRule] = field(default_factory=list)
    existed: bool = False
    nft: str = ""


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
            raise InstallError(f"{item} 等于不限制来源；如需全部放行请直接输入 any 或选择全部放行。")
        if ipaddress.ip_interface(item).ip != network.network_address:
            raise InstallError(f"{item} 的主机位不为 0，网段应写成 {network}。")
        networks.append(network)
    if not networks:
        raise InstallError("至少输入一个 IP 或网段。")
    return [
        network
        for version in (4, 6)
        for network in ipaddress.collapse_addresses(n for n in networks if n.version == version)
    ]


def parse_port_networks(text: str) -> list:
    """Parse allowed sources for a port rule; 'any'/'all'/'*'/'全部' means unrestricted."""
    cleaned = text.strip()
    if cleaned.lower() in ("", "any", "all", "*", "0.0.0.0/0", "全部", "全部放行"):
        return []
    return parse_networks(cleaned)


def network_list(networks: list) -> list[str]:
    return [
        str(item.network_address) if item.prefixlen == item.max_prefixlen else str(item)
        for item in networks
    ]


def format_networks(networks: list) -> str:
    return ", ".join(network_list(networks))


def format_port_scope(networks: list) -> str:
    return format_networks(networks) if networks else "全部放行"


def normalize_port_rules(rules: list[PortRule]) -> list[PortRule]:
    merged: dict[tuple[str, int], PortRule] = {}
    for rule in rules:
        proto = rule.proto.lower()
        if proto not in ("tcp", "udp"):
            raise InstallError(f"不支持的协议：{rule.proto}，仅支持 tcp / udp。")
        port = validate_port(rule.port)
        collapsed = (
            [
                net
                for version in (4, 6)
                for net in ipaddress.collapse_addresses(n for n in rule.networks if n.version == version)
            ]
            if rule.networks
            else []
        )
        merged[(proto, port)] = PortRule(proto, port, collapsed)
    return sorted(merged.values(), key=lambda item: (item.port, item.proto))


def read_whitelist_text(text: str) -> tuple[int, list]:
    """Parse port and sources from a legacy whitelist file written by whitelist_rules()."""
    port = re.search(r"udp dport (\d+) counter drop", text)
    if not port:
        raise InstallError("白名单文件缺少 udp dport ... counter drop 规则。")
    elements = ",".join(re.findall(r"elements = \{([^}]*)\}", text))
    return validate_port(port[1]), parse_networks(elements)


def read_whitelist(path: Path) -> tuple[int, list] | None:
    """The port and sources of a legacy whitelist file written by whitelist_rules()."""
    try:
        return read_whitelist_text(path.read_text())
    except (OSError, InstallError):
        return None


def read_port_allow_text(text: str) -> list[PortRule]:
    """Parse rules from a port-allow.nft file managed by Auto_Proxy_Build."""
    lines = text.splitlines()
    if not any(line.strip() == PORT_ALLOW_HEADER for line in lines[:5]):
        raise InstallError("端口放行规则文件缺少 # auto-proxy-port-allow v1 标识。")
    rules: list[PortRule] = []
    for raw_line in lines:
        match = re.match(r"^#\s*allow\s+(tcp|udp)\s+(\d+)\s+(.+?)\s*$", raw_line.strip())
        if not match:
            continue
        proto = match[1].lower()
        port = validate_port(match[2])
        scope = match[3].strip()
        networks = [] if scope == "any" else parse_networks(scope)
        rules.append(PortRule(proto, port, networks))
    if not rules:
        raise InstallError("端口放行规则文件里没有有效的 # allow 规则记录。")
    return normalize_port_rules(rules)


def read_port_allow(path: Path) -> list[PortRule] | None:
    try:
        return read_port_allow_text(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, InstallError):
        return None


DHCPV6_ALLOW_STMT = "ip6 saddr fe80::/10 ip6 daddr fe80::/10 udp sport 547 udp dport 546 accept"


def nft_statements(text: str) -> list[str]:
    """The statements of an nft file, without comments, blank lines or indentation."""
    return [
        line.strip()
        for line in text.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


def check_port_allow_body(text: str, rules: list[PortRule]) -> None:
    """Reject port-allow.nft files whose nft body contains statements not generated by # allow lines."""
    allowed = set(nft_statements(port_allow_rules(rules)))
    extra = [stmt for stmt in nft_statements(text) if stmt not in allowed]
    if extra:
        raise InstallError(
            "port-allow.nft 只认开头的「# allow 协议 端口 来源」行，下面的 nft 规则每次都按这些行"
            "重新生成，直接改规则不会生效。请把改动写成 # allow 行，例如 # allow tcp 8080 any，"
            "或 # allow udp 443 198.51.100.10, 198.51.100.0/24；规则部分保持与 # allow 一致即可。"
        )


def check_port_allow_edit(original: str, edited: str) -> None:
    """port-allow.nft is rebuilt from its "# allow" lines, so refuse edits that would be lost."""
    statements = nft_statements(edited)
    rebuilt = nft_statements(port_allow_rules(read_port_allow_text(edited)))
    rebuilt_no_dhcpv6 = [stmt for stmt in rebuilt if stmt != DHCPV6_ALLOW_STMT]
    if statements not in (nft_statements(original), rebuilt, rebuilt_no_dhcpv6):
        raise InstallError(
            "port-allow.nft 只认开头的「# allow 协议 端口 来源」行，下面的 nft 规则每次都按这些行"
            "重新生成，直接改规则不会生效。请把改动写成 # allow 行，例如 # allow tcp 8080 any，"
            "或 # allow udp 443 198.51.100.10, 198.51.100.0/24；规则部分保持原样即可。"
        )


def port_allow_rules(rules: list[PortRule]) -> str:
    """Generate nftables ruleset: default drop inbound, allow listed (proto, port, networks)."""
    normalized = normalize_port_rules(rules)
    header_rules = [
        f"# allow {rule.proto} {rule.port} {format_networks(rule.networks) if rule.networks else 'any'}"
        for rule in normalized
    ]
    sets: list[str] = []
    allow_stmts: list[str] = []
    for rule in normalized:
        if not rule.networks:
            allow_stmts.append(f"    {rule.proto} dport {rule.port} accept")
            continue
        for version in (4, 6):
            items = [item for item in rule.networks if item.version == version]
            if not items:
                continue
            set_name = f"allow_{rule.proto}_{rule.port}_v{version}"
            addr_field = "ip saddr" if version == 4 else "ip6 saddr"
            sets.append(
                f"  set {set_name} {{\n"
                f"    type ipv{version}_addr\n"
                f"    flags interval\n"
                f"    elements = {{ {format_networks(items)} }}\n"
                f"  }}\n"
            )
            allow_stmts.append(f"    {rule.proto} dport {rule.port} {addr_field} @{set_name} accept")
    body_sets = "".join(sets)
    body_allows = "\n".join(allow_stmts)
    return (
        "#!/usr/sbin/nft -f\n"
        f"{PORT_ALLOW_HEADER}\n"
        "# Managed by auto_proxy bash.sh: default-drop input with explicit port/IP allow rules.\n"
        '# Change the "# allow <tcp|udp> <port> <any|IP, ...>" lines: bash.sh rebuilds the table from them.\n'
        + "\n".join(header_rules)
        + "\n"
        f"table inet {NFT_TABLE}\n"
        f"delete table inet {NFT_TABLE}\n"
        f"table inet {NFT_TABLE} {{\n"
        f"{body_sets}"
        "  chain input {\n"
        "    type filter hook input priority -10; policy drop;\n"
        '    iif "lo" accept\n'
        "    ct state established,related accept\n"
        "    ct state invalid drop\n"
        "    ip protocol icmp accept\n"
        "    ip6 nexthdr icmpv6 accept\n"
        f"    {DHCPV6_ALLOW_STMT}\n"
        + (body_allows + "\n" if body_allows else "")
        + "  }\n"
        "}\n"
    )


def firewall_unit_text(nft: str, rules: Path) -> str:
    return (
        "[Unit]\n"
        "Description=auto_proxy port allow firewall\n"
        "DefaultDependencies=no\n"
        "Before=network-pre.target\n"
        "Wants=network-pre.target\n\n"
        "[Service]\n"
        "Type=oneshot\n"
        "RemainAfterExit=yes\n"
        f"ExecStart={unit_quote(nft)} -f {unit_quote(rules)}\n"
        f"ExecReload={unit_quote(nft)} -f {unit_quote(rules)}\n"
        f"ExecStop=-{unit_quote(nft)} delete table inet {NFT_TABLE}\n\n"
        "[Install]\n"
        "WantedBy=multi-user.target\n"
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
    def legacy_report(self) -> Path:
        return self.at("/etc/sing-box/relay-info.md")

    def address_file(self, service: Service | None = None) -> Path:
        base = service.config.parent if service is not None else self.config.parent
        return base / "auto-proxy-address"

    def host_file(self, service: Service | None = None) -> Path:
        base = service.config.parent if service is not None else self.config.parent
        return base / "auto-proxy-host.json"

    @property
    def port_allow(self) -> Path:
        return self.at("/etc/sing-box/port-allow.nft")

    @property
    def firewall_unit(self) -> Path:
        return self.at(f"/etc/systemd/system/{FIREWALL_SERVICE}")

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
class Deployment:
    """Everything one deployment writes, checked and applied as one transaction."""

    config: dict
    address: str
    files: list[Change] = field(default_factory=list)  # key and certificate files
    removals: list[Path] = field(default_factory=list)
    port_policy: PortPolicy | None = None  # None leaves port-allow firewall untouched
    host_info: HostInfo | None = None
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
SYSCTL_KEYS = (*BBR_SETTINGS, *UDP_BUFFER_KEYS)
SYSCTL_HEADER = "# Kernel network parameters (TCP BBR & UDP socket buffer limits)\n"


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


# An export bundle: node.json holds host metadata and ./ paths to config.json,
# reality.json, port-allow.nft (or legacy hy2-whitelist.nft), sysctl.conf, and key/certificate files.
PROFILE_FORMAT = "auto-proxy"
PROFILE_VERSION = 2
DOWNSTREAM_FORMAT = "auto-proxy-downstream"
DOWNSTREAM_VERSION = 1
PROFILE_FIELDS = (
    "format",
    "version",
    "exported_at",
    "sing_box_version",
    "address",
    "host",
    "config",
    "reality",
    "ports",
    "whitelist",
    "sysctl",
    "files",
)
RESERVED_BUNDLE_NAMES = frozenset(
    (
        "node.json",
        "config.json",
        "reality.json",
        "port-allow.nft",
        "hy2-whitelist.nft",
        "sysctl.conf",
        "downstream.json",
        "connect-info.md",
        "readme.md",
    )
)


@dataclass
class HostInfo:
    ip: str = ""
    user: str = ""
    ssh_port: int = 22
    hostname: str = ""
    os_name: str = ""
    arch: str = ""

    def to_dict(self) -> dict:
        return {
            "ip": self.ip,
            "user": self.user,
            "ssh_port": self.ssh_port,
            "hostname": self.hostname,
            "os": self.os_name,
            "arch": self.arch,
        }


def parse_host_info(raw_host) -> HostInfo | None:
    if raw_host is None:
        return None
    if not isinstance(raw_host, dict):
        raise InstallError("node.json 里的 host 必须是 JSON 对象。")
    ip_val = raw_host.get("ip") or ""
    if not isinstance(ip_val, str):
        raise InstallError("node.json 里的 host.ip 必须是字符串。")
    if ip_val:
        try:
            ip_val = validate_name(ip_val)
        except InstallError as error:
            raise InstallError(f"node.json 里的 host.ip 无效：{error}") from error
    user_val = raw_host.get("user") or ""
    if not isinstance(user_val, str):
        raise InstallError("node.json 里的 host.user 必须是字符串。")
    raw_port = raw_host.get("ssh_port", 22)
    ssh_port = 22 if raw_port in (None, "") else validate_port(raw_port)
    for key in ("hostname", "os", "arch"):
        if not isinstance(raw_host.get(key) or "", str):
            raise InstallError(f"node.json 里的 host.{key} 必须是字符串。")
    return HostInfo(
        ip=ip_val,
        user=user_val,
        ssh_port=ssh_port,
        hostname=raw_host.get("hostname") or "",
        os_name=raw_host.get("os") or "",
        arch=raw_host.get("arch") or "",
    )


@dataclass
class Profile:
    """A checked export bundle."""

    config: dict
    files: dict  # path as written in the config -> content
    address: str = ""
    host: HostInfo | None = None
    ports_present: bool = False
    port_rules: list[PortRule] | None = None
    whitelist: tuple | None = None  # legacy (HY2 inbound tag, allowed networks)
    bbr: bool = False
    udp_targets: dict[str, int] = field(default_factory=dict)
    public_keys: dict[str, str] = field(default_factory=dict)
    sing_box_version: str = ""

    def same_setup(self, current: Profile) -> bool:
        """Whether deploying this changes nothing on a host that exports `current`.

        Tuning disabled or below active values leaves the host untouched.
        """
        same_ports = (
            (not self.ports_present and self.whitelist is None)
            or (
                self.port_rules == current.port_rules
                if self.ports_present
                else self.whitelist == current.whitelist
            )
        )
        return (
            (self.config, self.files, self.address) == (current.config, current.files, current.address)
            and same_ports
            and (current.bbr or not self.bbr)
            and all(
                current.udp_targets.get(key, 0) >= value
                for key, value in self.udp_targets.items()
            )
        )


def validate_rel_path(value, field_name: str) -> str:
    if not isinstance(value, str) or not re.fullmatch(r"\./[A-Za-z0-9._-]+", value):
        raise InstallError(f'{field_name} 必须是形如 "./文件名" 的相对路径。')
    name = value[2:]
    if name in (".", "..", "node.json"):
        raise InstallError(f"{field_name} 路径无效：{value}")
    return name


def read_bundle_file(bundle_dir: Path, rel, field_name: str) -> bytes:
    name = validate_rel_path(rel, field_name)
    target = bundle_dir / name
    if target.is_symlink():
        raise InstallError(f"{field_name} 引用了符号链接 {rel}，已拒绝。")
    if not target.is_file():
        raise InstallError(f"{field_name} 引用的文件不存在：{target}")
    if target.resolve().parent != bundle_dir.resolve():
        raise InstallError(f"{field_name} 路径越界：{rel}")
    try:
        return target.read_bytes()
    except OSError as error:
        raise InstallError(f"无法读取 {target}：{error}") from error


def build_reality_meta(config: dict, keys: dict[str, str]) -> dict:
    meta = {}
    for index, inbound in enumerate(config.get("inbounds", [])):
        if not is_reality(inbound):
            continue
        label = inbound_label(inbound, index)
        tls = inbound.get("tls") or {}
        reality = tls.get("reality") or {}
        short_ids = reality.get("short_id") or []
        if isinstance(short_ids, str):
            short_ids = [short_ids]
        meta[label] = {
            "public_key": keys[label],
            "short_id": [str(item) for item in short_ids] if isinstance(short_ids, list) else [],
            "server_name": tls.get("server_name", ""),
            "listen_port": inbound.get("listen_port", ""),
        }
    return meta


def parse_sysctl_text(text: str) -> tuple[bool, dict[str, int], dict[str, str]]:
    values: dict[str, str] = {}
    for line_no, raw_line in enumerate(text.splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith(("#", ";")):
            continue
        if "=" not in line:
            raise InstallError(f"sysctl.conf 第 {line_no} 行格式无效，需要 key = value。")
        key, value = (part.strip() for part in line.split("=", 1))
        key = key.lstrip("-").replace("/", ".")
        if key not in SYSCTL_KEYS:
            raise InstallError(f"sysctl.conf 包含不支持的参数：{key}")
        values[key] = value
    bbr = False
    if values.get("net.ipv4.tcp_congestion_control") == "bbr":
        qdisc = values.get("net.core.default_qdisc")
        if qdisc is not None and qdisc != "fq":
            raise InstallError("sysctl.conf 启用 BBR 时 net.core.default_qdisc 必须为 fq。")
        bbr = True
    udp_targets: dict[str, int] = {}
    for key in UDP_BUFFER_KEYS:
        if key not in values:
            continue
        try:
            limit = int(values[key])
        except ValueError as error:
            raise InstallError(f"sysctl.conf 里的 {key} 必须是正整数。") from error
        if limit <= 0:
            raise InstallError(f"sysctl.conf 里的 {key} 必须是正整数。")
        if limit >= UDP_BUFFER_SIZE:
            udp_targets[key] = limit
    return bbr, udp_targets, values


def match_whitelist_inbound(config: dict, port: int) -> str:
    tagged = [
        inbound
        for inbound in config.get("inbounds", [])
        if inbound.get("type") == "hysteria2" and inbound.get("tag")
    ]
    for inbound in tagged:
        if inbound.get("listen_port") == port:
            return inbound["tag"]
    if len(tagged) == 1:
        return tagged[0]["tag"]
    raise InstallError(f"白名单对应的 UDP {port} 在 config 里找不到带 tag 的 HY2 入站。")


def parse_bundle(raw_manifest, read_entry, *, check_port_body: bool = True) -> tuple[dict, Profile]:
    if not isinstance(raw_manifest, dict) or raw_manifest.get("format") != PROFILE_FORMAT:
        raise InstallError(f'不是 auto-proxy 配置文件：format 必须是 "{PROFILE_FORMAT}"。')
    version = raw_manifest.get("version")
    if isinstance(version, bool) or version != PROFILE_VERSION:
        raise InstallError(
            f"不支持配置文件版本 {version!r}，这个版本的 bash.sh 只认 {PROFILE_VERSION}。"
        )
    unknown = [key for key in raw_manifest if key not in PROFILE_FIELDS]
    if unknown:
        raise InstallError("node.json 有无法识别的字段：" + "、".join(unknown))
    for key in ("exported_at", "sing_box_version", "address"):
        if not isinstance(raw_manifest.get(key) or "", str):
            raise InstallError(f"node.json 里的 {key} 必须是字符串。")
    if not raw_manifest.get("config"):
        raise InstallError("node.json 缺少 config 路径引用。")
    try:
        config_data = json.loads(read_entry(raw_manifest["config"], "config").decode("utf-8"))
        config = check_config(copy.deepcopy(config_data))
    except (UnicodeDecodeError, ValueError) as error:
        raise InstallError(f"config.json 无效：{error}") from error
    except InstallError as error:
        raise InstallError(f"config 无效：{error}") from error

    if not isinstance(raw_manifest.get("files", {}), dict):
        raise InstallError("node.json 里的 files 必须是对象：配置路径 → 相对路径。")
    files = {}
    for ref, rel in raw_manifest.get("files", {}).items():
        if not isinstance(ref, str) or not ref:
            raise InstallError("files 里有空的配置路径。")
        files[ref] = read_entry(rel, f"files[{ref!r}]")

    address = raw_manifest.get("address") or ""
    if address:
        try:
            address = validate_name(address)
        except InstallError as error:
            raise InstallError(f"address 无效：{error}") from error

    host = parse_host_info(raw_manifest.get("host"))
    if not address and host and host.ip:
        address = host.ip

    public_keys: dict[str, str] = {}
    reality_view = None
    if raw_manifest.get("reality") is not None:
        try:
            raw_reality = json.loads(
                read_entry(raw_manifest["reality"], "reality").decode("utf-8")
            )
        except (UnicodeDecodeError, ValueError) as error:
            raise InstallError(f"reality.json 无效：{error}") from error
        if not isinstance(raw_reality, dict):
            raise InstallError("reality.json 必须是 JSON 对象：入站 tag → 信息。")
        for label, item in raw_reality.items():
            if isinstance(item, str):
                public_keys[label] = item
            elif isinstance(item, dict) and isinstance(item.get("public_key"), str):
                public_keys[label] = item["public_key"]
            else:
                raise InstallError(f"reality.json 里 {label} 缺少字符串格式的 public_key。")
        reality_view = raw_reality

    ports_present = "ports" in raw_manifest
    port_rules: list[PortRule] | None = None
    ports_view = None
    if raw_manifest.get("ports") is not None:
        try:
            nft_text = read_entry(raw_manifest["ports"], "ports").decode("utf-8")
        except UnicodeDecodeError as error:
            raise InstallError(f"端口放行文件编码无效：{error}") from error
        port_rules = read_port_allow_text(nft_text)
        if check_port_body:
            check_port_allow_body(nft_text, port_rules)
        ports_view = [
            {
                "proto": rule.proto,
                "port": rule.port,
                "allow": network_list(rule.networks) if rule.networks else ["any"],
            }
            for rule in port_rules
        ]

    whitelist = None
    whitelist_view = None
    if raw_manifest.get("whitelist") is not None:
        if port_rules is not None:
            raise InstallError("node.json 不能同时指定 ports 和 whitelist。")
        try:
            nft_text = read_entry(raw_manifest["whitelist"], "whitelist").decode("utf-8")
        except UnicodeDecodeError as error:
            raise InstallError(f"白名单文件编码无效：{error}") from error
        port, networks = read_whitelist_text(nft_text)
        tag = match_whitelist_inbound(config, port)
        whitelist = (tag, networks)
        whitelist_view = {"inbound": tag, "allow": network_list(networks)}

    bbr = False
    udp_targets: dict[str, int] = {}
    sysctl_view = None
    if raw_manifest.get("sysctl") is not None:
        try:
            sysctl_text = read_entry(raw_manifest["sysctl"], "sysctl").decode("utf-8")
        except UnicodeDecodeError as error:
            raise InstallError(f"sysctl.conf 编码无效：{error}") from error
        bbr, udp_targets, sysctl_view = parse_sysctl_text(sysctl_text)

    view = {
        "exported_at": raw_manifest.get("exported_at") or "",
        "sing_box_version": raw_manifest.get("sing_box_version") or "",
        "address": address,
        "host": host.to_dict() if host else None,
        "config": config,
        "reality": reality_view,
        "ports": ports_view,
        "whitelist": whitelist_view,
        "sysctl": sysctl_view,
        "files": files,
    }
    profile = Profile(
        config=config,
        files=files,
        address=address,
        host=host,
        ports_present=ports_present,
        port_rules=port_rules,
        whitelist=whitelist,
        bbr=bbr,
        udp_targets=udp_targets,
        public_keys=public_keys,
        sing_box_version=raw_manifest.get("sing_box_version") or "",
    )
    return view, profile


def resolve_bundle_path(path: Path) -> tuple[Path, Path]:
    if path.is_symlink():
        raise InstallError(f"{path} 是符号链接，已拒绝。")
    if path.is_dir():
        bundle_dir, manifest_path = path, path / "node.json"
    elif path.is_file():
        bundle_dir, manifest_path = path.parent, path
    else:
        raise InstallError(f"找不到节点目录或 node.json：{path}")
    if manifest_path.is_symlink():
        raise InstallError(f"{manifest_path} 是符号链接，已拒绝。")
    if not manifest_path.is_file():
        raise InstallError(f"目录 {bundle_dir} 里缺少 node.json。")
    return bundle_dir, manifest_path


def load_bundle(path: Path, *, check_port_body: bool = True) -> tuple[dict, Profile]:
    bundle_dir, manifest_path = resolve_bundle_path(path)
    try:
        raw_manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except OSError as error:
        raise InstallError(f"无法读取 {manifest_path}：{error}") from error
    except ValueError as error:
        raise InstallError(f"{manifest_path} 不是有效 JSON：{error}") from error
    return parse_bundle(
        raw_manifest,
        lambda rel, field_name: read_bundle_file(bundle_dir, rel, field_name),
        check_port_body=check_port_body,
    )


# Changing these does not change what gets deployed: they are notes or derived values.
DIFF_SKIP = ("exported_at", "sing_box_version", "host", "sysctl", "reality")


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
    if plan.port_policy is None:
        lines.append("端口放行：不改动")
    elif plan.port_policy.enabled and plan.port_policy.rules:
        items = "、".join(f"{r.label()}({format_port_scope(r.networks)})" for r in plan.port_policy.rules)
        lines.append(f"端口放行：{items}")
    else:
        lines.append("端口放行：不启用" + ("，删除现有规则" if plan.port_policy.existed else ""))
    host = plan.host_info or profile.host  # what gets saved, not what the bundle says
    if host:
        lines.append(
            f"主机信息：{host.ip or plan.address or '-'} / 用户 {host.user or '-'} / SSH {host.ssh_port}"
        )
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


def bundle_old_files(path: Path) -> set[str]:
    """Previous managed filenames from node.json so an overwrite drops stale exports only."""
    manifest = path / "node.json"
    if manifest.is_symlink() or not manifest.is_file():
        return set()
    try:
        raw = json.loads(manifest.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return set()
    if not isinstance(raw, dict) or raw.get("format") != PROFILE_FORMAT or raw.get("version") != 2:
        return set()
    rels = [raw.get(key) for key in ("config", "reality", "ports", "whitelist", "sysctl")]
    if isinstance(raw.get("files"), dict):
        rels.extend(raw["files"].values())
    names = set()
    for rel in rels:
        try:
            names.add(validate_rel_path(rel, "node.json"))
        except InstallError:
            pass
    return names


def write_export_dir(
    path: Path,
    entries: dict[str, bytes],
    *,
    force: bool,
    owner: tuple[int, int] | None = None,
) -> Path:
    """Write a node bundle directory with 0600 files owned by `owner`."""
    if path.is_symlink():
        raise InstallError(f"{path} 是符号链接，已拒绝。")
    if path.exists():
        if not path.is_dir():
            raise InstallError(f"{path} 不是目录，请给出导出目录路径。")
        if not force and any(path.iterdir()):
            raise InstallError(f"目录 {path} 已存在且非空，没有覆盖。")
        stale = bundle_old_files(path) - set(entries) - {"node.json", "readme.md"}
        for name in stale:
            target = path / name
            if target.is_file() and not target.is_symlink():
                target.unlink(missing_ok=True)
    else:
        try:
            path.mkdir(parents=True, mode=0o700)
            path.chmod(0o700)
            if owner:
                os.chown(path, *owner)
        except OSError as error:
            raise InstallError(f"无法创建目录 {path}：{error}") from error
    for name, data in entries.items():
        target = path / name
        if target.is_symlink() or target.is_dir():
            raise InstallError(f"目标路径冲突（符号链接或目录）：{target}")
        try:
            descriptor, temp_name = tempfile.mkstemp(prefix=".auto-proxy-", dir=path)
        except OSError as error:
            raise InstallError(f"无法写入 {path}：{error}") from error
        temp = Path(temp_name)
        try:
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            if owner:
                os.chown(temp, *owner)
            os.chmod(temp, 0o600)
            os.replace(temp, target)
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

    def saved_address(self, service: Service | None = None) -> str:
        """The address from auto-proxy-address, falling back to legacy relay-info.md."""
        try:
            text = self.layout.address_file(service).read_text().strip()
        except OSError:
            text = ""
        if text:
            try:
                return validate_name(text)
            except InstallError:
                pass
        try:
            report = self.layout.legacy_report.read_text()
        except (OSError, ValueError):
            return ""
        match = re.search(r"^- 地址：`([^`\n]+)`", report, re.MULTILINE)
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
        port_policy: PortPolicy | None,
        touched_service: bool,
        touched_firewall: bool,
        enabling_attempted: bool,
        ufw_off: str = "",
    ) -> list[str]:
        """Undo a deployment; `ufw_off` is the ufw it turned off, to turn back on."""
        errors = []

        def attempt(args: list[str]) -> None:
            try:
                self.runner.run(["systemctl", *args])
            except InstallError as error:
                errors.append(str(error))

        # Also a service this run created: its unit, config and binary are about to go away.
        if touched_service:
            attempt(["stop", SERVICE])
        if enabling_attempted and service.enabled != "enabled":
            attempt(["disable", SERVICE])
        errors.extend(transaction.restore())
        if touched_firewall and port_policy and port_policy.nft:
            errors.extend(self.restore_port_firewall(port_policy.nft))
        if ufw_off:
            try:
                self.runner.run([ufw_off, "--force", "enable"])
            except InstallError as error:
                errors.append(f"重新启用 ufw 失败：{error}")
        if touched_service or touched_firewall:
            attempt(["daemon-reload"])
        if touched_firewall:
            if self.layout.port_allow.exists() and self.layout.firewall_unit.exists():
                attempt(["enable", "--now", FIREWALL_SERVICE])
            else:
                attempt(["disable", FIREWALL_SERVICE])
        if touched_service:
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

    def _saved_ssh_port(self, service: Service | None = None) -> int:
        host_path = self.layout.host_file(service)
        if not host_path.is_file():
            return 0
        try:
            raw = json.loads(host_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return 0
        if isinstance(raw, dict) and raw.get("ssh_port") not in (None, ""):
            try:
                return validate_port(raw["ssh_port"])
            except InstallError:
                return 0
        return 0

    def detect_ssh_session(self) -> tuple[str, int, str]:
        """Best-effort (client_ip, ssh_port, login_user) from env, sshd, and saved host info."""
        client_ip = ""
        ssh_port = 0
        login_user = os.environ.get("SUDO_USER") or ""
        ssh_conn = os.environ.get("SSH_CONNECTION") or os.environ.get("AUTO_PROXY_SSH") or ""
        proc = self.layout.at("/proc")
        if (not ssh_conn or not login_user) and proc.is_dir():
            pid = os.getpid()
            seen = set()
            for _ in range(12):
                if pid <= 1 or pid in seen:
                    break
                seen.add(pid)
                try:
                    env_bytes = (proc / str(pid) / "environ").read_bytes()
                except OSError:
                    env_bytes = b""
                for item in env_bytes.split(b"\x00"):
                    if b"=" not in item:
                        continue
                    key_b, val_b = item.split(b"=", 1)
                    key = key_b.decode("utf-8", errors="ignore")
                    val = val_b.decode("utf-8", errors="ignore")
                    if not ssh_conn and key == "SSH_CONNECTION" and val:
                        ssh_conn = val
                    if not login_user and key in ("SUDO_USER", "USER", "LOGNAME") and val and val != "root":
                        login_user = val
                try:
                    stat_text = (proc / str(pid) / "stat").read_text(encoding="utf-8", errors="replace")
                    rparen = stat_text.rfind(")")
                    if rparen == -1:
                        break
                    fields = stat_text[rparen + 2 :].split()
                    pid = int(fields[1]) if len(fields) > 1 else 0
                except (OSError, ValueError):
                    break
        if ssh_conn:
            parts = ssh_conn.split()
            if len(parts) >= 4:
                try:
                    client_ip = str(ipaddress.ip_address(parts[0].split("%", 1)[0]))
                except ValueError:
                    client_ip = ""
                try:
                    ssh_port = validate_port(parts[3])
                except InstallError:
                    ssh_port = 0
        if not ssh_port:
            try:
                ss_out = self.runner.run(["ss", "-H", "-ltnp"], check=False, timeout=5).stdout
                for line in ss_out.splitlines():
                    if "sshd" in line:
                        match = re.search(r":(\d+)\s", line)
                        if match:
                            ssh_port = validate_port(match[1])
                            break
            except (InstallError, ValueError):
                pass
        if not ssh_port:
            sshd_cfg = self.layout.at("/etc/ssh/sshd_config")
            try:
                for line in sshd_cfg.read_text(errors="replace").splitlines():
                    match = re.match(r"^\s*Port\s+(\d+)", line)
                    if match:
                        ssh_port = validate_port(match[1])
                        break
            except (OSError, InstallError):
                pass
        if not ssh_port:
            ssh_port = self._saved_ssh_port() or 22
        if not login_user:
            try:
                login_user = pwd.getpwuid(os.geteuid()).pw_name
            except KeyError:
                login_user = "root"
        return client_ip, ssh_port, login_user

    def detect_os_info(self) -> tuple[str, str, str]:
        hostname = platform.node() or ""
        os_name = platform.system()
        try:
            release = self.layout.at("/etc/os-release").read_text(errors="replace")
            match = re.search(r'^PRETTY_NAME=["\']?([^"\'\n]+)', release, re.MULTILINE)
            if match:
                os_name = match[1]
        except OSError:
            pass
        arch = {"x86_64": "amd64", "aarch64": "arm64", "arm64": "arm64"}.get(
            platform.machine(), platform.machine()
        )
        return hostname, os_name, arch

    def load_host_info(self, service: Service | None = None) -> HostInfo:
        _, detected_port, detected_user = self.detect_ssh_session()
        hostname, os_name, arch = self.detect_os_info()
        saved_ip = self.saved_address(service)
        saved: dict = {}
        host_path = self.layout.host_file(service)
        if host_path.is_file():
            try:
                raw = json.loads(host_path.read_text(encoding="utf-8"))
                if isinstance(raw, dict):
                    saved = raw
            except (OSError, ValueError):
                saved = {}
        ip_val = saved_ip or (saved.get("ip") if isinstance(saved.get("ip"), str) else "") or ""
        user_val = (saved.get("user") if isinstance(saved.get("user"), str) else "") or detected_user
        port_val = detected_port
        if saved.get("ssh_port") not in (None, ""):
            try:
                port_val = validate_port(saved["ssh_port"])
            except InstallError:
                pass
        return HostInfo(
            ip=ip_val,
            user=user_val,
            ssh_port=port_val,
            hostname=hostname,
            os_name=os_name,
            arch=arch,
        )

    def save_host_info_files(self, info: HostInfo, service: Service | None = None) -> None:
        addr_path = self.layout.address_file(service)
        host_path = self.layout.host_file(service)
        addr_path.parent.mkdir(parents=True, exist_ok=True, mode=0o755)
        with tempfile.TemporaryDirectory(prefix="auto-proxy-host-") as tmp:
            stage = Path(tmp)
            a_src = stage / "auto-proxy-address"
            a_src.write_text((info.ip + "\n") if info.ip else "", encoding="utf-8")
            atomic_copy(a_src, addr_path, 0o600, 0, 0)
            h_src = stage / "auto-proxy-host.json"
            h_src.write_bytes(json_bytes(info.to_dict()))
            atomic_copy(h_src, host_path, 0o600, 0, 0)

    def configure_host_info(self) -> None:
        service = discover_service(self.runner, self.layout)
        current = self.load_host_info(service)
        say(
            f"当前主机记录：IP={current.ip or '未设置'}，"
            f"用户={current.user or 'root'}，SSH端口={current.ssh_port}"
        )
        ip_val = self.address(current.ip or None)
        while True:
            user_val = self.prompt.ask("SSH 登录用户名", current.user or "root").strip()
            if user_val and not any(ord(c) < 32 or ord(c) == 127 for c in user_val):
                break
            say("用户名不能为空或包含控制字符。")
        while True:
            port_ans = self.prompt.ask("SSH 端口", str(current.ssh_port or 22))
            try:
                ssh_port = validate_port(port_ans)
                break
            except InstallError as error:
                say(error)
        updated = replace(current, ip=ip_val, user=user_val, ssh_port=ssh_port)
        self.save_host_info_files(updated, service)
        say(f"已更新主机信息：IP {updated.ip}，用户 {updated.user}，SSH 端口 {updated.ssh_port}。")

    def default_port_rules(self, config: dict | None = None) -> list[PortRule]:
        _, ssh_port, _ = self.detect_ssh_session()
        rules = [PortRule("tcp", ssh_port, [])]
        if config:
            for port, proto in inbound_ports(config):
                rules.append(PortRule(proto, port, []))
        return normalize_port_rules(rules)

    def load_port_policy(self, config: dict | None = None) -> tuple[bool, list[PortRule], str]:
        """Return (enabled, rules, source_kind) where source_kind is port-allow/legacy-whitelist/default."""
        if self.layout.port_allow.is_file():
            rules = read_port_allow(self.layout.port_allow)
            if rules is not None:
                return True, rules, "port-allow"
        if self.layout.whitelist.is_file():
            found = read_whitelist(self.layout.whitelist)
            if found is not None:
                hy2_p, networks = found
                rules = [
                    r
                    for r in self.default_port_rules(config)
                    if not (r.proto == "udp" and r.port == hy2_p)
                ]
                rules.append(PortRule("udp", hy2_p, networks))
                return True, normalize_port_rules(rules), "legacy-whitelist"
        return False, self.default_port_rules(config), "default"

    def port_policy_changes(self, policy: PortPolicy, stage: Path) -> list[Change]:
        legacy_paths = (self.layout.whitelist, self.layout.whitelist_dropin)
        removals = [Change(p, None) for p in legacy_paths if p.exists() or p.is_symlink()]
        if not policy.enabled or not policy.rules:
            for path in (self.layout.port_allow, self.layout.firewall_unit):
                if path.exists() or path.is_symlink():
                    removals.append(Change(path, None))
            return removals
        rules_file = stage / "port-allow.nft"
        rules_file.write_text(port_allow_rules(policy.rules), encoding="utf-8")
        self.runner.run([policy.nft, "--check", "-f", str(rules_file)])
        unit_file = stage / FIREWALL_SERVICE
        unit_file.write_text(firewall_unit_text(policy.nft, self.layout.port_allow), encoding="utf-8")
        return [
            *removals,
            Change(self.layout.port_allow, rules_file, 0o600),
            Change(self.layout.firewall_unit, unit_file, 0o644),
        ]

    def sync_port_firewall(self, policy: PortPolicy) -> None:
        if not policy.nft:
            return
        listing = self.runner.run([policy.nft, "list", "table", "inet", NFT_TABLE], check=False)
        if policy.enabled and policy.rules:
            if listing.returncode or "chain input" not in listing.stdout:
                raise InstallError("端口放行规则没有加载到内核。")
        elif listing.returncode == 0:
            self.runner.run([policy.nft, "delete", "table", "inet", NFT_TABLE])

    def restore_port_firewall(self, nft: str) -> list[str]:
        table = [nft, "list", "table", "inet", NFT_TABLE]
        try:
            if self.layout.port_allow.is_file():
                self.runner.run([nft, "-f", str(self.layout.port_allow)])
            elif self.layout.whitelist.is_file():
                self.runner.run([nft, "-f", str(self.layout.whitelist)])
            elif self.runner.run(table, check=False).returncode == 0:
                self.runner.run([nft, "delete", "table", "inet", NFT_TABLE])
        except InstallError as error:
            return [f"恢复端口放行规则失败：{error}"]
        return []

    def check_firewall_conflicts(self) -> str:
        """Ask about firewalls that also filter input; return the ufw to turn off, if any.

        Nothing changes here: ufw goes off only while the new rules are applied, after
        nftables is known to work, and comes back on if applying them fails.
        """
        found = ""
        ufw = shutil.which("ufw")
        if ufw:
            res = self.runner.run([ufw, "status"], check=False, timeout=5)
            if res.returncode == 0 and re.search(r"^Status:\s*active", res.stdout, re.MULTILINE):
                say("注意：检测到主机已启用 ufw。ufw 与 nftables 串联判定，可能拦截这里放行的端口。")
                if not self.prompt.confirm("应用规则时关闭 ufw（ufw disable），改由端口放行接管入站？", True):
                    raise InstallError("ufw 仍在运行，已取消以免端口规则冲突。")
                found = ufw
        iptables = shutil.which("iptables")
        if iptables:
            res = self.runner.run([iptables, "-S", "INPUT"], check=False, timeout=5)
            if res.returncode == 0 and ("-j REJECT" in res.stdout or "-P INPUT DROP" in res.stdout):
                say(
                    "注意：检测到系统存在预设 iptables INPUT 拦截规则（常见于 Oracle 等云镜像），"
                    "独立 nftables 放行无法穿透 iptables 拦截；如需放行新端口请同步调整 iptables 或云安全组。"
                )
        return found

    def check_ssh_safety(self, rules: list[PortRule]) -> None:
        client_ip, ssh_port, _ = self.detect_ssh_session()
        protected = [ssh_port]
        warnings: list[str] = []
        rule_map = {(r.proto, r.port): r for r in rules}
        for port in protected:
            rule = rule_map.get(("tcp", port))
            if rule is None:
                warnings.append(f"TCP {port}（SSH）未在放行列表中，应用后将被拦截！")
            elif client_ip and rule.networks:
                try:
                    ip_obj = ipaddress.ip_address(client_ip)
                    if not any(ip_obj in net for net in rule.networks):
                        warnings.append(
                            f"TCP {port} 仅放行 {format_networks(rule.networks)}，"
                            f"不包含当前 SSH 来源 {client_ip}！"
                        )
                except ValueError:
                    pass
        if warnings:
            for item in warnings:
                say("警告：" + item)
            if not self.prompt.confirm("仍要继续应用这组端口放行规则？", False):
                raise InstallError("已取消端口放行变更，防止 SSH 失联。")

    def apply_port_policy(self, policy: PortPolicy, *, title: str = "端口放行", quiet: bool = False) -> None:
        ufw = ""
        if policy.enabled and policy.rules:
            self.check_ssh_safety(policy.rules)
            ufw = self.check_firewall_conflicts()
            if not policy.nft:
                try:
                    with self.signals.deferred():
                        policy.nft = self.ensure_nft()
                except InstallError as error:
                    self.signals.checkpoint()
                    raise InstallError(f"端口放行需要的 nftables 不可用：{error}") from error
                self.signals.checkpoint()
        elif not policy.nft:
            policy.nft = shutil.which("nft") or ""

        with tempfile.TemporaryDirectory(prefix="auto-proxy-fw-") as directory:
            stage = Path(directory)
            changes = self.port_policy_changes(policy, stage)
            if not changes and not policy.enabled:
                if not quiet:
                    say("端口放行未启用，没有需要改动的规则。")
                return
            service = Service(False, self.layout.binary, self.layout.config, self.layout.root, self.layout.root)
            transaction = Transaction(self.layout.backups, service)
            transaction.prepare(changes, [])
            touched_fw = False
            ufw_off = ""
            with self.signals.deferred():
                try:
                    if not (policy.enabled and policy.rules) and (
                        self.layout.firewall_unit.exists() or self.layout.firewall_unit.is_symlink()
                    ):
                        touched_fw = True
                        self.runner.run(["systemctl", "disable", "--now", FIREWALL_SERVICE], check=False)
                    transaction.apply(changes)
                    touched_fw = True
                    self.runner.run(["systemctl", "daemon-reload"])
                    if policy.enabled and policy.rules:
                        if ufw:
                            self.runner.run([ufw, "disable"])
                            ufw_off = ufw
                        self.runner.run([policy.nft, "-f", str(self.layout.port_allow)])
                        self.runner.run(["systemctl", "enable", "--now", FIREWALL_SERVICE])
                    else:
                        if policy.nft:
                            listing = self.runner.run(
                                [policy.nft, "list", "table", "inet", NFT_TABLE], check=False
                            )
                            if listing.returncode == 0:
                                self.runner.run([policy.nft, "delete", "table", "inet", NFT_TABLE])
                    self.sync_port_firewall(policy)
                    self.signals.checkpoint()
                    transaction.status = "committed"
                    transaction.manifest()
                except BaseException as error:
                    say(f"{title}未完成，正在恢复防火墙规则…", file=sys.stderr)
                    failures = self.rollback(
                        transaction, service, policy, False, touched_fw, False, ufw_off
                    )
                    if failures:
                        raise InstallError(
                            f"{error}\n回滚未完整完成，备份位于 {transaction.backup}\n"
                            + "\n".join(failures)
                        ) from error
                    raise InstallError(f"{error}\n已回滚端口放行变更。") from error
        if ufw_off:
            say("已关闭 ufw，入站改由端口放行接管。")
        if not quiet:
            if policy.enabled and policy.rules:
                summary = "；".join(f"{r.label()} -> {format_port_scope(r.networks)}" for r in policy.rules)
                say(f"{title}完成：{summary}")
            else:
                say(f"已关闭端口放行防火墙。")

    def sync_inbound_port_allow(self, proto: str, port: int) -> None:
        enabled, rules, _ = self.load_port_policy()
        if not enabled:
            return
        if any(r.proto == proto and r.port == port for r in rules):
            return
        if self.prompt.confirm(
            f"「端口放行」已启用，顺便放行 {proto.upper()} {port}（默认全部 IP，稍后可在端口放行中收紧）？",
            True,
        ):
            updated = normalize_port_rules([*rules, PortRule(proto, port, [])])
            self.apply_port_policy(
                PortPolicy(True, updated, existed=True, nft=shutil.which("nft") or ""),
                title="联动端口放行",
            )

    def current_port_allow_bytes(self, warn=say) -> tuple[str | None, bytes | None]:
        """Export active port-allow.nft (preferred) or legacy hy2-whitelist.nft bytes."""
        if self.layout.port_allow.is_file():
            if read_port_allow(self.layout.port_allow) is None:
                warn(f"注意：{self.layout.port_allow} 格式无法识别，没有导出。")
                return None, None
            try:
                return "./port-allow.nft", self.layout.port_allow.read_bytes()
            except OSError as error:
                warn(f"注意：无法读取 {self.layout.port_allow}（{error}），没有导出。")
                return None, None
        if self.layout.whitelist.is_file():
            if read_whitelist(self.layout.whitelist) is None:
                warn(f"注意：{self.layout.whitelist} 格式无法识别，没有导出。")
                return None, None
            try:
                return "./hy2-whitelist.nft", self.layout.whitelist.read_bytes()
            except OSError as error:
                warn(f"注意：无法读取 {self.layout.whitelist}（{error}），没有导出。")
                return None, None
        return None, None

    def current_sysctl_text(self) -> str | None:
        """Snapshot the 4 tracked kernel parameters into sysctl.conf format."""
        boot = boot_sysctl(self.layout, keys=SYSCTL_KEYS)
        lines = []
        for key in SYSCTL_KEYS:
            value = ""
            try:
                value = proc_sys(self.layout, key).read_text().strip()
            except OSError:
                if key in boot:
                    value = boot[key][0]
            if value:
                lines.append(f"{key} = {value}\n")
        return SYSCTL_HEADER + "".join(lines) if lines else None

    def current_udp_targets(self) -> dict[str, int]:
        """Active and boot-persistent UDP buffer limits that already satisfy UDP_BUFFER_SIZE."""
        try:
            current = {
                key: as_int(proc_sys(self.layout, key).read_text().strip())
                for key in UDP_BUFFER_KEYS
            }
        except OSError:
            return {}
        boot = {
            key: as_int(value)
            for key, (value, _) in boot_sysctl(self.layout, keys=UDP_BUFFER_KEYS).items()
        }
        targets = {}
        for key in UDP_BUFFER_KEYS:
            effective = min(current[key], boot.get(key, 0))
            if effective >= UDP_BUFFER_SIZE:
                targets[key] = effective
        return targets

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

    def udp_buffer_check(self, targets: dict[str, int] | None = None) -> tuple[dict[str, str], str]:
        """The limits to set, never lowering an existing one, or why there are none."""
        if targets is not None and not targets:
            return {}, ""
        desired = (
            {key: max(UDP_BUFFER_SIZE, targets.get(key, UDP_BUFFER_SIZE)) for key in UDP_BUFFER_KEYS}
            if targets is not None
            else {key: UDP_BUFFER_SIZE for key in UDP_BUFFER_KEYS}
        )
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
        if all(
            current[key] >= limit and boot.get(key, 0) >= limit
            for key, limit in desired.items()
        ):
            return {}, "UDP 缓冲区上限已足够，保持不变。"
        container = detect_container(self.runner)
        if container:
            return {}, f"容器环境（{container}）的内核参数归宿主机管，跳过 UDP 缓冲区。"
        return {
            key: str(max(limit, current[key], boot.get(key, 0)))
            for key, limit in desired.items()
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
        port_policy = plan.port_policy
        sources = {change.path.resolve(): change.source for change in plan.files}
        validation_file = stage / "validate.json"
        validation_file.write_bytes(json_bytes(rewrite_refs(plan.config, service.base_dir, sources)))
        self.command_check(binary, validation_file, service)
        say("临时配置检查通过。")
        if confirm is not None and not confirm():
            raise InstallError("已取消，原配置未修改。")
        ufw = ""
        if port_policy is not None and port_policy.enabled and port_policy.rules:
            self.check_ssh_safety(port_policy.rules)
            ufw = self.check_firewall_conflicts()
            if not port_policy.nft:
                try:
                    with self.signals.deferred():
                        port_policy.nft = self.ensure_nft()
                except InstallError as error:
                    self.signals.checkpoint()
                    raise InstallError(f"端口放行要用的 nftables 用不了，原配置未修改：{error}") from error
                self.signals.checkpoint()
        elif port_policy is not None and not port_policy.nft:
            port_policy.nft = shutil.which("nft") or ""

        changes: list[Change] = []
        if port_policy is not None:
            changes.extend(self.port_policy_changes(port_policy, stage))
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
        address_stage = stage / "auto-proxy-address"
        address_stage.write_text((plan.address + "\n") if plan.address else "", encoding="utf-8")
        changes.append(Change(self.layout.address_file(service), address_stage))
        host_info = plan.host_info or self.load_host_info(service)
        if plan.address and (plan.host_info is None or not host_info.ip):
            host_info = replace(host_info, ip=plan.address)
        host_stage = stage / "auto-proxy-host.json"
        host_stage.write_bytes(json_bytes(host_info.to_dict()))
        changes.append(Change(self.layout.host_file(service), host_stage))
        if self.layout.legacy_report.is_file() and not self.layout.legacy_report.is_symlink():
            changes.append(Change(self.layout.legacy_report, None))
        report_text = ""
        if show_report:
            keys = self.reality_keys(plan.config)
            report_text = render_report(
                plan.address or "<公网地址>", plan.config, service.base_dir, keys, sources
            )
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
        touched_firewall = False
        enabling_attempted = False
        ufw_off = ""
        # From here on nothing waits for the terminal; signals wait for a checkpoint.
        with self.signals.deferred():
            try:
                if (
                    port_policy is not None
                    and not (port_policy.enabled and port_policy.rules)
                    and (self.layout.firewall_unit.exists() or self.layout.firewall_unit.is_symlink())
                ):
                    touched_firewall = True
                    self.runner.run(["systemctl", "disable", "--now", FIREWALL_SERVICE], check=False)
                transaction.apply(changes)
                self.command_check(service.binary, service.config, service)
                self.signals.checkpoint()
                if plan.udp_buffer:
                    self.apply_udp_buffer(transaction, stage, plan.udp_buffer)
                self.runner.run(["systemctl", "daemon-reload"])
                if port_policy is not None:
                    touched_firewall = True
                    if port_policy.enabled and port_policy.rules:
                        if ufw:
                            self.runner.run([ufw, "disable"])
                            ufw_off = ufw
                        self.runner.run([port_policy.nft, "-f", str(self.layout.port_allow)])
                        self.runner.run(["systemctl", "enable", "--now", FIREWALL_SERVICE])
                    else:
                        if port_policy.nft:
                            listing = self.runner.run(
                                [port_policy.nft, "list", "table", "inet", NFT_TABLE], check=False
                            )
                            if listing.returncode == 0:
                                self.runner.run([port_policy.nft, "delete", "table", "inet", NFT_TABLE])
                    self.sync_port_firewall(port_policy)
                touched_service = True
                self.runner.run(["systemctl", "restart", SERVICE])
                self.wait_ready(service, ports)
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
                    transaction,
                    service,
                    port_policy,
                    touched_service,
                    touched_firewall,
                    enabling_attempted,
                    ufw_off,
                )
                if failures:
                    raise InstallError(
                        f"{error}\n回滚未完整完成，备份位于 {transaction.backup}\n"
                        + "\n".join(failures)
                    ) from error
                raise InstallError(
                    f"{error}\n已回滚本次部署变更；备份位于 {transaction.backup}"
                ) from error
            if port_policy is not None:
                if port_policy.enabled and port_policy.rules:
                    summary = "；".join(
                        f"{r.label()}->{format_port_scope(r.networks)}" for r in port_policy.rules
                    )
                    say(f"端口放行已生效：{summary}")
                elif port_policy.existed:
                    say("已关闭端口放行防火墙。")
            if ufw_off:
                say("已关闭 ufw，入站改由端口放行接管。")
            for port in opened:
                say(
                    f"VLESS+REALITY 直连已开启：TCP {port}；"
                    f"若启用了端口放行或云安全组，请确认已放行 TCP {port}。"
                )
            if plan.bbr:
                self.apply_bbr(transaction, stage)
            started = f"，sing-box {SING_BOX_VERSION} 已设置开机自启" if not service.exists else ""
            say(f"\n{title}完成{started}。备份：{transaction.backup}")
            if report_text:
                say("\n" + report_text)
        return transaction.backup

    def open_host(self, require: bool = False) -> tuple[Service, dict]:
        """The sing-box service and its config, checked before a menu action changes them."""
        service = discover_service(self.runner, self.layout)
        check_unmanaged_processes(service, self.layout.at("/proc"))
        if service.active and not service.config.is_file():
            raise InstallError("正在运行的服务配置文件缺失，无法安全保留现有配置。")
        if require and not service.config.is_file():
            raise InstallError("还没有安装，请先安装 HY2 / VLESS+REALITY 或导入配置。")
        return service, load_config(service.config)

    def known_address(self, service: Service | None = None, *, required: bool = False) -> str:
        """The host's saved public address; ask only when `required` and missing."""
        saved = self.saved_address(service)
        if saved or not required:
            return saved
        return self.address(None)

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
        address = self.address(self.saved_address(service) or None)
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
            plan = Deployment(
                config=config,
                address=address,
                files=files,
                udp_buffer=udp_buffer,
                watched=watched,
            )
            self.deploy(
                plan, service, binary, stage, title="HY2 安装" if index is None else "HY2 配置"
            )
        self.sync_inbound_port_allow("udp", inbound["listen_port"])

    def remove_hy2(self, architecture: str) -> None:
        service, config = self.open_host(require=True)
        inbound, index = choose_inbound(config, self.prompt)
        if index is None:
            raise InstallError("没有 HY2 入站。")
        label, port = inbound_label(inbound, index), inbound.get("listen_port", "?")
        if not self.prompt.confirm(f"删除 HY2 入站 {label}（UDP {port}）？下游或中转会连不上这台机器", False):
            say("没有删除。")
            return
        config = remove_inbounds(config, {index})
        plan = Deployment(config=config, address=self.known_address(service))
        self.redeploy(service, architecture, plan, title="HY2 删除", show_report=False)

    def install_reality(self, architecture: str) -> None:
        """Install the VLESS+REALITY inbound clients reach this host on directly, or reconfigure it."""
        service, config = self.open_host()
        inbound, index = choose_reality(config, self.prompt)
        inbound["listen_port"] = self.ask_port(
            "VLESS+REALITY TCP 端口", inbound.get("listen_port", 443), "tcp", service
        )
        self.reality_target(inbound, None)
        address = self.address(self.saved_address(service) or None)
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
        self.sync_inbound_port_allow("tcp", inbound["listen_port"])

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
        plan = Deployment(config=config, address=self.known_address(service), removals=removals)
        self.redeploy(service, architecture, plan, title="VLESS+REALITY 关闭", show_report=False)

    def _pick_managed_inbound(self, config: dict, kind: str) -> tuple[dict, int]:
        if kind == "hysteria2":
            inbound, index = choose_inbound(config, self.prompt)
            if index is None:
                raise InstallError("还没有安装 HY2 入站，请先安装 HY2。")
            return inbound, index
        inbound, index = choose_reality(config, self.prompt)
        if index is None:
            raise InstallError("还没有安装 VLESS+REALITY 入站，请先安装 VLESS+REALITY。")
        return inbound, index

    def manage_users(self, kind: str, architecture: str) -> None:
        service, config = self.open_host(require=True)
        inbound, index = self._pick_managed_inbound(config, kind)
        tag = inbound.get("tag") or unique_tag(
            config, "in-hy2-relay" if kind == "hysteria2" else VLESS_TAG
        )
        inbound["tag"] = tag
        users = inbound.setdefault("users", [])
        if not isinstance(users, list) or any(not isinstance(u, dict) for u in users):
            raise InstallError("入站 users 格式无法识别。")
        routes = user_outbound_map(config, tag)
        say(f"\n入站 {tag} 当前接入用户：")
        for idx, user in enumerate(users, 1):
            uname = user.get("name") or f"用户{idx}"
            out_tag = routes.get(uname, routes.get("*", "out-direct"))
            say(f"  {idx}. {uname}  ->  {out_tag}")
        say("")
        action = self.prompt.choose(
            "选择用户操作：",
            ["新增接入用户", "重置指定用户凭据", "删除指定用户", "返回菜单"],
        )
        if action == 3:
            return
        if action == 0:
            while True:
                name = self.prompt.ask("新用户名（如 Google-Relay / Mobile）").strip()
                if not name or any(ord(c) < 32 or ord(c) == 127 for c in name):
                    say("用户名不能为空或包含控制字符。")
                    continue
                if any(u.get("name") == name for u in users):
                    say(f"用户 {name} 已存在。")
                    continue
                break
            if kind == "hysteria2":
                custom = self.prompt.ask("连接密码（留空则自动生成 64 位随机密钥）", "")
                if any(ord(c) < 32 or ord(c) == 127 for c in custom):
                    raise InstallError("密码不能包含控制字符。")
                users.append({"name": name, "password": custom or secrets.token_hex(32)})
            else:
                users.append({"name": name, "flow": VLESS_FLOW, "uuid": str(uuid.uuid4())})
            title = f"新增用户 {name}"
        elif action == 1:
            if not users:
                raise InstallError("当前入站没有用户。")
            pick = self.prompt.choose(
                "选择要重置凭据的用户：",
                [str(u.get("name") or f"用户 {i + 1}") for i, u in enumerate(users)],
            )
            uname = users[pick].get("name") or f"用户 {pick + 1}"
            if not self.prompt.confirm(f"确认重置 {uname} 的连接凭据？原客户端需同步更新", False):
                say("已取消。")
                return
            if kind == "hysteria2":
                users[pick]["password"] = secrets.token_hex(32)
            else:
                users[pick]["uuid"] = str(uuid.uuid4())
                users[pick].setdefault("flow", VLESS_FLOW)
            title = f"重置凭据 {uname}"
        else:
            if len(users) <= 1:
                raise InstallError("这是最后一个接入用户；若要停用入站请直接删除入站。")
            pick = self.prompt.choose(
                "选择要删除的用户：",
                [str(u.get("name") or f"用户 {i + 1}") for i, u in enumerate(users)],
            )
            uname = users[pick].get("name") or ""
            if not self.prompt.confirm(f"确认删除用户 {uname or pick + 1}？", False):
                say("已取消。")
                return
            users.pop(pick)
            if uname:
                remove_user_from_routes(config, tag, uname)
            title = f"删除用户 {uname or pick + 1}"

        config["inbounds"][index] = inbound
        plan = Deployment(config=config, address=self.known_address(service))
        self.redeploy(service, architecture, plan, title=title)

    def configure_inbound_route(self, kind: str, architecture: str) -> None:
        service, config = self.open_host(require=True)
        inbound, index = self._pick_managed_inbound(config, kind)
        tag = inbound.get("tag")
        if not tag:
            tag = unique_tag(config, "in-hy2-relay" if kind == "hysteria2" else VLESS_TAG)
            inbound["tag"] = tag
            config["inbounds"][index] = inbound
        upstreams = list_upstream_outbounds(config)
        if not upstreams:
            raise InstallError("还没有导入任何上游出站，请先在「导入上游信息」中添加上游。")
        users = [u for u in inbound.get("users") or [] if isinstance(u, dict) and u.get("name")]
        routes = user_outbound_map(config, tag)
        target_users: list[str] | None = None
        if len(users) == 1:
            uname = users[0]["name"]
            cur = routes.get(uname, routes.get("*", "out-direct"))
            say(f"当前用户 {uname} 出口：{cur}")
            scope = self.prompt.choose(
                "选择配置粒度：",
                [f"仅用户 {uname}", "整条入站（包含后续新增用户）"],
            )
            target_users = [uname] if scope == 0 else None
        elif len(users) > 1:
            choices = [
                f"用户 {u['name']}（当前：{routes.get(u['name'], routes.get('*', 'out-direct'))}）"
                for u in users
            ] + ["全部用户（整条入站统一出口）"]
            pick = self.prompt.choose("选择要设置转发出口的用户：", choices)
            target_users = [users[pick]["name"]] if pick < len(users) else None

        out_choices = ["out-direct（本机直出）"] + [outbound_summary(o) for o in upstreams]
        out_pick = self.prompt.choose("选择目标转发出口：", out_choices)
        target_tag = "out-direct" if out_pick == 0 else upstreams[out_pick - 1]["tag"]
        if not set_user_outbound_route(config, tag, target_users, target_tag):
            say("转发出口没有变化。")
            return
        plan = Deployment(config=config, address=self.known_address(service))
        self.redeploy(service, architecture, plan, title="转发出口配置", show_report=False)

    def configure_bbr(self, architecture: str) -> None:
        possible, reason, conflicts = self.bbr_check()
        if not possible:
            say(reason)
            return
        if conflicts:
            say("现有配置里设了别的值，开启后会被覆盖：\n" + "\n".join(conflicts))
        if not self.prompt.confirm("开启系统 TCP BBR？", not conflicts):
            return
        with tempfile.TemporaryDirectory(prefix="auto-proxy-bbr-") as directory:
            stage = Path(directory)
            service = Service(False, self.layout.binary, self.layout.config, self.layout.root, self.layout.root)
            transaction = Transaction(self.layout.backups, service)
            transaction.prepare([], [])
            self.apply_bbr(transaction, stage)
            transaction.status = "committed"
            with contextlib.suppress(OSError):
                transaction.manifest()

    def configure_udp_buffer(self, architecture: str) -> None:
        settings, reason = self.udp_buffer_check()
        if not settings:
            say(reason)
            return
        if not self.prompt.confirm("调大 UDP 缓冲区上限？HY2 走 QUIC，系统默认 208KB 会限制吞吐"):
            return
        with tempfile.TemporaryDirectory(prefix="auto-proxy-udp-") as directory:
            stage = Path(directory)
            service = Service(False, self.layout.binary, self.layout.config, self.layout.root, self.layout.root)
            transaction = Transaction(self.layout.backups, service)
            transaction.prepare([], [])
            self.apply_udp_buffer(transaction, stage, settings)
            transaction.status = "committed"
            with contextlib.suppress(OSError):
                transaction.manifest()

    def port_allow_add(self) -> None:
        service = discover_service(self.runner, self.layout)
        config = load_config(service.config) if service.config.is_file() else None
        enabled, rules, _ = self.load_port_policy(config)
        say("当前端口放行条目：")
        for rule in rules:
            say(f"  - {rule.label()} -> {format_port_scope(rule.networks)}")
        while True:
            ans = self.prompt.ask("输入要放行的端口号（1～65535）")
            try:
                port = validate_port(ans)
                break
            except InstallError as error:
                say(error)
        proto_choice = self.prompt.choose("选择协议：", ["TCP", "UDP", "TCP + UDP"])
        protos = ["tcp"] if proto_choice == 0 else ["udp"] if proto_choice == 1 else ["tcp", "udp"]
        scope_choice = self.prompt.choose("选择来源 IP 放行范围：", ["全部放行（任何 IP）", "仅放行指定 IP / 网段"])
        networks: list = []
        if scope_choice == 1:
            while True:
                raw = self.prompt.ask("输入放行的 IP 或网段（多个用逗号或空格隔开）")
                try:
                    networks = parse_networks(raw)
                    break
                except InstallError as error:
                    say(error)
        updated = [r for r in rules if not (r.port == port and r.proto in protos)]
        for proto in protos:
            updated.append(PortRule(proto, port, networks))
        updated = normalize_port_rules(updated)
        self.apply_port_policy(
            PortPolicy(True, updated, existed=enabled, nft=shutil.which("nft") or ""),
            title="新增端口放行",
        )

    def port_allow_edit(self) -> None:
        service = discover_service(self.runner, self.layout)
        config = load_config(service.config) if service.config.is_file() else None
        enabled, rules, _ = self.load_port_policy(config)
        if not rules:
            raise InstallError("当前没有任何端口条目，请先新增端口。")
        pick = self.prompt.choose(
            "选择要管理的端口条目：",
            [f"{r.label()} -> {format_port_scope(r.networks)}" for r in rules] + ["返回菜单"],
        )
        if pick == len(rules):
            return
        target = rules[pick]
        op = self.prompt.choose(
            f"管理 {target.label()}（当前：{format_port_scope(target.networks)}）：",
            [
                "设为全部放行（任何 IP）",
                "重新设置允许的 IP / 网段列表",
                "追加允许的 IP / 网段",
                "从允许列表移除 IP / 网段",
                "删除该端口条目",
                "返回",
            ],
        )
        if op == 5:
            return
        updated = [r for idx, r in enumerate(rules) if idx != pick]
        if op == 0:
            updated.append(PortRule(target.proto, target.port, []))
        elif op == 1:
            while True:
                raw = self.prompt.ask(
                    "输入放行的 IP 或网段（多个用逗号或空格隔开）",
                    format_networks(target.networks),
                )
                try:
                    updated.append(PortRule(target.proto, target.port, parse_networks(raw)))
                    break
                except InstallError as error:
                    say(error)
        elif op == 2:
            while True:
                raw = self.prompt.ask("输入要追加放行的 IP 或网段")
                try:
                    added = parse_networks(raw)
                    break
                except InstallError as error:
                    say(error)
            updated.append(PortRule(target.proto, target.port, [*target.networks, *added]))
        elif op == 3:
            if not target.networks:
                raise InstallError("当前为全部放行，没有可单独移除的 IP；请先重设指定 IP。")
            while True:
                raw = self.prompt.ask(
                    f"输入要移除的 IP 或网段（当前：{format_networks(target.networks)}）"
                )
                try:
                    to_drop = set(network_list(parse_networks(raw)))
                    break
                except InstallError as error:
                    say(error)
            kept = [n for n in target.networks if format_networks([n]) not in to_drop]
            if not kept:
                raise InstallError("不能把指定 IP 全部删空；要移除端口请选「删除该端口条目」。")
            updated.append(PortRule(target.proto, target.port, kept))
        else:
            if not self.prompt.confirm(f"确认从放行列表中删除 {target.label()}？", False):
                say("已取消。")
                return
        updated = normalize_port_rules(updated)
        if not updated:
            raise InstallError("不能删除最后一个端口；如需关闭拦截请选「关闭端口放行」。")
        self.apply_port_policy(
            PortPolicy(True, updated, existed=enabled, nft=shutil.which("nft") or ""),
            title="更新端口放行",
        )

    def port_allow_toggle(self) -> None:
        service = discover_service(self.runner, self.layout)
        config = load_config(service.config) if service.config.is_file() else None
        enabled, rules, _ = self.load_port_policy(config)
        if enabled:
            if not self.prompt.confirm("关闭端口放行防火墙并移除拦截规则？所有监听端口将对外开放", False):
                say("已取消。")
                return
            self.apply_port_policy(
                PortPolicy(False, [], existed=True, nft=shutil.which("nft") or ""),
                title="关闭端口放行",
            )
            return
        say("将按以下默认/已有列表启用端口放行（未列入的入站端口将被拦截）：")
        for rule in rules:
            say(f"  - {rule.label()} -> {format_port_scope(rule.networks)}")
        if not self.prompt.confirm("确认启用端口放行防火墙？", True):
            return
        self.apply_port_policy(
            PortPolicy(True, rules, existed=False, nft=shutil.which("nft") or ""),
            title="启用端口放行",
        )

    def build_bundle(
        self, service: Service, warn=say
    ) -> tuple[dict, dict[str, bytes]]:
        """Export a v2 directory bundle: node.json manifest plus native files."""
        if not service.config.is_file():
            raise InstallError(
                f"没有找到 sing-box 配置 {service.config}，"
                "请先安装 HY2 / VLESS+REALITY 或导入节点信息。"
            )
        config = load_config(service.config)
        entries: dict[str, bytes] = {"config.json": json_bytes(config)}

        keys = self.reality_keys(config)
        reality_meta = build_reality_meta(config, keys)
        reality_ref = None
        if reality_meta:
            entries["reality.json"] = json_bytes(reality_meta)
            reality_ref = "./reality.json"

        ports_ref = None
        whitelist_ref = None
        kind_ref, port_bytes = self.current_port_allow_bytes(warn)
        if kind_ref == "./port-allow.nft" and port_bytes is not None:
            entries["port-allow.nft"] = port_bytes
            ports_ref = "./port-allow.nft"
        elif kind_ref == "./hy2-whitelist.nft" and port_bytes is not None:
            entries["hy2-whitelist.nft"] = port_bytes
            whitelist_ref = "./hy2-whitelist.nft"

        sysctl_text = self.current_sysctl_text()
        sysctl_ref = None
        if sysctl_text is not None:
            entries["sysctl.conf"] = sysctl_text.encode()
            sysctl_ref = "./sysctl.conf"

        used = set(RESERVED_BUNDLE_NAMES)
        files_map: dict[str, str] = {}
        for index, ref in enumerate(credential_refs(config)):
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
                data = path.read_bytes()
            except OSError as error:
                raise InstallError(f"无法读取 {ref}：{error}") from error
            candidate = Path(ref).name
            if not re.fullmatch(r"[A-Za-z0-9._-]+", candidate) or candidate in (".", ".."):
                candidate = "credential"
            if candidate in used:
                candidate = f"file-{index}-{candidate}"
                while candidate in used:
                    candidate = f"extra-{candidate}"
            used.add(candidate)
            files_map[ref] = f"./{candidate}"
            entries[candidate] = data

        host_info = self.load_host_info(service)
        address = host_info.ip or self.saved_address(service)
        if not address:
            warn("注意：本机还没有记录公网地址，address 留空，导入时再填。")

        manifest: dict = {
            "format": PROFILE_FORMAT,
            "version": PROFILE_VERSION,
            "exported_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "sing_box_version": binary_version(service.binary, self.runner) or "",
            "address": address,
            "host": host_info.to_dict(),
            "config": "./config.json",
            "reality": reality_ref,
            "ports": ports_ref,
            "sysctl": sysctl_ref,
            "files": files_map,
        }
        if whitelist_ref is not None:
            manifest["whitelist"] = whitelist_ref
        entries["node.json"] = json_bytes(manifest)
        return manifest, entries

    def current_bundle_view(self, service: Service, warn=say) -> tuple[dict, Profile]:
        """Current host state as a normalized bundle view and Profile using persistent tuning."""
        manifest, entries = self.build_bundle(service, warn=warn)
        view, profile = parse_bundle(
            manifest, lambda rel, _: entries[validate_rel_path(rel, "node.json")]
        )
        profile.bbr = self.bbr_enabled()
        profile.udp_targets = self.current_udp_targets()
        return view, profile

    def check_public_keys(self, profile: Profile) -> None:
        """reality.json stores derived keys, so verify they match config's private keys."""
        keys = self.reality_keys(profile.config)
        for label, value in profile.public_keys.items():
            if label not in keys:
                say(f"reality.json 里的 {label} 不是 REALITY 入站，已忽略。")
            elif value != keys[label]:
                raise InstallError(
                    f"reality.json 里 {label} 的公钥和 config.json 的私钥对不上；"
                    "换了私钥就删掉这项或更新公钥。"
                )

    def profile_address(self, saved: str, *, compare: bool) -> str:
        """The public address to record; an import onto a new host asks for its own."""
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

        existed_fw = any(
            p.exists() or p.is_symlink()
            for p in (
                self.layout.port_allow,
                self.layout.firewall_unit,
                self.layout.whitelist,
                self.layout.whitelist_dropin,
            )
        )
        port_policy: PortPolicy | None = None
        if profile.ports_present:
            if profile.port_rules:
                port_policy = PortPolicy(
                    True, profile.port_rules, existed=existed_fw, nft=shutil.which("nft") or ""
                )
            else:
                port_policy = PortPolicy(
                    False, [], existed=existed_fw, nft=(shutil.which("nft") or "") if existed_fw else ""
                )
        elif profile.whitelist is not None:
            tag, networks = profile.whitelist
            hy2_p = hy2_port(config, tag)
            migrated = [
                r
                for r in self.default_port_rules(config)
                if not (r.proto == "udp" and r.port == hy2_p)
            ]
            migrated.append(PortRule("udp", hy2_p, networks))
            port_policy = PortPolicy(
                True,
                normalize_port_rules(migrated),
                existed=existed_fw,
                nft=shutil.which("nft") or "",
            )

        bbr = False
        if profile.bbr:
            bbr, reason, conflicts = self.bbr_check()
            if not bbr:
                say(reason)
            elif conflicts:
                say("现有配置里设了别的值，开启 BBR 后会被覆盖：\n" + "\n".join(conflicts))
        udp_buffer: dict = {}
        if profile.udp_targets:
            udp_buffer, reason = self.udp_buffer_check(profile.udp_targets)
            if not udp_buffer and reason:
                say(reason)
        address = self.profile_address(profile.address, compare=compare_address)
        local_host = self.load_host_info(service)
        host_info = replace(local_host, ip=address or local_host.ip)
        if not compare_address and profile.host:
            host_info = replace(
                host_info,
                ip=profile.host.ip or address or host_info.ip,
                user=profile.host.user or host_info.user,
                ssh_port=profile.host.ssh_port or host_info.ssh_port,
            )
        return Deployment(
            config=config,
            address=address,
            files=files,
            port_policy=port_policy,
            host_info=host_info,
            udp_buffer=udp_buffer,
            bbr=bbr,
        )

    def apply_profile(
        self,
        view: dict,
        profile: Profile,
        architecture: str,
        *,
        title: str,
        baseline: dict | None,
        compare_address: bool = True,
        show_report: bool = True,
    ) -> Path:
        """Deploy a checked bundle: check it all, show what changes, confirm, then deploy."""
        service = discover_service(self.runner, self.layout)
        check_unmanaged_processes(service, self.layout.at("/proc"))
        if service.active and not service.config.is_file():
            raise InstallError("正在运行的服务配置文件缺失，无法安全替换现有配置。")
        with tempfile.TemporaryDirectory(prefix="auto-proxy-") as directory:
            stage = Path(directory)
            plan = self.plan_profile(profile, service, stage, compare_address=compare_address)
            binary = prepare_binary(self.runner, service, architecture, stage)
            final = dict(view, address=plan.address)

            def confirm() -> bool:
                say("\n将要部署：")
                for line in describe_plan(plan, profile):
                    say(f"  {line}")
                if baseline is not None:
                    changes = describe_changes(baseline, final)
                    if changes:
                        say("\n和本机现在的配置相比：")
                    elif plan.bbr or plan.udp_buffer:
                        say("\n和本机现在的配置相比，config 和文件都没有变化（仅应用系统调优）。")
                    else:
                        say("\n和本机现在的配置相比，config 和文件都没有变化。")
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
        host_info = self.load_host_info(service)
        if not service.config.is_file():
            say(
                f"sing-box：{version or '未安装'}，还没有配置。"
                "请先安装 HY2 / VLESS+REALITY 或导入节点信息。"
            )
            return
        config = load_config(service.config)
        if service.exists:
            state = "运行中" if service.active else "未运行"
            autostart = "已设开机自启" if service.enabled == "enabled" else "未设开机自启"
            say(f"sing-box：{version or '版本未知'}，{state}，{autostart}")
        else:
            say(f"sing-box：{version or '未安装'}，没有 {SERVICE}")
        address = host_info.ip or self.saved_address(service)
        enabled_fw, rules, _ = self.load_port_policy(config)
        fw_desc = (
            "；".join(f"{r.label()}->{format_port_scope(r.networks)}" for r in rules)
            if enabled_fw
            else "未启用"
        )
        say(f"配置文件：{service.config}")
        say(
            f"主机信息：{address or '未记录'} / 用户 {host_info.user} / "
            f"SSH {host_info.ssh_port} / {host_info.arch}"
        )
        say(f"端口放行：{fw_desc}")
        say(
            f"TCP BBR：{'已开启' if self.bbr_enabled() else '未开启'}；"
            f"UDP 缓冲区：{'已调大' if self.udp_buffer_enabled() else '系统默认'}\n"
        )
        keys = self.reality_keys(config)
        say(render_report(address or "<公网地址>", config, service.base_dir, keys))
        say("私钥不在这里显示；需要完整配置文件请用「配置导出 -> 全部导出」。")

    def export_dir(self, path: Path, *, force: bool) -> Path:
        _, entries = self.build_bundle(discover_service(self.runner, self.layout))
        target = write_export_dir(path, entries, force=force, owner=sudo_owner())
        say(f"全部配置已导出到 {target}（权限 0600，含 host 信息、私钥与密码），注意保管。")
        return target

    def export_downstream_dir(
        self,
        path: Path,
        *,
        force: bool,
        selected: tuple[int, int] | None = None,
        address: str | None = None,
    ) -> Path:
        service = discover_service(self.runner, self.layout)
        if not service.config.is_file():
            raise InstallError("还没有 sing-box 配置文件，无法导出下游对接信息。")
        config = load_config(service.config)
        if address is not None:
            real_address = validate_name(address) if address else ""
        else:
            real_address = self.saved_address(service) or self.detect_address() or ""
        display_address = real_address or "<公网地址>"
        keys = self.reality_keys(config)
        filtered = copy.deepcopy(config)
        if selected is not None:
            in_idx, user_idx = selected
            kept_inbounds = []
            for idx, inbound in enumerate(filtered.get("inbounds", [])):
                if idx != in_idx:
                    continue
                cloned = copy.deepcopy(inbound)
                users = cloned.get("users") or []
                if isinstance(users, list) and 0 <= user_idx < len(users):
                    cloned["users"] = [users[user_idx]]
                kept_inbounds.append(cloned)
            filtered["inbounds"] = kept_inbounds

        entries: dict[str, bytes] = {}
        used = {"downstream.json", "connect-info.md"}
        hy2_items: list[dict] = []
        reality_items: list[dict] = []
        for idx, inbound in enumerate(filtered.get("inbounds", [])):
            kind = inbound.get("type")
            if kind == "hysteria2":
                tls = inbound.get("tls") if isinstance(inbound.get("tls"), dict) else {}
                cert_pem = report_certificate(inbound, service.base_dir, {})
                cert_ref = None
                if cert_pem:
                    base_stem = re.sub(r"[^A-Za-z0-9._-]+", "-", inbound.get("tag") or "hy2").strip("-")
                    fname = "hy2.crt" if "hy2.crt" not in used else f"{base_stem or 'hy2'}-{idx}.crt"
                    while fname in used:
                        fname = f"cert-{idx}-{fname}"
                    used.add(fname)
                    entries[fname] = cert_pem.encode("utf-8")
                    cert_ref = f"./{fname}"
                users = [
                    {"name": u.get("name") or "", "password": u.get("password") or ""}
                    for u in inbound.get("users") or []
                    if isinstance(u, dict)
                ]
                hy2_items.append(
                    {
                        "tag": inbound.get("tag") or "",
                        "port": inbound.get("listen_port"),
                        "server_name": tls.get("server_name") or "hy2.internal",
                        "alpn": tls.get("alpn") or [],
                        "obfs": inbound.get("obfs") or {},
                        "cert_file": cert_ref,
                        "users": users,
                    }
                )
            elif is_reality(inbound):
                label = inbound_label(inbound, idx)
                tls = inbound.get("tls") or {}
                short_ids = (tls.get("reality") or {}).get("short_id") or [""]
                if isinstance(short_ids, str):
                    short_ids = [short_ids]
                users = [
                    {
                        "name": u.get("name") or VLESS_USER,
                        "uuid": u.get("uuid") or "",
                        "flow": u.get("flow") or "",
                    }
                    for u in inbound.get("users") or []
                    if isinstance(u, dict)
                ]
                reality_items.append(
                    {
                        "tag": label,
                        "port": inbound.get("listen_port"),
                        "server_name": tls.get("server_name") or "",
                        "public_key": keys.get(label, ""),
                        "short_id": [str(item) for item in short_ids],
                        "users": users,
                    }
                )

        if not hy2_items and not reality_items:
            raise InstallError("配置里没有 HY2 或 VLESS+REALITY 入站可导出。")

        manifest = {
            "format": DOWNSTREAM_FORMAT,
            "version": DOWNSTREAM_VERSION,
            "exported_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "address": real_address,
            "hy2": hy2_items,
            "reality": reality_items,
        }
        entries["downstream.json"] = json_bytes(manifest)
        entries["connect-info.md"] = render_report(
            display_address, filtered, service.base_dir, keys
        ).encode("utf-8")
        target = write_export_dir(path, entries, force=force, owner=sudo_owner())
        say(f"下游对接配置已导出到 {target}（不含任何服务端私钥）。")
        return target

    def export_all_prompt(self) -> None:
        path = Path(self.prompt.ask("全部导出到目录", "node"))
        if path.is_symlink() or (path.exists() and not path.is_dir()):
            raise InstallError(f"{path} 已存在且不是目录，请给出导出目录路径。")
        force = path.is_dir() and any(path.iterdir())
        if force and not self.prompt.confirm(f"目录 {path} 已存在，覆盖里面的导出文件？", False):
            say("没有导出。")
            return
        self.export_dir(path, force=True)

    def export_downstream_prompt(self) -> None:
        service = discover_service(self.runner, self.layout)
        if not service.config.is_file():
            raise InstallError("还没有安装 sing-box 配置，无法导出下游信息。")
        config = load_config(service.config)
        user_entries: list[tuple[int, int, str]] = []
        for idx, inbound in enumerate(config.get("inbounds", [])):
            kind = inbound.get("type")
            if kind != "hysteria2" and not is_reality(inbound):
                continue
            tag = inbound_label(inbound, idx)
            proto = "HY2" if kind == "hysteria2" else "REALITY"
            for u_idx, user in enumerate(inbound.get("users") or []):
                if isinstance(user, dict):
                    uname = user.get("name") or f"用户{u_idx + 1}"
                    user_entries.append((idx, u_idx, f"{proto} {tag} / {uname}"))
        selected: tuple[int, int] | None = None
        if len(user_entries) > 1:
            pick = self.prompt.choose(
                "选择下游导出范围：",
                ["导出全部入站与用户", *[label for _, _, label in user_entries]],
            )
            if pick > 0:
                in_idx, u_idx, _ = user_entries[pick - 1]
                selected = (in_idx, u_idx)
        path = Path(self.prompt.ask("下游配置导出到目录", "downstream"))
        if path.is_symlink() or (path.exists() and not path.is_dir()):
            raise InstallError(f"{path} 已存在且不是目录，请给出导出目录路径。")
        force = path.is_dir() and any(path.iterdir())
        if force and not self.prompt.confirm(f"目录 {path} 已存在，覆盖里面的导出文件？", False):
            say("没有导出。")
            return
        addr = self.saved_address(service)
        if not addr:
            addr = self.address(None)
        target = self.export_downstream_dir(path, force=True, selected=selected, address=addr)
        if self.prompt.confirm("在终端顺便打印 connect-info.md 内容？", True):
            say("\n" + (target / "connect-info.md").read_text(encoding="utf-8"))

    def _stage_and_deploy_upstream(
        self,
        service: Service,
        config: dict,
        outbound: dict,
        cert_bytes: bytes | None,
        architecture: str,
        *,
        title: str,
    ) -> None:
        tag = outbound["tag"]
        existing_tags = [
            item.get("tag") for item in config.get("outbounds") or [] if isinstance(item, dict)
        ]
        while tag in existing_tags:
            if self.prompt.confirm(f"出站 {tag} 已存在，直接覆盖它？选 n 换一个 tag", False):
                break
            tag = self.prompt.ask("输入新的出站 tag", f"{tag}-2").strip()
            if not tag or tag in ("out-direct", "direct", "block", "dns"):
                raise InstallError("出站 tag 不能为空或与内置出站冲突。")
        outbound["tag"] = tag

        files: list[Change] = []
        with tempfile.TemporaryDirectory(prefix="auto-proxy-up-") as directory:
            stage = Path(directory)
            if cert_bytes is not None:
                cert_name = re.sub(r"[^A-Za-z0-9._-]+", "-", tag).strip("-") or "upstream"
                cert_target = service.config.parent / f"{cert_name}.crt"
                if cert_target.is_symlink() or cert_target.is_dir():
                    raise InstallError(f"证书目标路径冲突：{cert_target}")
                cert_src = stage / "upstream.crt"
                cert_src.write_bytes(cert_bytes)
                current = cert_target.read_bytes() if cert_target.is_file() else None
                if current != cert_bytes:
                    files.append(Change(cert_target, cert_src, 0o600, service.uid, service.gid))
                outbound.setdefault("tls", {})["certificate_path"] = str(cert_target)

            outbounds = config.setdefault("outbounds", [])
            replaced = False
            for idx, item in enumerate(outbounds):
                if isinstance(item, dict) and item.get("tag") == tag:
                    outbounds[idx] = outbound
                    replaced = True
                    break
            if not replaced:
                outbounds.append(outbound)

            # Optionally wire an existing inbound/user to this newly imported upstream right away.
            routable = [
                (idx, inb)
                for idx, inb in enumerate(config.get("inbounds", []))
                if inb.get("type") == "hysteria2" or is_reality(inb)
            ]
            if routable and self.prompt.confirm(f"顺便将本机某个入站或用户绑定到上游 {tag}？", False):
                inb_choice = self.prompt.choose(
                    "选择要绑定的入站：",
                    [f"{inbound_label(inb, i)} ({inb.get('type')})" for i, inb in routable],
                )
                _, chosen_inb = routable[inb_choice]
                inb_tag = chosen_inb.get("tag")
                users = [
                    u["name"]
                    for u in chosen_inb.get("users") or []
                    if isinstance(u, dict) and u.get("name")
                ]
                target_users: list[str] | None = None
                if users:
                    u_pick = self.prompt.choose(
                        f"选择 {inb_tag} 下要转发到 {tag} 的用户：",
                        [*users, "全部用户（整条入站）"],
                    )
                    if u_pick < len(users):
                        target_users = [users[u_pick]]
                if inb_tag:
                    set_user_outbound_route(config, inb_tag, target_users, tag)

            binary = prepare_binary(self.runner, service, architecture, stage)
            plan = Deployment(config=config, address=self.known_address(service), files=files)
            self.deploy(plan, service, binary, stage, title=title, show_report=False)

    def ask_upstream_address(self) -> str:
        say("导入的上游配置未记录公网地址，请手动输入上游节点的公网 IP 或域名。")
        while True:
            answer = self.prompt.ask("上游公网 IP 或域名")
            try:
                return validate_name(answer)
            except InstallError as error:
                say(error)

    @staticmethod
    def parse_downstream_manifest(raw, base_dir: Path) -> list[tuple[str, dict, bytes | None]]:
        if not isinstance(raw, dict):
            raise InstallError("downstream.json 必须是 JSON 对象。")
        version = raw.get("version")
        if isinstance(version, bool) or version != DOWNSTREAM_VERSION:
            raise InstallError(f"不支持下游配置版本 {version!r}。")
        raw_addr = raw.get("address")
        if raw_addr is None:
            addr = ""
        elif isinstance(raw_addr, str):
            addr = validate_name(raw_addr) if raw_addr.strip() else ""
        else:
            raise InstallError("downstream.json 里的 address 必须是字符串。")
        hy2_raw = raw.get("hy2", [])
        reality_raw = raw.get("reality", [])
        if not isinstance(hy2_raw, list):
            raise InstallError("downstream.json 里的 hy2 必须是数组。")
        if not isinstance(reality_raw, list):
            raise InstallError("downstream.json 里的 reality 必须是数组。")
        candidates: list[tuple[str, dict, bytes | None]] = []
        for idx, item in enumerate(hy2_raw):
            if not isinstance(item, dict):
                raise InstallError(f"downstream.json 里的 hy2[{idx}] 必须是对象。")
            port = validate_port(item.get("port"))
            sni_raw = item.get("server_name") or "hy2.internal"
            if not isinstance(sni_raw, str):
                raise InstallError(f"downstream.json 里的 hy2[{idx}].server_name 必须是字符串。")
            sni = validate_name(sni_raw)
            obfs = item.get("obfs") or {}
            if not isinstance(obfs, dict):
                raise InstallError(f"downstream.json 里的 hy2[{idx}].obfs 必须是对象。")
            cert_bytes = None
            cert_ref = item.get("cert_file")
            if cert_ref is not None:
                cert_bytes = read_bundle_file(base_dir, cert_ref, f"hy2[{idx}].cert_file")
                pem = certificate_blocks(cert_bytes.decode("utf-8", errors="ignore"))
                cert_bytes = pem.encode("utf-8") if pem else cert_bytes
            users = item.get("users")
            if not isinstance(users, list):
                raise InstallError(f"downstream.json 里的 hy2[{idx}].users 必须是数组。")
            for u_idx, user in enumerate(users):
                if not isinstance(user, dict):
                    raise InstallError(f"downstream.json 里的 hy2[{idx}].users[{u_idx}] 必须是对象。")
                uname = user.get("name") or "default"
                if not isinstance(uname, str):
                    raise InstallError(f"downstream.json 里的 hy2[{idx}].users[{u_idx}].name 必须是字符串。")
                password = user.get("password")
                if not isinstance(password, str) or not password or any(
                    ord(c) < 32 or ord(c) == 127 for c in password
                ):
                    raise InstallError(f"downstream.json 里的 hy2[{idx}].users[{u_idx}].password 无效。")
                ob = {
                    "type": "hysteria2",
                    "tag": "",
                    "server": addr,
                    "server_port": port,
                    "password": password,
                    "tls": {"enabled": True, "server_name": sni},
                    "bbr_profile": "standard",
                }
                if obfs:
                    ob["obfs"] = obfs
                candidates.append((f"HY2 {addr or '(未填地址)'}:{port} 用户 {uname}", ob, cert_bytes))
        for idx, item in enumerate(reality_raw):
            if not isinstance(item, dict):
                raise InstallError(f"downstream.json 里的 reality[{idx}] 必须是对象。")
            port = validate_port(item.get("port"))
            sni_raw = item.get("server_name") or ""
            if not isinstance(sni_raw, str) or not sni_raw:
                raise InstallError(f"downstream.json 里的 reality[{idx}].server_name 无效。")
            sni = validate_site(sni_raw)
            pubkey = item.get("public_key")
            if not isinstance(pubkey, str) or not re.fullmatch(r"[A-Za-z0-9_-]{43}", pubkey):
                raise InstallError(f"downstream.json 里的 reality[{idx}].public_key 格式无效。")
            raw_sids = item.get("short_id", [""])
            if isinstance(raw_sids, str):
                sids = [raw_sids]
            elif isinstance(raw_sids, list) and all(isinstance(x, str) for x in raw_sids):
                sids = raw_sids or [""]
            else:
                raise InstallError(f"downstream.json 里的 reality[{idx}].short_id 格式无效。")
            sid = sids[0]
            if not re.fullmatch(r"(?:[0-9a-fA-F]{2}){0,8}", sid):
                raise InstallError(f"downstream.json 里的 reality[{idx}].short_id 必须是十六进制字符串。")
            users = item.get("users")
            if not isinstance(users, list):
                raise InstallError(f"downstream.json 里的 reality[{idx}].users 必须是数组。")
            for u_idx, user in enumerate(users):
                if not isinstance(user, dict):
                    raise InstallError(f"downstream.json 里的 reality[{idx}].users[{u_idx}] 必须是对象。")
                uname = user.get("name") or VLESS_USER
                if not isinstance(uname, str):
                    raise InstallError(f"downstream.json 里的 reality[{idx}].users[{u_idx}].name 必须是字符串。")
                uid_val = user.get("uuid")
                if not isinstance(uid_val, str) or not re.fullmatch(
                    r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", uid_val
                ):
                    raise InstallError(f"downstream.json 里的 reality[{idx}].users[{u_idx}].uuid 格式无效。")
                flow = user.get("flow") or ""
                if not isinstance(flow, str):
                    raise InstallError(f"downstream.json 里的 reality[{idx}].users[{u_idx}].flow 必须是字符串。")
                ob = {
                    "type": "vless",
                    "tag": "",
                    "server": addr,
                    "server_port": port,
                    "uuid": uid_val,
                    "packet_encoding": "xudp",
                    "tls": {
                        "enabled": True,
                        "server_name": sni,
                        "utls": {"enabled": True, "fingerprint": "chrome"},
                        "reality": {
                            "enabled": True,
                            "public_key": pubkey,
                            "short_id": sid,
                        },
                    },
                }
                if flow:
                    ob["flow"] = flow
                candidates.append((f"REALITY {addr or '(未填地址)'}:{port} 用户 {uname}", ob, None))
        return candidates

    def import_upstream_from_dir(self, path: Path, architecture: str) -> None:
        if path.is_symlink():
            raise InstallError(f"{path} 是符号链接，已拒绝。")
        if path.is_dir():
            if (path / "downstream.json").is_file():
                manifest_path = path / "downstream.json"
                base_dir = path
            elif (path / "node.json").is_file():
                manifest_path = path / "node.json"
                base_dir = path
            else:
                raise InstallError(f"目录 {path} 里既没有 downstream.json 也没有 node.json。")
        elif path.is_file():
            manifest_path = path
            base_dir = path.parent
        else:
            raise InstallError(f"找不到目录或文件：{path}")

        try:
            raw = json.loads(manifest_path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise InstallError(f"无法读取 {manifest_path}：{error}") from error

        candidates: list[tuple[str, dict, bytes | None]] = []
        if isinstance(raw, dict) and raw.get("format") == DOWNSTREAM_FORMAT:
            candidates = self.parse_downstream_manifest(raw, base_dir)
        else:
            _, profile = load_bundle(base_dir)
            addr = profile.address or ""
            keys = self.reality_keys(profile.config)
            for idx, inbound in enumerate(profile.config.get("inbounds", [])):
                if inbound.get("type") == "hysteria2":
                    tls = inbound.get("tls") or {}
                    cert_ref = tls.get("certificate_path")
                    cert_bytes = None
                    if cert_ref and cert_ref in profile.files:
                        pem = certificate_blocks(profile.files[cert_ref].decode("utf-8", errors="ignore"))
                        cert_bytes = pem.encode("utf-8") if pem else profile.files[cert_ref]
                    for user in inbound.get("users") or []:
                        if not isinstance(user, dict):
                            continue
                        uname = user.get("name") or "default"
                        ob = {
                            "type": "hysteria2",
                            "tag": "",
                            "server": addr,
                            "server_port": validate_port(inbound.get("listen_port")),
                            "password": user.get("password") or "",
                            "tls": {
                                "enabled": True,
                                "server_name": tls.get("server_name") or "hy2.internal",
                            },
                            "bbr_profile": "standard",
                        }
                        if inbound.get("obfs"):
                            ob["obfs"] = inbound["obfs"]
                        candidates.append(
                            (f"HY2 {addr or '(未填地址)'}:{ob['server_port']} 用户 {uname}", ob, cert_bytes)
                        )
                elif is_reality(inbound):
                    label = inbound_label(inbound, idx)
                    tls = inbound.get("tls") or {}
                    sids = (tls.get("reality") or {}).get("short_id") or [""]
                    sid = str(sids[0]) if isinstance(sids, list) and sids else ""
                    for user in inbound.get("users") or []:
                        if not isinstance(user, dict):
                            continue
                        uname = user.get("name") or VLESS_USER
                        ob = {
                            "type": "vless",
                            "tag": "",
                            "server": addr,
                            "server_port": validate_port(inbound.get("listen_port")),
                            "uuid": user.get("uuid") or "",
                            "packet_encoding": "xudp",
                            "tls": {
                                "enabled": True,
                                "server_name": tls.get("server_name") or "",
                                "utls": {"enabled": True, "fingerprint": "chrome"},
                                "reality": {
                                    "enabled": True,
                                    "public_key": keys.get(label, ""),
                                    "short_id": sid,
                                },
                            },
                        }
                        if user.get("flow"):
                            ob["flow"] = user["flow"]
                        candidates.append(
                            (f"REALITY {addr or '(未填地址)'}:{ob['server_port']} 用户 {uname}", ob, None)
                        )

        if not candidates:
            raise InstallError("导入源里没有可用的 HY2 或 REALITY 上游连接信息。")
        pick = self.prompt.choose(
            "选择要导入为本机上游出站的凭据：",
            [desc for desc, _, _ in candidates],
        )
        _, outbound, cert_bytes = candidates[pick]
        if not outbound.get("server"):
            outbound["server"] = self.ask_upstream_address()
        slug = re.sub(r"[^A-Za-z0-9]+", "-", outbound["server"]).strip("-").lower()[:20] or "upstream"
        default_tag = f"out-{outbound['type']}-{slug}"
        tag = self.prompt.ask("设置上游出站 tag", default_tag).strip()
        if not tag or tag in ("out-direct", "direct", "block", "dns"):
            raise InstallError("出站 tag 不能为空或与内置出站冲突。")
        outbound["tag"] = tag
        service, config = self.open_host()
        self._stage_and_deploy_upstream(
            service, config, outbound, cert_bytes, architecture, title="导入上游出站"
        )

    def add_upstream_manual(self, architecture: str) -> None:
        service, config = self.open_host()
        while True:
            tag = self.prompt.ask("上游出站 tag（如 out-us-blossom）").strip()
            if tag and tag not in ("out-direct", "direct", "block", "dns"):
                break
            say("请输入合法的出站 tag。")
        while True:
            addr_raw = self.prompt.ask("上游公网 IP 或域名")
            try:
                addr = validate_name(addr_raw)
                break
            except InstallError as error:
                say(error)
        while True:
            port_raw = self.prompt.ask("上游 HY2 UDP 端口", "443")
            try:
                port = validate_port(port_raw)
                break
            except InstallError as error:
                say(error)
        password = self.prompt.ask("上游 HY2 密码")
        if not password or any(ord(c) < 32 or ord(c) == 127 for c in password):
            raise InstallError("HY2 密码不能为空或包含控制字符。")
        sni = validate_name(self.prompt.ask("上游 TLS SNI", "hy2.internal"))
        cert_raw = self.prompt.ask("上游公钥证书 .crt 路径（公网 CA 证书可留空）", "")
        cert_bytes: bytes | None = None
        if cert_raw:
            cert_path = Path(cert_raw)
            if not cert_path.is_file():
                raise InstallError(f"找不到证书文件：{cert_path}")
            pem = certificate_blocks(cert_path.read_text(encoding="utf-8", errors="ignore"))
            if not pem:
                raise InstallError(f"{cert_path} 里没有有效的 PEM 证书。")
            cert_bytes = pem.encode("utf-8")
        outbound = {
            "type": "hysteria2",
            "tag": tag,
            "server": addr,
            "server_port": port,
            "password": password,
            "tls": {"enabled": True, "server_name": sni},
            "bbr_profile": "standard",
        }
        self._stage_and_deploy_upstream(
            service, config, outbound, cert_bytes, architecture, title="添加上游出站"
        )

    def remove_upstream(self, architecture: str) -> None:
        service, config = self.open_host(require=True)
        upstreams = list_upstream_outbounds(config)
        if not upstreams:
            raise InstallError("当前没有已导入的上游出站。")
        pick = self.prompt.choose(
            "选择要删除的上游出站：",
            [*[outbound_summary(item) for item in upstreams], "返回菜单"],
        )
        if pick == len(upstreams):
            return
        tag = upstreams[pick]["tag"]
        if not self.prompt.confirm(f"确认删除上游出站 {tag}（引用它的分流规则也会一并清理）？", False):
            say("已取消。")
            return
        updated = remove_outbound_and_routes(config, tag)
        plan = Deployment(config=updated, address=self.known_address(service))
        self.redeploy(service, architecture, plan, title=f"删除上游 {tag}", show_report=False)

    def import_dir(self, path: Path, architecture: str) -> None:
        new_view, profile = load_bundle(path)
        say(f"读取 {path}：导出时间 {new_view.get('exported_at') or '未知'}。")
        self.check_public_keys(profile)
        service = discover_service(self.runner, self.layout)
        baseline_view = None
        if service.config.is_file():
            try:
                baseline_view, current_profile = self.current_bundle_view(
                    service, warn=lambda message: None
                )
                if profile.same_setup(current_profile):
                    say("和本机现有配置一致，不需要导入。")
                    return
            except InstallError:
                pass  # the diff is a courtesy; the import itself checks everything
        self.apply_profile(new_view, profile, architecture, title="导入", baseline=baseline_view)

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

    def edited_host(self, profile: Profile, current: Profile) -> HostInfo:
        """The host record an edited node.json asks for; preserves distinct domain address vs host.ip."""
        base = current.host or HostInfo(ip=current.address)
        edited = profile.host or base
        addr_changed = profile.address != current.address
        ip_changed = bool(edited.ip) and edited.ip != base.ip
        if ip_changed and not addr_changed:
            ip_val = edited.ip
            if not current.address or current.address == base.ip:
                profile.address = edited.ip
        elif addr_changed and not ip_changed:
            try:
                ipaddress.ip_address(profile.address)
                ip_val = profile.address
            except ValueError:
                ip_val = base.ip  # domain address: keep existing machine IP in host.ip
        elif ip_changed and addr_changed:
            ip_val = edited.ip
        else:
            ip_val = edited.ip or profile.address or base.ip
        user = edited.user or base.user
        if any(ord(char) < 32 or ord(char) == 127 for char in user):
            raise InstallError("node.json 里的 host.user 不能包含控制字符。")
        if (edited.hostname, edited.os_name, edited.arch) != (base.hostname, base.os_name, base.arch):
            say("注意：host 里的 hostname、os、arch 每次都会重新检测，改了不会保存。")
        return replace(base, ip=ip_val, user=user, ssh_port=edited.ssh_port)

    def edit(self, architecture: str) -> None:
        """Open a tmpfs bundle directory in an editor, then validate and deploy changes."""
        command = find_editor()
        service = discover_service(self.runner, self.layout)
        manifest, entries = self.build_bundle(service)
        baseline_view, current_profile = parse_bundle(
            manifest, lambda rel, _: entries[validate_rel_path(rel, "node.json")]
        )
        current_profile.bbr = self.bbr_enabled()
        current_profile.udp_targets = self.current_udp_targets()
        run = self.layout.at("/run")  # tmpfs: the keys never reach a disk
        with tempfile.TemporaryDirectory(
            prefix="auto-proxy-edit-", dir=run if run.is_dir() else None
        ) as directory:
            bundle_dir = Path(directory)
            write_export_dir(bundle_dir, entries, force=True, owner=None)
            reality_path = bundle_dir / "reality.json"
            node_path = bundle_dir / "node.json"
            port_path = bundle_dir / "port-allow.nft"
            old_reality_bytes = reality_path.read_bytes() if reality_path.is_file() else None
            old_manifest_bytes = node_path.read_bytes()
            old_port_text = port_path.read_text(encoding="utf-8") if port_path.is_file() else None
            while True:
                editable = [
                    (bundle_dir / fname, label)
                    for fname, label in (
                        ("config.json", "config.json（sing-box 主配置）"),
                        ("port-allow.nft", "port-allow.nft（端口放行规则，只改 # allow 行）"),
                        ("hy2-whitelist.nft", "hy2-whitelist.nft（旧版白名单规则）"),
                        ("sysctl.conf", "sysctl.conf（系统调优参数）"),
                        ("node.json", "node.json（节点索引与主机信息）"),
                        ("reality.json", "reality.json（REALITY 公钥信息）"),
                    )
                    if (bundle_dir / fname).is_file()
                ]
                choice = self.prompt.choose(
                    "选择要编辑的文件：", [label for _, label in editable]
                )
                self.run_editor(command, editable[choice][0])
                try:
                    # Keep reality.json in sync when only config.json changed.
                    current_reality_bytes = (
                        reality_path.read_bytes() if reality_path.is_file() else None
                    )
                    if current_reality_bytes == old_reality_bytes:
                        try:
                            cfg = check_config(
                                json.loads((bundle_dir / "config.json").read_text(encoding="utf-8"))
                            )
                            new_meta = build_reality_meta(cfg, self.reality_keys(cfg))
                        except (OSError, ValueError, InstallError):
                            new_meta = None
                        if new_meta is not None:
                            if new_meta:
                                reality_path.write_bytes(json_bytes(new_meta))
                                reality_path.chmod(0o600)
                                old_reality_bytes = reality_path.read_bytes()
                                new_rel = "./reality.json"
                            else:
                                reality_path.unlink(missing_ok=True)
                                old_reality_bytes = None
                                new_rel = None
                            if node_path.is_file() and node_path.read_bytes() == old_manifest_bytes:
                                node_data = json.loads(old_manifest_bytes.decode("utf-8"))
                                if isinstance(node_data, dict) and node_data.get("reality") != new_rel:
                                    node_data["reality"] = new_rel
                                    node_path.write_bytes(json_bytes(node_data))
                                    node_path.chmod(0o600)
                                    old_manifest_bytes = node_path.read_bytes()
                    new_view, profile = load_bundle(bundle_dir, check_port_body=False)
                    self.check_public_keys(profile)
                    if profile.port_rules is not None and old_port_text is not None and port_path.is_file():
                        check_port_allow_edit(
                            old_port_text, port_path.read_text(encoding="utf-8", errors="replace")
                        )
                    host = self.edited_host(profile, current_profile)
                    profile.host = host
                    if current_profile.bbr and not profile.bbr:
                        say("注意：sysctl.conf 未启用 BBR 不会关闭主机已开启的 BBR，撤销命令见开启时的输出。")
                    if any(
                        profile.udp_targets.get(key, 0) < value
                        for key, value in current_profile.udp_targets.items()
                    ):
                        say("注意：sysctl.conf 调小或未设置 UDP 缓冲区不会调低主机已有上限。")
                    # The address and host record are notes for exports: saving them needs no restart.
                    if replace(profile, address=current_profile.address).same_setup(current_profile):
                        old = current_profile.host or HostInfo()
                        if (host.ip, host.user, host.ssh_port) == (old.ip, old.user, old.ssh_port):
                            say("没有改动。")
                            return
                        self.save_host_info_files(host, service)
                        say(
                            f"已更新主机信息：IP {host.ip or '未设置'}，用户 {host.user}，"
                            f"SSH 端口 {host.ssh_port}。sing-box 配置没有变化，不用重启。"
                        )
                        return
                    self.apply_profile(
                        new_view,
                        profile,
                        architecture,
                        title="修改",
                        baseline=baseline_view,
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

    def collect_tui_state(self, architecture: str) -> tuple[str, list[MenuSection]]:
        """Gather local host and proxy state for the split-pane TUI without network calls."""
        service_error = ""
        config: dict | None = None
        try:
            service = discover_service(self.runner, self.layout)
            config = load_config(service.config) if service.config.is_file() else None
        except InstallError as error:
            service_error = str(error)
            service = Service(False, self.layout.binary, self.layout.config, self.layout.root, self.layout.root)

        version = binary_version(service.binary, self.runner) or "未安装"
        if service_error:
            svc_state = "状态异常"
        elif config is None and not service.exists:
            svc_state = "未安装"
        elif service.active:
            svc_state = "运行中"
        else:
            svc_state = "未运行"

        host_info = self.load_host_info(service)
        header = (
            f"Auto_Proxy_Build   sing-box {version} [{svc_state}]   "
            f"IP: {host_info.ip or '未记录'}"
        )

        inbounds = config.get("inbounds", []) if config else []
        hy2_list = [inb for inb in inbounds if inb.get("type") == "hysteria2"]
        reality_list = [inb for inb in inbounds if is_reality(inb)]

        # 1. HY2 代理链
        if service_error:
            hy2_overview = [f"状态异常: {service_error}"]
        elif not hy2_list:
            hy2_overview = [
                "状态: 未安装",
                "用途: 中转对接 / 落地入站 (UDP)",
                "功能: 支持多用户密码与转发至上游",
                "提示: 回车进入二级菜单即可安装",
            ]
        else:
            primary = hy2_list[0]
            tag = primary.get("tag") or "in-hy2-relay"
            port = primary.get("listen_port", "?")
            tls = primary.get("tls") or {}
            cert_name = Path(str(tls.get("certificate_path") or "inline")).name
            users = [u.get("name") or "未命名" for u in primary.get("users") or [] if isinstance(u, dict)]
            routes = user_outbound_map(config, tag) if config else {"*": "out-direct"}
            route_desc = (
                ", ".join(f"{u}->{routes.get(u, routes.get('*', 'out-direct'))}" for u in users[:2])
                if users
                else routes.get("*", "out-direct")
            )
            if len(users) > 2:
                route_desc += f" 等{len(users)}项"
            hy2_overview = [
                f"状态: {svc_state} (UDP :{port}" + (f", 共{len(hy2_list)}个" if len(hy2_list) > 1 else "") + ")",
                f"证书: {cert_name}",
                f"用户: {len(users)} 个 (" + (", ".join(users[:3]) + ("..." if len(users) > 3 else "") if users else "无") + ")",
                f"转发出口: {route_desc}",
                f"SNI: {tls.get('server_name') or 'hy2.internal'}",
            ]

        # 2. Reality+VLESS 代理链
        if service_error:
            reality_overview = [f"状态异常: {service_error}"]
        elif not reality_list:
            reality_overview = [
                "状态: 未安装",
                "用途: 客户端直连 / 二级中转入口 (TCP)",
                "功能: 自动校验伪装站点与密钥对",
                "提示: 支持单用户或多用户分别指定上游",
            ]
        else:
            primary = reality_list[0]
            tag = primary.get("tag") or VLESS_TAG
            port = primary.get("listen_port", "?")
            tls = primary.get("tls") or {}
            sni = tls.get("server_name") or "-"
            users = [u.get("name") or VLESS_USER for u in primary.get("users") or [] if isinstance(u, dict)]
            routes = user_outbound_map(config, tag) if config else {"*": "out-direct"}
            route_desc = (
                ", ".join(f"{u}->{routes.get(u, routes.get('*', 'out-direct'))}" for u in users[:2])
                if users
                else routes.get("*", "out-direct")
            )
            if len(users) > 2:
                route_desc += f" 等{len(users)}项"
            has_priv = bool((tls.get("reality") or {}).get("private_key"))
            reality_overview = [
                f"状态: {svc_state} (TCP :{port}" + (f", 共{len(reality_list)}个" if len(reality_list) > 1 else "") + ")",
                f"伪装站点: {sni}",
                f"密钥状态: {'已配置 (私钥可推导公钥)' if has_priv else '缺失私钥'}",
                f"用户: {len(users)} 个 (" + (", ".join(users[:3]) + ("..." if len(users) > 3 else "") if users else "无") + ")",
                f"转发出口: {route_desc}",
            ]

        # 3. 系统配置
        autostart = "已设开机自启" if service.enabled == "enabled" else "未设开机自启"
        bbr_txt = "已开启" if self.bbr_enabled() else "未开启"
        udp_txt = "已调大" if self.udp_buffer_enabled() else "系统默认"
        sys_overview = [
            f"服务: sing-box {version} ({svc_state}, {autostart})",
            f"TCP BBR: {bbr_txt}  |  UDP 缓冲: {udp_txt}",
            f"主机 IP: {host_info.ip or '未记录'}  |  用户: {host_info.user or 'root'}",
            f"SSH 端口: {host_info.ssh_port}  |  架构: {host_info.arch}",
            f"系统: {host_info.os_name}",
        ]

        # 4. 端口放行
        enabled_fw, rules, src_kind = self.load_port_policy(config)
        fw_label = (
            "已启用 (默认拦截 + 列表放行)"
            if enabled_fw
            else "未启用 (以下为预置/草稿列表)"
        )
        if src_kind == "legacy-whitelist":
            fw_label = "旧版白名单生效中 (改配置自动迁移)"
        port_overview = [f"模式: {fw_label}"]
        for rule in rules:
            port_overview.append(f"{rule.label()} -> {format_port_scope(rule.networks)}")

        # 5. 配置导出
        has_cfg = config is not None
        export_overview = [
            f"节点状态: {'可导出' if has_cfg else '尚未生成 config.json'}",
            "全部导出: node.json(含 host) + 完整原生配置与密钥",
            "全部用途: 同步仓库供 AI 核对排查或整机还原",
            "下游导出: downstream.json + 公有 .crt (无私钥)",
            "下游用途: 供下游「导入上游信息」或客户端对接",
        ]

        # 6. 导入上游信息
        upstreams = list_upstream_outbounds(config) if config else []
        upstream_overview = [f"已导入上游: {len(upstreams)} 个"]
        if not upstreams:
            upstream_overview.extend(
                [
                    "当前无上游出站，所有入站默认本机直出",
                    "支持从上游「下游导出」目录或 node 目录导入",
                    "也支持手动录入 HY2 地址/密码/证书",
                ]
            )
        else:
            for item in upstreams[:4]:
                upstream_overview.append(outbound_summary(item))
            if len(upstreams) > 4:
                upstream_overview.append(f"...还有 {len(upstreams) - 4} 个上游出站")

        def import_bundle_prompt() -> None:
            name = self.prompt.ask("要导入还原的完整节点目录", "node")
            if not name:
                raise InstallError("没有输入节点目录路径。")
            self.import_dir(Path(name), architecture)

        def import_upstream_prompt() -> None:
            default_dir = "downstream" if Path("downstream/downstream.json").is_file() else "node"
            name = self.prompt.ask("输入上游导出目录（downstream 或 node 目录）", default_dir)
            if not name:
                raise InstallError("没有输入目录路径。")
            self.import_upstream_from_dir(Path(name), architecture)

        sections = [
            MenuSection(
                key="hy2",
                title="HY2 代理链",
                overview=hy2_overview,
                actions=[
                    SubAction("安装 / 重配 HY2 入站", lambda: self.install_hy2(architecture)),
                    SubAction("管理接入用户", lambda: self.manage_users("hysteria2", architecture)),
                    SubAction("设置转发出口", lambda: self.configure_inbound_route("hysteria2", architecture)),
                    SubAction("删除 HY2 入站", lambda: self.remove_hy2(architecture)),
                ],
            ),
            MenuSection(
                key="reality",
                title="Reality+VLESS 代理链",
                overview=reality_overview,
                actions=[
                    SubAction("安装 / 重配 Reality 入站", lambda: self.install_reality(architecture)),
                    SubAction("管理接入用户", lambda: self.manage_users("reality", architecture)),
                    SubAction("设置转发出口", lambda: self.configure_inbound_route("reality", architecture)),
                    SubAction("删除 Reality 入站", lambda: self.remove_reality(architecture)),
                ],
            ),
            MenuSection(
                key="system",
                title="系统配置",
                overview=sys_overview,
                actions=[
                    SubAction("开启 / 检查 TCP BBR", lambda: self.configure_bbr(architecture)),
                    SubAction("调大 UDP 缓冲区", lambda: self.configure_udp_buffer(architecture)),
                    SubAction("修改主机信息", self.configure_host_info),
                    SubAction("查看节点全部信息", self.show),
                    SubAction("手动编辑完整配置", lambda: self.edit(architecture)),
                    SubAction("整机配置导入还原", import_bundle_prompt),
                ],
            ),
            MenuSection(
                key="ports",
                title="端口放行",
                overview=port_overview,
                actions=[
                    SubAction("新增放行端口", self.port_allow_add),
                    SubAction("修改 / 删除端口放行", self.port_allow_edit),
                    SubAction("关闭端口放行" if enabled_fw else "启用端口放行", self.port_allow_toggle),
                ],
            ),
            MenuSection(
                key="export",
                title="配置导出",
                overview=export_overview,
                actions=[
                    SubAction("全部导出 (完整目录包)", self.export_all_prompt),
                    SubAction("下游导出 (脱敏对接包)", self.export_downstream_prompt),
                ],
            ),
            MenuSection(
                key="upstream",
                title="导入上游信息",
                overview=upstream_overview,
                actions=[
                    SubAction("从下游/节点目录导入", import_upstream_prompt),
                    SubAction("手动添加 HY2 上游", lambda: self.add_upstream_manual(architecture)),
                    SubAction("删除已导入上游", lambda: self.remove_upstream(architecture)),
                ],
            ),
        ]
        return header, sections

    def menu(self, architecture: str) -> None:
        tui = TUI()
        with tui.active():
            while True:
                if any(signum != signal.SIGINT for signum in self.signals.received):
                    raise InstallError("收到信号，已退出。")
                self.signals.received.clear()
                header, sections = self.collect_tui_state(architecture)
                selection = tui.pick(header, sections)
                if selection is None:
                    return
                section_idx, action_idx = selection
                section = sections[section_idx]
                action = section.actions[action_idx]
                with tui.suspended():
                    say(f"=== {section.title} > {action.label} ===\n")
                    try:
                        action.handler()
                    except InstallError as error:
                        if isinstance(error, InputClosed) or any(
                            signum != signal.SIGINT for signum in self.signals.received
                        ):
                            raise
                        if self.signals.received:
                            self.signals.received.clear()
                            say(f"\n已取消：{error}")
                        else:
                            say(f"{action.label}没有完成：{error}", file=sys.stderr)
                    except Exception as error:
                        if any(signum != signal.SIGINT for signum in self.signals.received):
                            raise
                        self.signals.received.clear()
                        say(
                            f"{action.label}出现异常（{type(error).__name__}）：{error}",
                            file=sys.stderr,
                        )
                    say("")


@dataclass
class SubAction:
    label: str
    handler: object


@dataclass
class MenuSection:
    key: str
    title: str
    overview: list[str]
    actions: list[SubAction]


def sanitize_tui_text(text: str) -> str:
    return "".join(" " if ord(ch) < 32 or ord(ch) == 127 else ch for ch in text)


def char_width(ch: str) -> int:
    if ord(ch) < 32 or unicodedata.combining(ch):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1


def disp_width(text: str) -> int:
    return sum(char_width(ch) for ch in text)


def fit_cell(text: str, width: int) -> str:
    cleaned = sanitize_tui_text(text)
    if width <= 0:
        return ""
    if disp_width(cleaned) <= width:
        return cleaned + " " * (width - disp_width(cleaned))
    if width <= 3:
        out = ""
        cur = 0
        for ch in cleaned:
            w = char_width(ch)
            if cur + w > width:
                break
            out += ch
            cur += w
        return out + " " * (width - cur)
    out = ""
    cur = 0
    limit = width - 3
    for ch in cleaned:
        w = char_width(ch)
        if cur + w > limit:
            break
        out += ch
        cur += w
    res = out + "..."
    return res + " " * (width - disp_width(res))


class TUI:
    """Plain, SSH-friendly inline split-pane terminal menu using stdlib termios only."""

    def __init__(self) -> None:
        self.section_idx = 0
        self.sub_idx = 0
        self.in_submenu = False
        self._fd: int | None = None
        self._saved_termios = None
        self._drawn_lines = 0
        self._cursor_hidden = False
        self.use_color = not os.environ.get("NO_COLOR")

    def _enter_screen(self) -> None:
        if self._fd is None:
            self._fd = sys.stdin.fileno()
        self._saved_termios = termios.tcgetattr(self._fd)
        tty.setcbreak(self._fd)
        with contextlib.suppress(OSError, ValueError):
            sys.stdout.write("\x1b[?25l")
            sys.stdout.flush()
        self._cursor_hidden = True

    def _leave_screen(self) -> None:
        seq = ""
        if self._drawn_lines > 0:
            size = shutil.get_terminal_size((80, 24))
            up = min(self._drawn_lines - 1, max(0, size.lines - 1))
            seq += f"\r\x1b[{up}A\x1b[J" if up > 0 else "\r\x1b[J"
            self._drawn_lines = 0
        if self._cursor_hidden:
            seq += "\x1b[?25h"
            self._cursor_hidden = False
        if seq:
            with contextlib.suppress(OSError, ValueError):
                sys.stdout.write(seq)
                sys.stdout.flush()
        if self._fd is not None and self._saved_termios is not None:
            with contextlib.suppress(termios.error, OSError):
                termios.tcsetattr(self._fd, termios.TCSADRAIN, self._saved_termios)
            self._saved_termios = None

    @contextlib.contextmanager
    def active(self):
        self._enter_screen()
        try:
            yield self
        finally:
            self._leave_screen()

    @contextlib.contextmanager
    def suspended(self):
        self._leave_screen()
        yield
        self._enter_screen()

    def _draw(self, frame: list[str], rows: int) -> None:
        prefix = "\r"
        if self._drawn_lines > 1:
            up = min(self._drawn_lines - 1, max(0, rows - 1))
            if up > 0:
                prefix = f"\r\x1b[{up}A"
        body = "\r\n".join(f"{line}\x1b[K" for line in frame)
        with contextlib.suppress(OSError, ValueError):
            sys.stdout.write(f"{prefix}{body}\x1b[J")
            sys.stdout.flush()
        self._drawn_lines = len(frame)

    def render_frame(
        self,
        header: str,
        sections: list[MenuSection],
        *,
        cols: int = 80,
        rows: int = 24,
        section_idx: int | None = None,
        sub_idx: int | None = None,
        in_submenu: bool | None = None,
        highlight: bool = True,
    ) -> list[str]:
        s_idx = self.section_idx if section_idx is None else max(0, min(section_idx, len(sections) - 1))
        sub_mode = self.in_submenu if in_submenu is None else in_submenu
        sec = sections[s_idx]
        left_count = (len(sec.actions) + 2) if sub_mode else len(sections)
        a_idx = self.sub_idx if sub_idx is None else sub_idx

        max_tw = max(20, cols - 3)
        tw = min(max(56, min(cols - 3, 96)), max_tw)
        lw = max(8, min(30, tw // 3))
        rw = max(8, tw - lw - 1)
        tw = lw + 1 + rw

        right_lines = [f"[当前概览: {sec.title}]", *sec.overview]
        max_body = max(1, rows - 6)
        min_body = min(6, max_body)
        body_rows = max(min_body, min(max(len(right_lines), left_count), max(min_body, rows - 7)))
        if len(right_lines) > body_rows:
            right_lines = (
                right_lines[:1]
                if body_rows == 1
                else [*right_lines[: body_rows - 1], f"...共 {len(sec.overview)} 项"]
            )

        left_rows: list[tuple[str, bool]] = []
        if not sub_mode:
            for idx, item in enumerate(sections):
                selected = idx == s_idx
                prefix = " > " if selected else "   "
                left_rows.append((prefix + item.title, selected))
        else:
            left_rows.append((f" [{sec.title}]", False))
            entries = [a.label for a in sec.actions] + ["返回主菜单"]
            a_idx = max(0, min(a_idx, len(entries) - 1))
            for idx, label in enumerate(entries):
                selected = idx == a_idx
                prefix = " > " if selected else "   "
                left_rows.append((prefix + label, selected))

        if len(left_rows) > body_rows:
            # Keep active item visible inside body_rows when terminal height is small.
            start = max(0, min(len(left_rows) - body_rows, (a_idx + 1 if sub_mode else s_idx) - body_rows // 2))
            left_rows = left_rows[start : start + body_rows]

        footer = (
            " 操作提示: 上下键选择  |  Enter 执行  |  Esc / 左键 返回主菜单  |  q 退出"
            if sub_mode
            else " 操作提示: 上下键选择  |  Enter 进入二级菜单  |  q 退出"
        )

        lines = [
            "┌" + "─" * tw + "┐",
            "│" + fit_cell(" " + header, tw) + "│",
            "├" + "─" * lw + "┬" + "─" * rw + "┤",
        ]
        for row_idx in range(body_rows):
            l_text, is_sel = left_rows[row_idx] if row_idx < len(left_rows) else ("", False)
            r_text = (" " + right_lines[row_idx]) if row_idx < len(right_lines) else ""
            l_cell = fit_cell(l_text, lw)
            if is_sel and highlight and self.use_color:
                l_cell = f"\x1b[7m{l_cell}\x1b[0m"
            r_cell = fit_cell(r_text, rw)
            lines.append("│" + l_cell + "│" + r_cell + "│")
        lines.extend(
            [
                "├" + "─" * lw + "┴" + "─" * rw + "┤",
                "│" + fit_cell(footer, tw) + "│",
                "└" + "─" * tw + "┘",
            ]
        )
        return lines

    def _read_key(self) -> str:
        assert self._fd is not None
        ch = os.read(self._fd, 1)
        if not ch:
            raise InputClosed("输入已结束，已退出。")
        if ch == b"\x1b":
            ready, _, _ = select.select([self._fd], [], [], 0.05)
            if not ready:
                return "ESC"
            seq = ch + os.read(self._fd, 1)
            while select.select([self._fd], [], [], 0.01)[0] and len(seq) < 8:
                nxt = os.read(self._fd, 1)
                seq += nxt
                if nxt.isalpha() or nxt == b"~":
                    break
            if seq in (b"\x1b[A", b"\x1bOA"):
                return "UP"
            if seq in (b"\x1b[B", b"\x1bOB"):
                return "DOWN"
            if seq in (b"\x1b[C", b"\x1bOC"):
                return "RIGHT"
            if seq in (b"\x1b[D", b"\x1bOD"):
                return "LEFT"
            return "NONE"
        if ch[0] >= 0x80:
            while select.select([self._fd], [], [], 0.01)[0]:
                os.read(self._fd, 1)
            return "NONE"
        if ch in (b"\r", b"\n"):
            return "ENTER"
        if ch in (b"k", b"K"):
            return "UP"
        if ch in (b"j", b"J"):
            return "DOWN"
        if ch in (b"l", b"L"):
            return "RIGHT"
        if ch in (b"h", b"H", b"\x7f", b"\x08"):
            return "BACK"
        if ch in (b"q", b"Q"):
            return "QUIT"
        if ch == b"\x03":
            raise InstallError("收到信号 2，已停止。")
        return "NONE"

    def pick(self, header: str, sections: list[MenuSection]) -> tuple[int, int] | None:
        self.section_idx = max(0, min(self.section_idx, len(sections) - 1))
        while True:
            size = shutil.get_terminal_size((80, 24))
            frame = self.render_frame(
                header,
                sections,
                cols=size.columns,
                rows=size.lines,
            )
            self._draw(frame, size.lines)
            try:
                key = self._read_key()
            except InterruptedError:
                continue
            if key == "QUIT":
                return None
            if not self.in_submenu:
                if key == "UP":
                    self.section_idx = (self.section_idx - 1) % len(sections)
                elif key == "DOWN":
                    self.section_idx = (self.section_idx + 1) % len(sections)
                elif key in ("ENTER", "RIGHT"):
                    self.in_submenu = True
                    self.sub_idx = 0
                elif key == "ESC":
                    return None
            else:
                sec = sections[self.section_idx]
                total = len(sec.actions) + 1  # last item is "返回主菜单"
                self.sub_idx = max(0, min(self.sub_idx, total - 1))
                if key == "UP":
                    self.sub_idx = (self.sub_idx - 1) % total
                elif key == "DOWN":
                    self.sub_idx = (self.sub_idx + 1) % total
                elif key in ("ESC", "BACK", "LEFT"):
                    self.in_submenu = False
                elif key in ("ENTER", "RIGHT"):
                    if self.sub_idx == len(sec.actions):
                        self.in_submenu = False
                    else:
                        return (self.section_idx, self.sub_idx)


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
    "运行后进入分栏 TUI 菜单：HY2 代理链、Reality+VLESS 代理链、系统配置、\n"
    "端口放行、配置导出（全部导出 / 下游导出）、导入上游信息。\n"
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
            say("已退出。" if plain else f"\n已退出：{error}", file=sys.stderr)
            return 130
        say(f"出错了：{error}", file=sys.stderr)
        return 1
    finally:
        signals.restore()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
AUTO_PROXY_PYTHON
