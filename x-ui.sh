#!/usr/bin/env bash
# 适用于同一台 Linux VPS 上的 x-ui 面板和节点。安装脚本和程序使用同一个发行版本。
set -euo pipefail
umask 077
version=1.0.2
[[ $EUID == 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
[[ -d /run/systemd/system ]] || { echo "需要使用 systemd 的 Linux 系统。" >&2; exit 1; }
if [[ -d /usr/local/x-ui/bin || ( -e /etc/x-ui/x-ui.db && ! -e /etc/x-ui/x-ui.conf ) ]]; then
    echo "检测到旧版 x-ui 数据，无法直接升级。请先备份 /etc/x-ui，另行迁移。" >&2
    exit 1
fi
if ! command -v python3 >/dev/null; then
    if command -v apt-get >/dev/null; then
        apt-get update
        apt-get install -y python3
    elif command -v dnf >/dev/null; then
        dnf install -y python3
    else
        echo "请先安装 Python 3.6 或以上版本。" >&2
        exit 1
    fi
fi
workdir=$(mktemp -d)
trap 'rm -rf -- "$workdir"' EXIT
for component in panel server; do
    curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 \
        "https://raw.githubusercontent.com/vaxilu/x-ui/$version/install-$component.sh" \
        -o "$workdir/install-$component.sh"
done
# 旧版 Bash 可能把紧跟变量的全角括号识别成变量名的一部分。
sed -i 's/\$initial（/${initial}（/' "$workdir/install-panel.sh"
bash -n "$workdir/install-panel.sh"
bash -n "$workdir/install-server.sh"

python3 - "$workdir" "$version" <<'PYTHON'
import configparser
import fcntl
import getpass
import http.client
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

scripts, version = Path(sys.argv[1]), sys.argv[2]
panel_config = Path("/etc/x-ui/x-ui.conf")
node_config = Path("/etc/x-ui-server/server.conf")
node_name = "本机节点"
session = ""


def api(path, body=None):
    # 只连接本机面板，避免代理、重定向和命令行参数泄漏凭据。
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
    headers = {"Content-Type": "application/json"}
    if session:
        headers["Authorization"] = "Bearer " + session
    try:
        conn.request("POST" if body is not None else "GET", "/api" + path,
                     json.dumps(body) if body is not None else None, headers)
        response = conn.getresponse()
        if response.status != 200:
            raise RuntimeError("面板接口 {} 返回 HTTP {}".format(path, response.status))
        return json.load(response)["data"]
    finally:
        conn.close()


def public_address():
    # 可用 XUI_ADDRESS 指定域名或公网 IP，例如 NAT 主机。
    override = os.getenv("XUI_ADDRESS", "").strip()
    if override:
        return override
    for url in ("https://api.ipify.org", "https://ipv4.icanhazip.com"):
        result = subprocess.run(["curl", "-4fsS", "--max-time", "8", url],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if result.returncode == 0:
            try:
                address = ipaddress.IPv4Address(result.stdout.decode().strip())
                if address.is_global:
                    return str(address)
            except ValueError:
                pass
    raise RuntimeError("无法识别公网 IPv4，请指定 XUI_ADDRESS 后重试。")


def install_panel():
    global port, session
    if panel_config.exists():
        config = configparser.ConfigParser(interpolation=None)
        config.read(str(panel_config), encoding="utf-8")
        port = int(config.get("web", "listen", fallback=":54321").rsplit(":", 1)[-1])
        subprocess.run(["systemctl", "start", "x-ui"], check=True)
        print("检测到已有面板，请登录以继续绑定节点。", flush=True)
        with open("/dev/tty", "r") as terminal:
            print("管理员用户名（回车使用 admin）：", end="", flush=True)
            username = terminal.readline().strip() or "admin"
        password = getpass.getpass("管理员密码：")
    else:
        port = 54321
        print("正在安装 x-ui 面板 {}，自动生成管理员密码。".format(version), flush=True)
        # 官方脚本仅在首次安装时输出随机密码。用管道读取，避免写入临时文件。
        result = subprocess.run(["bash", str(scripts / "install-panel.sh"), version],
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                encoding="utf-8", check=True)
        print(result.stdout, flush=True)
        match = re.search(r"^密码: ([^\s（]+)", result.stdout, re.MULTILINE)
        if not match:
            raise RuntimeError("无法读取初始密码，请按面板提示处理后再次选择 6。")
        username, password = "admin", match.group(1)
    for attempt in range(15):
        try:
            session = api("/login", {"username": username, "password": password})["token"]
            return
        except ConnectionRefusedError:
            if attempt == 14:
                raise
            time.sleep(1)


def setup_node():
    nodes = api("/nodes")
    if node_config.exists():
        # 重试时先识别已有绑定，避免覆盖其他面板的节点配置。
        conf = configparser.ConfigParser(interpolation=None)
        conf.read_string("[node]\n" + node_config.read_text(encoding="utf-8"))
        local = conf["node"]
        if local["panel_url"].rstrip("/") != panel_url:
            raise RuntimeError("已有节点连接其他面板，已停止操作。")
        for item in nodes:
            node = api("/nodes/{}".format(item["id"]))
            if node["token"] == local["token"]:
                subprocess.run(["systemctl", "start", "x-ui-server"], check=True)
                return node
        raise RuntimeError("本机节点令牌与面板不匹配，请检查已有绑定。")

    existing = next((item for item in nodes if item["name"] == node_name), None)
    if existing:
        if existing["online"] or existing["address"] != address:
            raise RuntimeError("已有同名节点在线或地址不同，请检查面板中的本机节点。")
        node = api("/nodes/{}".format(existing["id"]))
    else:
        core = api("/cores/xray/versions")["latest"]
        node = api("/nodes", {"name": node_name, "address": address, "xray_version": core})
    if node["install_version"] != version:
        raise RuntimeError("已有面板版本与安装脚本不一致，请先核对面板版本。")
    if not re.fullmatch(r"[0-9a-f]{64}", node["token"]):
        raise RuntimeError("面板返回的节点令牌格式异常。")
    print("正在安装本机节点，地址 {}".format(node["address"]), flush=True)
    # 通过标准输入传递令牌，避免出现在进程列表及 Shell 历史里。
    subprocess.run(["bash", "-c", 'read -r token && source "$1" "$2" "$token" "$3"',
                    "node", str(scripts / "install-server.sh"), panel_url, version],
                   input=(node["token"] + "\n").encode(), check=True)
    return node


def wait_online(node):
    print("等待面板确认节点和 Xray 内核在线……", flush=True)
    for _ in range(60):
        status = api("/nodes/{}".format(node["id"]))
        if status["online"] and any(c["core"] == "xray" and c["online"] for c in status["cores"]):
            print("安装完成：面板、节点和 Xray 内核均已在线。")
            print("节点地址：{}。请在面板中添加所需入站。".format(node["address"]))
            return
        time.sleep(2)
    raise RuntimeError("未确认节点和内核在线，请查看 journalctl -u x-ui-server -n 50。")


try:
    with open("/run/x-ui-setup.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        address = public_address() if not node_config.exists() else None
        install_panel()
        panel_url = "http://127.0.0.1:{}".format(port)
        wait_online(setup_node())
except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError,
        http.client.HTTPException, configparser.Error) as exc:
    sys.exit("第 6 项未完成：{}".format(exc))
PYTHON
