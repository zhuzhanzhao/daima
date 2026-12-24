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
if ! command -v python3 >/dev/null || ! command -v qrencode >/dev/null; then
    if command -v apt-get >/dev/null; then
        apt-get update
        apt-get install -y python3 qrencode
    elif command -v dnf >/dev/null; then
        dnf install -y python3 qrencode
    else
        echo "请先安装 Python 3.6 或以上版本及 qrencode。" >&2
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
import base64
import configparser
import fcntl
import getpass
import http.client
import ipaddress
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

scripts, version = Path(sys.argv[1]), sys.argv[2]
panel_config = Path("/etc/x-ui/x-ui.conf")
node_config = Path("/etc/x-ui-server/server.conf")
node_name = "本机节点"
session = ""


def api(path, body=None, method=None, raw=False):
    # 只连接本机面板，避免代理、重定向和命令行参数泄漏凭据。
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
    headers = {"Content-Type": "application/json"}
    if session and not raw:
        headers["Authorization"] = "Bearer " + session
    try:
        conn.request(method or ("POST" if body is not None else "GET"), "/api" + path,
                     json.dumps(body) if body is not None else None, headers)
        response = conn.getresponse()
        if response.status != 200:
            label = "订阅检查" if raw else path
            raise RuntimeError("面板接口 {} 返回 HTTP {}".format(label, response.status))
        return response.read() if raw else json.load(response)["data"]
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
        # 面板生成的安装命令可能使用本机公网地址，而非 127.0.0.1。
        bound = urlsplit(local["panel_url"])
        for item in nodes:
            node = api("/nodes/{}".format(item["id"]))
            if node["token"] == local["token"]:
                if bound.hostname not in ("127.0.0.1", "localhost", "::1", node["address"]) or bound.port != port:
                    raise RuntimeError("已有节点连接其他面板，已停止操作。")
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
            print("面板、节点和 Xray 内核均已在线。")
            return
        time.sleep(2)
    raise RuntimeError("未确认节点和内核在线，请查看 journalctl -u x-ui-server -n 50。")


def ensure_inbound(node):
    path = "/nodes/{}/inbounds".format(node["id"])
    rows = api(path)
    ports = [row["port"] for row in rows if row["enabled"] and
             (not row["listen"] or not ipaddress.ip_address(row["listen"]).is_loopback)]
    if ports:
        return ports
    # 已有入站可能是用户特意停用的，保留其状态。
    if rows:
        raise RuntimeError("已有入站均已停用或仅监听本机，请在面板中检查。")
    with socket.socket() as probe:
        probe.bind(("", int(os.getenv("XUI_PORT", "0"))))
        inbound_port = probe.getsockname()[1]
    api(path, {"protocol": "vmess", "core": "xray", "port": inbound_port,
               "enabled": True, "transport": {"type": "tcp"}, "security": {"type": "none"}})
    print("已创建 VMess TCP 入站，端口 {}。".format(inbound_port))
    return [inbound_port]


def ensure_subscription(node):
    # 每个节点使用独立的分组和套餐。保留原有分组，避免影响已订阅的用户。
    name = "手机订阅-{}".format(node["id"])
    username = "mobile-{}".format(node["id"])
    marker = "daima:mobile:{}".format(node["id"])
    group = next((g for g in api("/groups") if g["name"] == name), None)
    if group is None:
        group = api("/groups", {"name": name, "remark": marker})
    if group["remark"] != marker or group["node_count"] > int(group["id"] in node["group_ids"]):
        raise RuntimeError("同名分组已被占用，无法保证只分享本机节点。")
    if group["id"] not in node["group_ids"]:
        fields = {key: node[key] for key in ("name", "address", "remark", "xray_version")}
        fields["group_ids"] = node["group_ids"] + [group["id"]]
        api("/nodes/{}".format(node["id"]), fields, "PUT")

    plan = next((p for p in api("/plans") if p["name"] == name), None)
    if plan is None:
        plan = api("/plans", {"name": name, "remark": marker, "group_ids": [group["id"]]})
    if plan["remark"] != marker or plan["group_ids"] != [group["id"]]:
        raise RuntimeError("同名套餐已被占用或包含其他分组，请检查套餐。")
    users = api("/users?q=" + username + "&size=100")["items"]
    user = next((u for u in users if u["username"] == username), None)
    if user is None:
        user = api("/users", {"username": username, "remark": marker, "role": "user",
                              "enabled": True, "plan_id": plan["id"]})
    if user["remark"] != marker or user["role"] != "user" or user["plan_id"] != plan["id"]:
        raise RuntimeError("同名用户已被占用或套餐已变更，请检查用户列表。")
    if user["status"] != "active":
        raise RuntimeError("订阅用户不可用，请在用户列表检查账号状态。")
    token = api("/users/{}/subscription".format(user["id"]))["token"]
    if not re.fullmatch(r"[0-9a-f]{64}", token):
        raise RuntimeError("订阅令牌格式异常。")
    path = "/sub/" + token
    # 先用与手机相同的匿名接口验证内容，再输出订阅凭据。
    links = base64.b64decode(api(path, raw=True), validate=True).decode().splitlines()
    if not links or not all("://" in link for link in links):
        raise RuntimeError("订阅没有可用节点，请检查入站配置。")
    address = node["address"]
    if ":" in address and not address.startswith("["):
        address = "[" + address + "]"
    return "http://{}:{}/api{}".format(address, port, path)


def show_qr(url, ports):
    png = Path("/root/x-ui-subscription.png")
    with tempfile.TemporaryDirectory(dir=str(png.parent)) as temp:
        filename = Path(temp) / "subscription.png"
        subprocess.run(["qrencode", "-t", "PNG", "-s", "9", "-m", "4", "-o", str(filename)],
                       input=url.encode(), check=True)
        filename.chmod(0o600)
        filename.replace(png)
    print("手机订阅地址（请勿公开）：\n" + url, flush=True)
    print("二维码图片：{}。可通过 FinalShell 下载。".format(png), flush=True)
    subprocess.run(["qrencode", "-t", "ANSIUTF8", "-m", "4", "-o", "-"],
                   input=url.encode(), check=True)
    print("请用手机客户端扫描上方二维码。订阅使用 HTTP，请仅在可信网络中导入。")
    print("手机需能访问面板端口 {} 和节点入站端口 {}。".format(port, ", ".join(map(str, ports))))


try:
    with open("/run/x-ui-setup.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        address = public_address() if not node_config.exists() else None
        install_panel()
        panel_url = "http://127.0.0.1:{}".format(port)
        node = setup_node()
        wait_online(node)
        ports = ensure_inbound(node)
        show_qr(ensure_subscription(node), ports)
except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError,
        http.client.HTTPException, configparser.Error) as exc:
    sys.exit("第 6 项未完成：{}".format(exc))
PYTHON
