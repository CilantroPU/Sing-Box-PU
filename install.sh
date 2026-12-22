#!/bin/sh
# sing-box 1.14.10 一键搭建脚本
# 节点: VLESS Reality + Hysteria2 + TUIC + AnyTLS (自签证书)
# 可选: Shadowsocks (aes-256-gcm), 跑完 4 节点后询问, 回车默认不装, 输入 y 安装
# 兼容: Ubuntu / Debian / CentOS / Alpine / Arch 等 (systemd / OpenRC / 无 init)
# 用法: curl -fsSL https://singbox.mm87.eu.org/install.sh | sh  (需 root)
#       或下载后 sh install.sh
# 端口: 运行时逐个询问, 直接回车 = 随机端口
set -e

SINGBOX_VERSION="1.14.10"
INSTALL_DIR="/opt/sing-box-nodes"
CONF_DIR="$INSTALL_DIR/conf"
BIN="/usr/local/bin/sing-box"
SVC_NAME="sing-box-nodes"

info() { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

# ---------- 必须 root ----------
if [ "$(id -u)" -ne 0 ]; then
  die "请用 root 运行: sudo sh $0"
fi

# ---------- 从终端读输入 (curl | sh 时 stdin 是脚本本身, 必须读 /dev/tty) ----------
read_tty() {
  if [ -c /dev/tty ]; then
    IFS= read -r "$1" < /dev/tty
  else
    IFS= read -r "$1"
  fi
}

# ---------- 检测系统 ----------
OS_ID="unknown"
if [ -f /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
fi

INIT="none"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  INIT="systemd"
elif command -v rc-service >/dev/null 2>&1; then
  INIT="openrc"
fi
info "系统: $OS_ID, 启动方式: $INIT"

# ---------- 纯 IPv6 检测与常驻 IPv4 出口 (与 sb 内同名函数保持一致) ----------
have_ipv4() {
# 有 IPv4 出口返回 0 (两个端点任一通即可)
curl -4 -fsS --max-time 6 -o /dev/null https://api.ipify.org 2>/dev/null && return 0
curl -4 -fsS --max-time 6 -o /dev/null https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null && return 0
return 1
}

setup_v4exit() {
# 纯 IPv6 机器常驻 IPv4 出口 (改编自 Otis 提供的 v4.txt 方案):
# usque 从 GitHub 仓库拉取 (raw 主源, sb.shabby.skin 反代与 jsDelivr 双栈兜底), 注册 WARP 后装常驻服务 + 默认 v4 路由服务
# 已有 IPv4 出口则跳过; 出口建立成功返回 0
have_ipv4 && { echo "本机已有 IPv4 出口, 无需设置"; return 0; }
[ -e /dev/net/tun ] || { echo "无法建立 IPv4 出口: 无 /dev/net/tun (容器未映射 tun 设备时常见)"; return 1; }
if command -v ip >/dev/null 2>&1; then
if ip tuntap add dev sbv4test0 mode tun 2>/dev/null; then
ip link del sbv4test0 2>/dev/null || true
else
echo "无法建立 IPv4 出口: 无权创建 tun 设备 (容器缺 NET_ADMIN 权限时常见)"
return 1
fi
fi
_ua=""
case "$(uname -m)" in
x86_64|amd64) _ua="amd64";;
aarch64|arm64) _ua="arm64";;
*) echo "无法建立 IPv4 出口: 不支持的架构 $(uname -m)"; return 1;;
esac
if [ ! -x /usr/local/bin/usque ]; then
echo "正在下载 usque (GitHub 仓库)..."
_ut=$(mktemp -d)
if ! curl -fsSL --max-time 90 -o "$_ut/usque.gz" "https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/tools/usque-linux-$_ua.gz" \
&& ! curl -fsSL --max-time 90 -o "$_ut/usque.gz" "https://sb.shabby.skin/tools/usque-linux-$_ua.gz" \
&& ! curl -fsSL --max-time 90 -o "$_ut/usque.gz" "https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/tools/usque-linux-$_ua.gz"; then
rm -rf "$_ut"; echo "usque 下载失败"; return 1
fi
if ! gzip -dc "$_ut/usque.gz" > /usr/local/bin/usque 2>/dev/null; then
rm -rf "$_ut"; echo "usque 下载失败"; return 1
fi
rm -rf "$_ut"
chmod +x /usr/local/bin/usque
fi
if [ ! -f /usr/local/etc/usque/config.json ]; then
echo "正在注册 WARP 账号..."
_ut=$(mktemp -d)
if ! (cd "$_ut" && /usr/local/bin/usque register -a >/dev/null 2>&1) || [ ! -f "$_ut/config.json" ]; then
rm -rf "$_ut"; echo "WARP 注册失败"; return 1
fi
mkdir -p /usr/local/etc/usque
cp "$_ut/config.json" /usr/local/etc/usque/config.json
chmod 600 /usr/local/etc/usque/config.json
rm -rf "$_ut"
fi
case "$INIT" in
systemd)
cat > /etc/systemd/system/usque.service <<'UEOF'
[Unit]
Description=usque WARP tunnel (IPv4 exit for IPv6-only host)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/usque -c /usr/local/etc/usque/config.json nativetun -6
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UEOF
cat > /etc/systemd/system/ipv42tun.service <<'REOF'
[Unit]
Description=Default IPv4 route via usque tun0
After=network-online.target usque.service
Wants=network-online.target
Requires=usque.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'i=0; while [ $i -lt 30 ]; do ip -4 link show dev tun0 >/dev/null 2>&1 && break; i=$((i+1)); sleep 1; done; ip -4 route replace default dev tun0 metric 50'

[Install]
WantedBy=multi-user.target
REOF
systemctl daemon-reload
systemctl enable --now usque.service >/dev/null 2>&1
systemctl enable --now ipv42tun.service >/dev/null 2>&1
;;
openrc)
cat > /etc/init.d/usque <<'UEOF'
#!/sbin/openrc-run
name="usque"
description="usque WARP tunnel (IPv4 exit for IPv6-only host)"
command="/usr/local/bin/usque"
command_args="-c /usr/local/etc/usque/config.json nativetun -6"
command_background=true
pidfile="/run/usque.pid"
depend() {
    need net
}

remove_v4exit() {
# 清理常驻 IPv4 出口 (路由 + usque 服务 + 二进制与配置), 卸载时调用
ip -4 route del default dev tun0 2>/dev/null || true
case "$INIT" in
systemd)
systemctl disable --now ipv42tun.service >/dev/null 2>&1 || true
systemctl disable --now usque.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/usque.service /etc/systemd/system/ipv42tun.service
systemctl daemon-reload 2>/dev/null || true
;;
openrc)
rc-service usque stop >/dev/null 2>&1 || true
rc-update del usque default >/dev/null 2>&1 || true
rm -f /etc/init.d/usque /etc/local.d/ipv42tun.start
;;
*)
pkill -f "usque.*nativetun" 2>/dev/null || true
;;
esac
rm -f /usr/local/bin/usque
rm -rf /usr/local/etc/usque
}
UEOF
chmod +x /etc/init.d/usque
rc-update add usque default >/dev/null 2>&1
rc-service usque restart >/dev/null 2>&1 || rc-service usque start >/dev/null 2>&1
mkdir -p /etc/local.d
cat > /etc/local.d/ipv42tun.start <<'REOF'
#!/bin/sh
i=0
while [ $i -lt 30 ]; do
  ip -4 link show dev tun0 >/dev/null 2>&1 && break
  i=$((i+1)); sleep 1
done
ip -4 route replace default dev tun0 metric 50 2>/dev/null
REOF
chmod +x /etc/local.d/ipv42tun.start
rc-update add local default >/dev/null 2>&1
/etc/local.d/ipv42tun.start
;;
*)
echo "无 systemd/OpenRC, 无法设置常驻服务; usque 二进制与配置已就位, 可手动运行:"
echo "  usque -c /usr/local/etc/usque/config.json nativetun -6  然后另开终端: ip -4 route add default dev tun0 metric 50"
return 1
;;
esac
_i=0
while [ "$_i" -lt 10 ]; do
sleep 2
if have_ipv4; then
echo "IPv4 出口已建立 (usque/WARP 常驻服务, 开机自启; 出口 IP 为 Cloudflare WARP)"
return 0
fi
_i=$((_i + 1))
done
echo "IPv4 出口暂未生效: usque 服务已安装并会持续重试, 稍后可用 curl -4 https://api.ipify.org 自行检查"
return 1
}

# ---------- 装依赖 (curl / openssl, Alpine 还要 gcompat 跑 glibc 二进制) ----------
install_deps() {
  need=""
  command -v curl >/dev/null 2>&1 || need="$need curl"
  command -v openssl >/dev/null 2>&1 || need="$need openssl"
  command -v jq >/dev/null 2>&1 || need="$need jq"
  # sing-box 官方二进制是 glibc 动态链接, Alpine (musl) 需 gcompat 提供加载器
  if [ "$OS_ID" = "alpine" ] && [ ! -e /lib64/ld-linux-x86-64.so.2 ]; then
    need="$need gcompat"
  fi
  if [ -z "$need" ]; then return 0; fi
  info "安装依赖:$need"
  case "$OS_ID" in
    alpine)
      apk add --no-cache $need ;;
    debian|ubuntu)
      apt-get update -qq && apt-get install -y -qq $need ;;
    centos|rhel|fedora|rocky|almalinux|oracle)
      if command -v dnf >/dev/null 2>&1; then dnf install -y -q $need;
      else yum install -y -q $need; fi ;;
    arch|manjaro)
      pacman -Sy --noconfirm --needed $need ;;
    *)
      warn "未知发行版, 请手动安装:$need 后重跑"
      exit 1 ;;
  esac
}
# ---------- 已安装且正在运行 -> 直接进菜单, 不重装节点 ----------
if [ -x /usr/local/bin/sb ] && [ -f "$INSTALL_DIR/config.json" ]; then
  _already_running=0
  case "$INIT" in
    systemd)
      if systemctl is-active --quiet "$SVC_NAME"; then _already_running=1; fi
      ;;
    openrc)
      if rc-service "$SVC_NAME" status 2>/dev/null | grep -qi "started"; then _already_running=1; fi
      ;;
    *)
      if pgrep -f "sing-box run -c $INSTALL_DIR/config.json" >/dev/null; then _already_running=1; fi
      ;;
  esac
  if [ "$_already_running" = "1" ]; then
    echo "检测到 sing-box 正在运行, 直接进入管理菜单 (不重装节点)..."
    exec /usr/local/bin/sb
  fi
fi

# ---------- 初始菜单 ----------
echo ""
echo "========== 自用 sing-box 一键安装 =========="
echo " 1) 安装"
echo " 2) 退出"
echo "=============================================="
printf "请选择 [1-2]: "
read_tty INSTALL_CHOICE
case "$INSTALL_CHOICE" in
  1) ;;
  2) echo "已退出"; exit 0;;
  *) echo "无效选择"; exit 1;;
esac

install_deps

# ---------- 随机端口 ----------
random_port() {
  if command -v shuf >/dev/null 2>&1; then
    shuf -i 10000-60000 -n 1
    return
  fi
  # 无 shuf 时用 /dev/urandom
  n=$(od -An -tu2 -N2 /dev/urandom 2>/dev/null | tr -d ' ')
  [ -z "$n" ] && n=12345
  echo $((10000 + n % 50001))
}

port_in_use() {
  _p="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tln 2>/dev/null | grep -q ":${_p} " && return 0
    ss -uln 2>/dev/null | grep -q ":${_p} " && return 0
    return 1
  fi
  _hex=$(printf '%04X' "$_p")
  grep -qi ":${_hex} " /proc/net/tcp /proc/net/udp 2>/dev/null && return 0
  return 1
}

# 注意: 提示语一律走 stderr, 只有最后的端口号走 stdout (否则 $(...) 会把提示语也吞进变量)
ask_port() {
  _name="$1"
  while true; do
    printf '请输入 %s 端口 (直接回车=随机): ' "$_name" >&2
    read_tty _in
    if [ -z "$_in" ]; then
      _p=$(random_port)
      _t=0
      while port_in_use "$_p" && [ "$_t" -lt 20 ]; do
        _p=$(random_port); _t=$((_t + 1))
      done
      echo "  -> 随机端口: $_p" >&2
      echo "$_p"
      return
    fi
    case "$_in" in
      *[!0-9]*) echo "  端口必须是数字" >&2; continue ;;
    esac
    if [ "$_in" -lt 1 ] || [ "$_in" -gt 65535 ]; then
      echo "  端口范围 1-65535" >&2; continue
    fi
    if port_in_use "$_in"; then
      echo "  端口 $_in 已被占用" >&2; continue
    fi
    echo "$_in"
    return
  done
}

# ---------- 节点地址 ----------
printf '节点地址 (域名或IP, 回车自动检测公网IP): '
read_tty HOST_INPUT
if [ -z "$HOST_INPUT" ]; then
  HOST=$(curl -fsS --max-time 10 https://api.ipify.org 2>/dev/null \
      || curl -fsS --max-time 10 https://ifconfig.me 2>/dev/null \
      || curl -fsS --max-time 10 https://api64.ipify.org 2>/dev/null \
      || true)
  [ -z "$HOST" ] && die "无法自动检测公网IP, 请手动输入域名或IP后重跑"
  info "自动检测到地址: $HOST"
else
  HOST="$HOST_INPUT"
fi
# IPv6 加方括号
case "$HOST" in
  *:*)
    HOST_B="[$HOST]" ;;
  *)
    HOST_B="$HOST" ;;
esac

# 纯 IPv6: 无 IPv4 出口时自动建立常驻 IPv4 出口 (usque/WARP, 改编自 v4.txt 方案); 建立失败则清理残留并终止安装 (Otis 2026-11-13 定: 出口失败没必要继续装)
if ! have_ipv4; then
  info "检测到纯 IPv6 网络 (无 IPv4 出口), 正在建立常驻 IPv4 出口..."
  if ! setup_v4exit; then
    remove_v4exit >/dev/null 2>&1 || true
    warn "安装失败: IPv4 出口建立失败, 安装终止。请处理上面提示的问题 (如容器 tun 权限) 后重新运行安装。"
    exit 1
  fi
fi

# ---------- 端口 (首次安装不提问, 直接随机) ----------
PORT_VLESS=$(random_port)
while port_in_use "$PORT_VLESS"; do
  PORT_VLESS=$(random_port)
done

# ---------- 下载 sing-box ----------
ARCH=$(uname -m)
case "$ARCH" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) die "不支持的架构: $ARCH (仅支持 amd64/arm64)" ;;
esac

TARBALL="sing-box-${SINGBOX_VERSION}-linux-${ARCH}.tar.gz"
URL_GH="https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/${TARBALL}"
URL_MIRROR="https://gh-proxy.com/https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/${TARBALL}"

URL_SLIM_GH="https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/core/v${SINGBOX_VERSION}/sing-box-linux-${ARCH}.gz"
URL_SLIM_CF="https://sb.shabby.skin/core/v${SINGBOX_VERSION}/sing-box-linux-${ARCH}.gz"
URL_SLIM_JSD="https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/core/v${SINGBOX_VERSION}/sing-box-linux-${ARCH}.gz"

mkdir -p "$INSTALL_DIR"
if ! "$BIN" version 2>/dev/null | grep -q "$SINGBOX_VERSION"; then
  cd /tmp
  # 核心选择: 回车 = 精简版 (默认); 输入任意字符 = 官方版本 (同版本号); 选择记入 core_type, 更新内核时沿用
  CORE_TYPE="slim"
  printf "核心选择: 回车安装精简版 (默认), 输入任意字符安装官方版本: "
  read_tty CORE_INPUT
  [ -n "$CORE_INPUT" ] && CORE_TYPE="official"
  _core_done=""
  if [ "$CORE_TYPE" = "official" ]; then
    info "下载 sing-box $SINGBOX_VERSION 官方版 ($ARCH)..."
    if curl -fL --connect-timeout 20 -o "$TARBALL" "$URL_GH" || { warn "GitHub 直连失败, 尝试 gh-proxy 镜像..."; curl -fL --connect-timeout 20 -o "$TARBALL" "$URL_MIRROR"; }; then
      if tar -xzf "$TARBALL" && cp "sing-box-${SINGBOX_VERSION}-linux-${ARCH}/sing-box" "$BIN"; then
        chmod +x "$BIN"
        _core_done=1
        info "官方版本核心安装完成"
      fi
    fi
    rm -rf "$TARBALL" "sing-box-${SINGBOX_VERSION}-linux-${ARCH}"
    [ -n "$_core_done" ] || warn "官方版本下载失败, 回退精简版..."
  fi
  if [ -z "$_core_done" ]; then
  # 精简版核心: 主源 GitHub 仓库, 依次经 sb.shabby.skin 反代、jsDelivr 兜底 (双栈, 纯 IPv6 机器可达); 均做 sha256 校验
  info "下载 sing-box $SINGBOX_VERSION 精简版 ($ARCH)..."
  _slim_ok=""
  for _su in "$URL_SLIM_GH" "$URL_SLIM_CF" "$URL_SLIM_JSD"; do
    if curl -fsSL --connect-timeout 20 -o "sb-slim.gz" "$_su" \
      && curl -fsSL --connect-timeout 20 -o "sb-slim.sha256" "$_su.sha256" \
      && [ "$(sha256sum "sb-slim.gz" | awk '{print $1}')" = "$(awk '{print $1}' "sb-slim.sha256")" ] \
      && gzip -dc "sb-slim.gz" > "$BIN" 2>/dev/null; then
      _slim_ok=1
      break
    fi
    rm -f "sb-slim.gz" "sb-slim.sha256"
  done
  if [ -n "$_slim_ok" ]; then
    chmod +x "$BIN"
    rm -f "sb-slim.gz" "sb-slim.sha256"
    info "精简版核心安装完成"
  else
    rm -f "sb-slim.gz" "sb-slim.sha256"
    warn "精简版下载失败, 回退 GitHub 官方版..."
    if ! curl -fL --connect-timeout 20 -o "$TARBALL" "$URL_GH"; then
      warn "GitHub 直连失败, 尝试 gh-proxy 镜像..."
      curl -fL --connect-timeout 20 -o "$TARBALL" "$URL_MIRROR" \
        || die "下载失败, 请检查网络后重跑"
    fi
    tar -xzf "$TARBALL"
    cp "sing-box-${SINGBOX_VERSION}-linux-${ARCH}/sing-box" "$BIN"
    chmod +x "$BIN"
    rm -rf "$TARBALL" "sing-box-${SINGBOX_VERSION}-linux-${ARCH}"
  fi
  fi
  printf '%s\n' "$CORE_TYPE" > "$INSTALL_DIR/core_type"
else
  info "sing-box $SINGBOX_VERSION 已安装, 跳过下载"
fi

# 屏蔽国内规则集 (菜单 8 开关用): 随仓库分发, 预先下载到本地; 失败不阻塞安装, 开启时 sb 会再补下载
mkdir -p "$INSTALL_DIR/rules"
for _rf in geosite-cn.srs geoip-cn.srs; do
  if [ ! -s "$INSTALL_DIR/rules/$_rf" ]; then
    curl -fsSL --connect-timeout 20 --max-time 60 -o "$INSTALL_DIR/rules/$_rf" "https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/rules/$_rf" \
      || curl -fsSL --connect-timeout 20 --max-time 60 -o "$INSTALL_DIR/rules/$_rf" "https://sb.shabby.skin/rules/$_rf" \
      || curl -fsSL --connect-timeout 20 --max-time 60 -o "$INSTALL_DIR/rules/$_rf" "https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/rules/$_rf" \
      || rm -f "$INSTALL_DIR/rules/$_rf"
  fi
done

# 校验二进制能跑 (Alpine 缺 gcompat 时这里会报 not found)
if ! "$BIN" version >/dev/null 2>&1; then
  if [ "$OS_ID" = "alpine" ]; then
    warn "sing-box 无法运行, 补装 gcompat 后重试..."
    apk add --no-cache gcompat
    "$BIN" version >/dev/null 2>&1 || die "安装 gcompat 后仍无法运行 sing-box"
  else
    die "sing-box 无法运行: $BIN"
  fi
fi
"$BIN" version | head -1

# ---------- 生成凭证 ----------
info "生成密钥与证书..."
KEYPAIR=$("$BIN" generate reality-keypair)
PRIVATE_KEY=$(printf '%s' "$KEYPAIR" | grep -i 'PrivateKey' | awk '{print $2}')
PUBLIC_KEY=$(printf '%s' "$KEYPAIR" | grep -i 'PublicKey' | awk '{print $2}')
[ -n "$PRIVATE_KEY" ] && [ -n "$PUBLIC_KEY" ] || die "Reality 密钥生成失败"

UUID_VLESS=$(cat /proc/sys/kernel/random/uuid)
SHORT_ID=$(openssl rand -hex 4)
SNI="www.amazon.com"

# 自签证书 (Hy2/TUIC/AnyTLS 共用)
openssl req -x509 -newkey rsa:2048 \
  -keyout "$INSTALL_DIR/cert.key" \
  -out "$INSTALL_DIR/cert.pem" \
  -days 3650 -nodes -subj "/CN=$SNI" 2>/dev/null \
  || die "自签证书生成失败"
chmod 600 "$INSTALL_DIR/cert.key"

# ---------- 写碎片 (每个协议一个函数, 参数: tag 端口 凭证...) ----------
# Reality SNI 随机池 (amazon 有 AAAA; filecloud/pcloud 为纯 IPv4 站, 无 IPv4 出口时强制 amazon)
pick_reality_sni() {
if ! have_ipv4; then echo "www.amazon.com"; return; fi
_n=$(od -An -tu2 -N2 /dev/urandom 2>/dev/null | tr -d ' ')
[ -z "$_n" ] && _n=0
case $((_n % 3)) in
0) echo "www.amazon.com";;
1) echo "www.filecloud.com";;
*) echo "www.pcloud.com";;
esac
}

write_frag_vless() {
  # $1=tag $2=port $3=uuid $4=private_key $5=short_id
  _sni=$(pick_reality_sni)
  cat > "$CONF_DIR/$1.json" <<EOF
{
  "type": "vless",
  "tag": "$1",
  "listen": "::",
  "listen_port": $2,
  "users": [{ "uuid": "$3", "flow": "xtls-rprx-vision" }],
  "tls": {
    "enabled": true,
    "server_name": "$_sni",
    "reality": {
      "enabled": true,
      "handshake": { "server": "$_sni", "server_port": 443 },
      "private_key": "$4",
      "short_id": ["$5"]
    }
  }
}
EOF
}

write_frag_hy2() {
  # $1=tag $2=port $3=password
  cat > "$CONF_DIR/$1.json" <<EOF
{
  "type": "hysteria2",
  "tag": "$1",
  "listen": "::",
  "listen_port": $2,
  "users": [{ "password": "$3" }],
  "tls": {
    "enabled": true,
    "server_name": "$SNI",
    "certificate_path": "$INSTALL_DIR/cert.pem",
    "key_path": "$INSTALL_DIR/cert.key"
  }
}
EOF
}

write_frag_tuic() {
  # $1=tag $2=port $3=uuid $4=password
  cat > "$CONF_DIR/$1.json" <<EOF
{
  "type": "tuic",
  "tag": "$1",
  "listen": "::",
  "listen_port": $2,
  "users": [{ "uuid": "$3", "password": "$4" }],
  "congestion_control": "bbr",
  "tls": {
    "enabled": true,
    "server_name": "$SNI",
    "alpn": ["h3"],
    "certificate_path": "$INSTALL_DIR/cert.pem",
    "key_path": "$INSTALL_DIR/cert.key"
  }
}
EOF
}

write_frag_anytls() {
  # $1=tag $2=port $3=password
  cat > "$CONF_DIR/$1.json" <<EOF
{
  "type": "anytls",
  "tag": "$1",
  "listen": "::",
  "listen_port": $2,
  "users": [{ "password": "$3" }],
  "tls": {
    "enabled": true,
    "server_name": "$SNI",
    "certificate_path": "$INSTALL_DIR/cert.pem",
    "key_path": "$INSTALL_DIR/cert.key"
  }
}
EOF
}

write_frag_ss() {
  # $1=tag $2=port $3=password
  cat > "$CONF_DIR/$1.json" <<EOF
{
  "type": "shadowsocks",
  "tag": "$1",
  "listen": "::",
  "listen_port": $2,
  "method": "aes-256-gcm",
  "password": "$3"
}
EOF
}


# ---------- 合并碎片 -> config.json ----------
assemble_config() {
  set -- "$CONF_DIR"/*.json
  [ -f "$1" ] || die "conf/ 下没有任何节点碎片"
  _strat=""
  [ -f "$INSTALL_DIR/domain_strategy" ] && _strat=$(cat "$INSTALL_DIR/domain_strategy" 2>/dev/null)
  case "$_strat" in prefer_ipv4|prefer_ipv6) ;; *) _strat="" ;; esac
  _blockcn=""
  [ -f "$INSTALL_DIR/block_cn" ] && _blockcn="on"
  jq -s --arg strat "$_strat" --arg blockcn "$_blockcn" --arg rulesdir "$INSTALL_DIR/rules" '({log: {level: "info", timestamp: true}, inbounds: ., outbounds: [{type: "direct", tag: "direct"}], route: {final: "direct"}} + (if $strat != "" then {dns: {strategy: $strat}} else {} end) + (if $blockcn == "on" then {route: {final: "direct", rule_set: [{type: "local", tag: "geosite-cn", format: "binary", path: ($rulesdir + "/geosite-cn.srs")}, {type: "local", tag: "geoip-cn", format: "binary", path: ($rulesdir + "/geoip-cn.srs")}], rules: [{rule_set: ["geosite-cn", "geoip-cn"], action: "reject"}]}} else {} end))' "$CONF_DIR"/*.json > "$INSTALL_DIR/config.json" \
    || die "合并配置失败"
  "$BIN" check -c "$INSTALL_DIR/config.json" || die "配置校验失败"
}

info "写入节点碎片: $INSTALL_DIR/conf/"
mkdir -p "$CONF_DIR"
write_frag_vless "vless-reality" "$PORT_VLESS" "$UUID_VLESS" "$PRIVATE_KEY" "$SHORT_ID"
printf '%s' "$PUBLIC_KEY" > "$CONF_DIR/vless-reality.pub"
assemble_config
# Reality 实际 SNI 以碎片为准 (write_frag_vless 内随机抽取, 与固定 $SNI 可能不同; 输出链接须用实际值)
REALITY_SNI=$(jq -r '.tls.server_name' "$CONF_DIR/vless-reality.json")

# ---------- 重启服务 ----------
restart_service() {
  case "$INIT" in
    systemd)
      systemctl restart "$SVC_NAME"
      sleep 2
      systemctl is-active --quiet "$SVC_NAME" || die "服务启动失败"
      ;;
    openrc)
      rc-service "$SVC_NAME" restart
      sleep 2
      rc-service "$SVC_NAME" status | grep -qi "started" || die "服务启动失败"
      ;;
    *)
      pkill -f "sing-box run -c $INSTALL_DIR/config.json" 2>/dev/null || true
      sleep 1
      nohup "$BIN" run -c "$INSTALL_DIR/config.json" \
        > "$INSTALL_DIR/sing-box.log" 2>&1 &
      sleep 2
      pgrep -f "sing-box run -c $INSTALL_DIR/config.json" >/dev/null \
        || die "后台启动失败, 见 $INSTALL_DIR/sing-box.log"
      ;;
  esac
}

info "设置开机自启并启动 (启动方式: $INIT)..."
case "$INIT" in
  systemd)
    cat > "/etc/systemd/system/${SVC_NAME}.service" <<EOF
[Unit]
Description=sing-box nodes (Reality/Hy2/TUIC/AnyTLS)
After=network.target
Wants=network.target

[Service]
Type=simple
ExecStart=$BIN run -c $INSTALL_DIR/config.json
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$SVC_NAME" >/dev/null 2>&1
    restart_service
    ;;
  openrc)
    cat > "/etc/init.d/$SVC_NAME" <<EOF
#!/sbin/openrc-run
name="$SVC_NAME"
description="sing-box nodes (Reality/Hy2/TUIC/AnyTLS)"
command="$BIN"
command_args="run -c $INSTALL_DIR/config.json"
command_background=true
pidfile="/run/${SVC_NAME}.pid"
depend() {
    need net
    after firewall
}
EOF
    chmod +x "/etc/init.d/$SVC_NAME"
    rc-update add "$SVC_NAME" default >/dev/null 2>&1
    restart_service
    ;;
  *)
    warn "未检测到 systemd/OpenRC, 改用 nohup 后台运行 + cron 开机自启"
    if command -v crontab >/dev/null 2>&1; then
      (crontab -l 2>/dev/null | grep -v "$INSTALL_DIR/config.json"; \
       echo "@reboot $BIN run -c $INSTALL_DIR/config.json > $INSTALL_DIR/sing-box.log 2>&1 &") \
       | crontab -
    fi
    restart_service
    ;;
esac



# ---------- 安装管理脚本 sb (菜单: 添加/更改/查看/删除配置) ----------
info "安装管理脚本: /usr/local/bin/sb"
cat > /usr/local/bin/sb <<'SB_EOF'
#!/bin/sh
# sing-box 节点管理脚本 (sb)
# 菜单: 1) 添加配置 2) 更改配置 3) 查看配置 4) 删除配置 5) 运行管理 6) 版本更新 (更新内核/更新脚本) 7) 安装加速 (BBR/eBPF) 8) 出口设置 (IPv4/IPv6 优先/屏蔽回国流量) 9) 卸载脚本
# 支持的协议 (9 种): TUIC / Naive / AnyTLS / Socks 5 / Snell v6 / Hysteria2 / Shadowsocks(aes-256-gcm/2022-blake3-aes-256-gcm) / VLESS Reality / Direct(端口转发, TCP+UDP)
# 用法: sb (无参数出菜单)
set -e

INSTALL_DIR="/opt/sing-box-nodes"
CONF_DIR="$INSTALL_DIR/conf"
EGRESS_FILE="$INSTALL_DIR/domain_strategy"
BLOCKCN_FILE="$INSTALL_DIR/block_cn"
RULES_DIR="$INSTALL_DIR/rules"
CORE_TYPE_FILE="$INSTALL_DIR/core_type"
BIN="/usr/local/bin/sing-box"
SVC_NAME="sing-box-nodes"
SNI="www.amazon.com"
SB_VERSION="1.10.6"

info() { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die() { printf '[x] %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] && die "请用 root 运行: sudo sb"
command -v jq >/dev/null 2>&1 || die "需要 jq, 请先运行 install.sh 安装"
[ -d "$CONF_DIR" ] || die "未找到配置目录 $CONF_DIR, 请先运行 install.sh 安装节点"

# ---------- 从终端读输入 ----------
read_tty() {
if [ -c /dev/tty ]; then
IFS= read -r "$1" < /dev/tty
else
IFS= read -r "$1"
fi
}

# ---------- 检测启动方式 ----------
INIT="none"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
INIT="systemd"
elif command -v rc-service >/dev/null 2>&1; then
INIT="openrc"
fi

# ---------- 节点地址 (从 info.txt 读, 读不到则自动检测) ----------
get_host() {
HOST=""
if [ -f "$INSTALL_DIR/info.txt" ]; then
HOST=$(grep '^地址:' "$INSTALL_DIR/info.txt" 2>/dev/null | head -1 | sed 's/^地址: *//')
fi
if [ -z "$HOST" ]; then
HOST=$(curl -fsS --max-time 10 https://api.ipify.org 2>/dev/null \
|| curl -fsS --max-time 10 https://api64.ipify.org 2>/dev/null \
|| true)
fi
[ -n "$HOST" ] || die "无法确定节点地址"
case "$HOST" in
*:*)
HOST_B="[$HOST]";;
*)
HOST_B="$HOST";;
esac
}

# ---------- 随机端口 / 端口占用 ----------
random_port() {
if command -v shuf >/dev/null 2>&1; then
shuf -i 10000-60000 -n 1
return
fi
n=$(od -An -tu2 -N2 /dev/urandom 2>/dev/null | tr -d ' ')
[ -z "$n" ] && n=12345
echo $((10000 + n % 50001))
}

port_in_use() {
_p="$1"
if command -v ss >/dev/null 2>&1; then
ss -tln 2>/dev/null | grep -q ":${_p} " && return 0
ss -uln 2>/dev/null | grep -q ":${_p} " && return 0
return 1
fi
_hex=$(printf '%04X' "$_p")
grep -qi ":${_hex} " /proc/net/tcp /proc/net/udp 2>/dev/null && return 0
return 1
}

# 提示语走 stderr, 只有端口号走 stdout
ask_port() {
_name="$1"
while true; do
printf '请输入 %s 端口 (直接回车=随机): ' "$_name" >&2
read_tty _in
if [ -z "$_in" ]; then
_p=$(random_port)
_t=0
while port_in_use "$_p" && [ "$_t" -lt 20 ]; do
_p=$(random_port); _t=$((_t + 1))
done
echo " -> 随机端口: $_p" >&2
echo "$_p"
return
fi
case "$_in" in
*[!0-9]*) echo " 端口必须是数字" >&2; continue;;
esac
if [ "$_in" -lt 1 ] || [ "$_in" -gt 65535 ]; then
echo " 端口范围 1-65535" >&2; continue
fi
if port_in_use "$_in"; then
echo " 端口 $_in 已被占用" >&2; continue
fi
echo "$_in"
return
done
}

# ---------- 节点列表 ----------
node_count() {
_c=0
for _f in "$CONF_DIR"/*.json; do
[ -f "$_f" ] && _c=$((_c + 1))
done
echo "$_c"
}

node_tag_by_index() {
# $1=序号(从 1 起), 输出对应 tag
_i=0
for _f in "$CONF_DIR"/*.json; do
[ -f "$_f" ] || continue
_i=$((_i + 1))
if [ "$_i" = "$1" ]; then
basename "$_f" .json
return 0
fi
done
return 1
}

# ---------- 网络工具 (纯 IPv6 检测 / 域名解析校验 / GitHub 临时通道) ----------
have_ipv4() {
# 有 IPv4 出口返回 0 (两个端点任一通即可)
curl -4 -fsS --max-time 6 -o /dev/null https://api.ipify.org 2>/dev/null && return 0
curl -4 -fsS --max-time 6 -o /dev/null https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null && return 0
return 1
}

check_domain_local() {
# $1=域名: 解析结果包含本机地址 ($HOST) 才算通过
[ "$1" = "$HOST" ] && return 0
_ips=$(getent hosts "$1" 2>/dev/null | awk '{print $1}' | sort -u)
if [ -z "$_ips" ]; then
_ips=$( { curl -fsS --max-time 8 "https://dns.google/resolve?name=$1&type=A" 2>/dev/null | jq -r '.Answer[]?.data'; curl -fsS --max-time 8 "https://dns.google/resolve?name=$1&type=AAAA" 2>/dev/null | jq -r '.Answer[]?.data'; } 2>/dev/null | grep -E '^[0-9a-fA-F.:]+$' | sort -u)
fi
for _ip in $_ips; do
[ "$_ip" = "$HOST" ] && return 0
done
return 1
}

gh64_on() {
# 临时给 GitHub 域名写 NAT64 解析 (志愿者网关), 用完 gh64_off 清除
grep -q "# singbox-gh64 begin" /etc/hosts 2>/dev/null && return 0
{
echo "# singbox-gh64 begin"
echo "2a01:4f8:c010:d56::2 github.com"
echo "2a01:4f8:c010:d56::3 api.github.com"
echo "2a01:4f8:c010:d56::4 codeload.github.com"
echo "2a01:4f8:c010:d56::6 ghcr.io"
echo "2a01:4f8:c010:d56::7 pkg.github.com npm.pkg.github.com maven.pkg.github.com nuget.pkg.github.com rubygems.pkg.github.com"
echo "2a01:4f8:c010:d56::8 uploads.github.com"
echo "2606:50c0:8000::133 objects.githubusercontent.com www.objects.githubusercontent.com release-assets.githubusercontent.com gist.githubusercontent.com repository-images.githubusercontent.com camo.githubusercontent.com private-user-images.githubusercontent.com avatars0.githubusercontent.com avatars1.githubusercontent.com avatars2.githubusercontent.com avatars3.githubusercontent.com cloud.githubusercontent.com desktop.githubusercontent.com support.github.com"
echo "2606:50c0:8000::154 support-assets.githubassets.com github.githubassets.com opengraph.githubassets.com github-registry-files.githubusercontent.com github-cloud.githubusercontent.com"
echo "# singbox-gh64 end"
} >> /etc/hosts
}

gh64_off() {
sed -i '/# singbox-gh64 begin/,/# singbox-gh64 end/d' /etc/hosts 2>/dev/null || true
}

usque_begin() {
# 从 GitHub 仓库拉 usque (raw 主源, 反代/jsDelivr 双栈兜底), 注册 WARP 并拉起临时 tun; 成功返回 0, 通道保持到 usque_end
UTMP=$(mktemp -d)
case "$(uname -m)" in
x86_64|amd64) _ua="amd64";;
aarch64|arm64) _ua="arm64";;
*) rm -rf "$UTMP"; return 1;;
esac
if ! curl -fsSL --max-time 90 -o "$UTMP/usque.gz" "https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/tools/usque-linux-$_ua.gz" \
&& ! curl -fsSL --max-time 90 -o "$UTMP/usque.gz" "https://sb.shabby.skin/tools/usque-linux-$_ua.gz" \
&& ! curl -fsSL --max-time 90 -o "$UTMP/usque.gz" "https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/tools/usque-linux-$_ua.gz"; then
rm -rf "$UTMP"; return 1
fi
gzip -dc "$UTMP/usque.gz" > "$UTMP/usque" 2>/dev/null && chmod +x "$UTMP/usque" || { rm -rf "$UTMP"; return 1; }
(cd "$UTMP" && ./usque register -a >/dev/null 2>&1) || { rm -rf "$UTMP"; return 1; }
(cd "$UTMP" && exec ./usque nativetun > usque.log 2>&1) &
UPID=$!
_i=0
while [ "$_i" -lt 10 ]; do
sleep 2
have_ipv4 && return 0
_i=$((_i + 1))
done
usque_end
return 1
}

usque_end() {
[ -n "$UPID" ] && kill "$UPID" 2>/dev/null
[ -n "$UTMP" ] && rm -rf "$UTMP"
UPID=""
UTMP=""
}

remove_v4exit() {
# 清理常驻 IPv4 出口 (路由 + usque 服务 + 二进制与配置), 卸载时调用
ip -4 route del default dev tun0 2>/dev/null || true
case "$INIT" in
systemd)
systemctl disable --now ipv42tun.service >/dev/null 2>&1 || true
systemctl disable --now usque.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/usque.service /etc/systemd/system/ipv42tun.service
systemctl daemon-reload 2>/dev/null || true
;;
openrc)
rc-service usque stop >/dev/null 2>&1 || true
rc-update del usque default >/dev/null 2>&1 || true
rm -f /etc/init.d/usque /etc/local.d/ipv42tun.start
;;
*)
pkill -f "usque.*nativetun" 2>/dev/null || true
;;
esac
rm -f /usr/local/bin/usque
rm -rf /usr/local/etc/usque
}

restart_service_wait() {
# 与 restart_service 相同, 但不 die: 等待服务稳定运行 (PID 连续两次不变) 后返回 0, 超时返回 1
# Naive 的 ACME 签发在启动阶段进行且耗时, 普通 sleep 2 判断不了
case "$INIT" in
systemd) systemctl restart "$SVC_NAME" 2>/dev/null || return 1;;
openrc) rc-service "$SVC_NAME" restart 2>/dev/null || return 1;;
*)
pkill -f "sing-box run -c $INSTALL_DIR/config.json" 2>/dev/null || true
sleep 1
nohup "$BIN" run -c "$INSTALL_DIR/config.json" > "$INSTALL_DIR/sing-box.log" 2>&1 &
;;
esac
_lastpid=""
_i=0
while [ "$_i" -lt 10 ]; do
sleep 3
if svc_is_active; then
case "$INIT" in
systemd) _pid=$(systemctl show -p MainPID --value "$SVC_NAME" 2>/dev/null);;
*) _pid=$(pgrep -f "sing-box run -c $INSTALL_DIR/config.json" | head -1);;
esac
if [ -n "$_pid" ] && [ "$_pid" != "0" ] && [ "$_pid" = "$_lastpid" ]; then
return 0
fi
_lastpid="$_pid"
else
_lastpid=""
fi
_i=$((_i + 1))
done
return 1
}

proto_name() {
# $1=type, 输出中文协议名
case "$1" in
vless) echo "VLESS Reality";;
hysteria2) echo "Hysteria2";;
tuic) echo "TUIC";;
naive) echo "Naive";;
anytls) echo "AnyTLS";;
socks) echo "Socks 5";;
shadowsocks) echo "Shadowsocks";;
snell) echo "Snell v6";;
direct) echo "Direct";;
*) echo "$1";;
esac
}

list_nodes() {
_i=0
for _f in "$CONF_DIR"/*.json; do
[ -f "$_f" ] || continue
_i=$((_i + 1))
_tag=$(basename "$_f" .json)
_type=$(jq -r '.type' "$_f")
_port=$(jq -r '.listen_port' "$_f")
_pname=$(proto_name "$_type")
if [ "$_type" = "shadowsocks" ] && [ "$(jq -r '.method' "$_f")" = "2022-blake3-aes-256-gcm" ]; then
_pname="Shadowsocks 2022"
fi
if [ "$_type" = "hysteria2" ] && _r=$(hop_range "$_tag"); then
printf ' \033[38;5;208m%s)\033[0m %s (%s, 端口 %s, 跳跃 %s-%s)\n' "$_i" "$_tag" "$_pname" "$_port" "${_r%% *}" "${_r##* }"
else
printf ' \033[38;5;208m%s)\033[0m %s (%s, 端口 %s)\n' "$_i" "$_tag" "$_pname" "$_port"
fi
done
}

# ---------- 合并碎片 -> config.json ----------
assemble_config() {
set -- "$CONF_DIR"/*.json
[ -f "$1" ] || die "conf/ 下没有任何节点碎片"
_strat=""
[ -f "$EGRESS_FILE" ] && _strat=$(cat "$EGRESS_FILE" 2>/dev/null)
case "$_strat" in prefer_ipv4|prefer_ipv6) ;; *) _strat="" ;; esac
_blockcn=""
[ -f "$BLOCKCN_FILE" ] && _blockcn="on"
jq -s --arg strat "$_strat" --arg blockcn "$_blockcn" --arg rulesdir "$RULES_DIR" '({log: {level: "info", timestamp: true}, inbounds:., outbounds: [{type: "direct", tag: "direct"}], route: {final: "direct"}} + (if $strat != "" then {dns: {strategy: $strat}} else {} end) + (if $blockcn == "on" then {route: {final: "direct", rule_set: [{type: "local", tag: "geosite-cn", format: "binary", path: ($rulesdir + "/geosite-cn.srs")}, {type: "local", tag: "geoip-cn", format: "binary", path: ($rulesdir + "/geoip-cn.srs")}], rules: [{rule_set: ["geosite-cn", "geoip-cn"], action: "reject"}]}} else {} end))' "$CONF_DIR"/*.json > "$INSTALL_DIR/config.json" \
|| die "合并配置失败"
"$BIN" check -c "$INSTALL_DIR/config.json" || die "配置校验失败"
}

# ---------- 服务启停 ----------
svc_is_active() {
case "$INIT" in
systemd) systemctl is-active --quiet "$SVC_NAME";;
openrc) rc-service "$SVC_NAME" status 2>/dev/null | grep -qi "started";;
*) pgrep -f "sing-box run -c $INSTALL_DIR/config.json" >/dev/null;;
esac
}

start_service() {
case "$INIT" in
systemd)
systemctl start "$SVC_NAME"
sleep 2
svc_is_active || die "启动失败"
;;
openrc)
rc-service "$SVC_NAME" start
sleep 2
svc_is_active || die "启动失败"
;;
*)
if svc_is_active; then
echo "服务已在运行"
return
fi
nohup "$BIN" run -c "$INSTALL_DIR/config.json" \
> "$INSTALL_DIR/sing-box.log" 2>&1 &
sleep 2
svc_is_active || die "后台启动失败, 见 $INSTALL_DIR/sing-box.log"
;;
esac
echo "服务已启动"
}

stop_service() {
case "$INIT" in
systemd)
systemctl stop "$SVC_NAME"
sleep 1
if svc_is_active; then die "停止失败"; else echo "服务已停止"; fi
;;
openrc)
rc-service "$SVC_NAME" stop
sleep 1
if svc_is_active; then die "停止失败"; else echo "服务已停止"; fi
;;
*)
pkill -f "sing-box run -c $INSTALL_DIR/config.json" 2>/dev/null || true
sleep 1
if svc_is_active; then die "停止失败"; else echo "服务已停止"; fi
;;
esac
}

restart_service() {
case "$INIT" in
systemd)
systemctl restart "$SVC_NAME"
sleep 2
svc_is_active || die "服务启动失败"
;;
openrc)
rc-service "$SVC_NAME" restart
sleep 2
svc_is_active || die "服务启动失败"
;;
*)
pkill -f "sing-box run -c $INSTALL_DIR/config.json" 2>/dev/null || true
sleep 1
nohup "$BIN" run -c "$INSTALL_DIR/config.json" \
> "$INSTALL_DIR/sing-box.log" 2>&1 &
sleep 2
svc_is_active || die "后台启动失败, 见 $INSTALL_DIR/sing-box.log"
;;
esac
}

# ---------- 写碎片 (每个协议一个函数, 参数: tag 端口 凭证...) ----------
# Reality SNI 随机池 (amazon 有 AAAA; filecloud/pcloud 为纯 IPv4 站, 无 IPv4 出口时强制 amazon)
pick_reality_sni() {
if ! have_ipv4; then echo "www.amazon.com"; return; fi
_n=$(od -An -tu2 -N2 /dev/urandom 2>/dev/null | tr -d ' ')
[ -z "$_n" ] && _n=0
case $((_n % 3)) in
0) echo "www.amazon.com";;
1) echo "www.filecloud.com";;
*) echo "www.pcloud.com";;
esac
}

write_frag_vless() {
# $1=tag $2=port $3=uuid $4=private_key $5=short_id
_sni=$(pick_reality_sni)
cat > "$CONF_DIR/$1.json" <<EOF
{
"type": "vless",
"tag": "$1",
"listen": "::",
"listen_port": $2,
"users": [{ "uuid": "$3", "flow": "xtls-rprx-vision"}],
"tls": {
"enabled": true,
"server_name": "$_sni",
"reality": {
"enabled": true,
"handshake": { "server": "$_sni", "server_port": 443},
"private_key": "$4",
"short_id": ["$5" ]
}
}
}
EOF
}

write_frag_hy2() {
# $1=tag $2=port $3=password
cat > "$CONF_DIR/$1.json" <<EOF
{
"type": "hysteria2",
"tag": "$1",
"listen": "::",
"listen_port": $2,
"users": [{ "password": "$3"}],
"tls": {
"enabled": true,
"server_name": "$SNI",
"certificate_path": "$INSTALL_DIR/cert.pem",
"key_path": "$INSTALL_DIR/cert.key"
}
}
EOF
}

write_frag_tuic() {
# $1=tag $2=port $3=uuid $4=password
cat > "$CONF_DIR/$1.json" <<EOF
{
"type": "tuic",
"tag": "$1",
"listen": "::",
"listen_port": $2,
"users": [{ "uuid": "$3", "password": "$4"}],
"congestion_control": "bbr",
"tls": {
"enabled": true,
"server_name": "$SNI",
"alpn": ["h3" ],
"certificate_path": "$INSTALL_DIR/cert.pem",
"key_path": "$INSTALL_DIR/cert.key"
}
}
EOF
}

write_frag_anytls() {
# $1=tag $2=port $3=password
cat > "$CONF_DIR/$1.json" <<EOF
{
"type": "anytls",
"tag": "$1",
"listen": "::",
"listen_port": $2,
"users": [{ "password": "$3"}],
"tls": {
"enabled": true,
"server_name": "$SNI",
"certificate_path": "$INSTALL_DIR/cert.pem",
"key_path": "$INSTALL_DIR/cert.key"
}
}
EOF
}

write_frag_socks() {
# $1=tag $2=port $3=username $4=password
cat > "$CONF_DIR/$1.json" <<EOF
{
"type": "socks",
"tag": "$1",
"listen": "::",
"listen_port": $2,
"users": [{ "username": "$3", "password": "$4"}]
}
EOF
}

write_frag_ss() {
# $1=tag $2=port $3=password $4=method (aes-256-gcm 或 2022-blake3-aes-256-gcm)
cat > "$CONF_DIR/$1.json" <<EOF
{
"type": "shadowsocks",
"tag": "$1",
"listen": "::",
"listen_port": $2,
"method": "$4",
"password": "$3"
}
EOF
}

write_frag_snell() {
# $1=tag $2=port $3=psk (v6 要求 psk 长度 12-255)
cat > "$CONF_DIR/$1.json" <<EOF
{
"type": "snell",
"tag": "$1",
"listen": "::",
"listen_port": $2,
"version": 6,
"psk": "$3",
"mode": "default"
}
EOF
}

write_frag_naive() {
# $1=tag $2=port $3=username $4=password $5=domain (证书走 ACME 自动签发)
cat > "$CONF_DIR/$1.json" <<EOF
{
"type": "naive",
"tag": "$1",
"listen": "::",
"listen_port": $2,
"users": [{ "username": "$3", "password": "$4" }],
"tls": {
"enabled": true,
"server_name": "$5",
"acme": {
"domain": ["$5"],
"data_directory": "$INSTALL_DIR/acme"
}
}
}
EOF
}

write_frag_direct() {
# $1=tag $2=port $3=目标地址 $4=目标端口 (network 留空=TCP+UDP 都监听)
cat > "$CONF_DIR/$1.json" <<EOF
{
"type": "direct",
"tag": "$1",
"listen": "::",
"listen_port": $2,
"override_address": "$3",
"override_port": $4
}
EOF
}

# ---------- jq 原子改碎片 ----------
# 用法: jq_set <碎片文件> <jq 参数...> <jq 表达式>, 例: jq_set f --argjson p 18448 '.listen_port = $p'
jq_set() {
_f="$1"; shift
jq "$@" "$_f" > "$_f.tmp" || { rm -f "$_f.tmp"; return 1; }
mv "$_f.tmp" "$_f"
}

# ---------- Hy2 端口跳跃 ----------
# 跳跃范围存 sidecar 文件 conf/<tag>.hop (内容: "起 止"), 不进碎片 JSON (sing-box 入站不支持范围)
# 服务端靠防火墙把跳跃段 UDP 重定向到主端口; 规则由 hop_apply_all 按 sidecar 全量重建
hop_range() {
# $1=tag, 有跳跃时输出 "起 止", 无输出返回 1
[ -f "$CONF_DIR/$1.hop" ] || return 1
read -r _hs _he < "$CONF_DIR/$1.hop" || return 1
case "$_hs$_he" in *[!0-9]*|"") return 1;; esac
echo "$_hs $_he"
}

hop_conflict() {
# $1=起 $2=止 $3=本节点主端口 $4=本节点 tag(可空); 与现有节点端口/跳跃段冲突返回 0
for _f in "$CONF_DIR"/*.json; do
[ -f "$_f" ] || continue
_t=$(basename "$_f" .json)
[ "$_t" = "$4" ] && continue
_p=$(jq -r '.listen_port' "$_f")
if [ "$_p" -ge "$1" ] && [ "$_p" -le "$2" ]; then
echo "跳跃段 $1-$2 包含已有节点 $_t 的端口 $_p" >&2
return 0
fi
done
# 跳跃段重叠再查一遍
for _h in "$CONF_DIR"/*.hop; do
[ -f "$_h" ] || continue
_t=$(basename "$_h" .hop)
[ "$_t" = "$4" ] && continue
read -r _os _oe < "$_h" || continue
case "$_os$_oe" in *[!0-9]*|"") continue;; esac
if [ "$_os" -le "$HOP_END_TMP" ] && [ "$_oe" -ge "$HOP_START_TMP" ]; then
echo "跳跃段 $HOP_START_TMP-$HOP_END_TMP 与已有节点 $_t 的跳跃段 $_os-$_oe 重叠" >&2
return 0
fi
done
return 1
}

ask_hop() {
# $1=主端口 $2=tag(可空); 询问是否开启端口跳跃, 结果存 HOP_START/HOP_END (空=不开)
HOP_START=""
HOP_END=""
printf "是否开启端口跳跃? [y/N] (直接回车=不开): " >&2
read_tty _ans
case "$_ans" in y|Y) ;; *) return;; esac
_def_end=$(($1 + 1000))
[ "$_def_end" -gt 65535 ] && _def_end=65535
while true; do
printf "请输入跳跃范围 (格式 起-止, 直接回车=%s-%s): " "$1" "$_def_end" >&2
read_tty _in
[ -z "$_in" ] && _in="$1-$_def_end"
case "$_in" in
*-*) _s=${_in%%-*}; _e=${_in##*-};;
*) echo " 格式应为 起-止, 如 $1-$_def_end" >&2; continue;;
esac
case "$_s$_e" in *[!0-9]*|"") echo " 范围必须是数字" >&2; continue;; esac
if [ "$_s" -lt 1 ] || [ "$_e" -gt 65535 ] || [ "$_s" -ge "$_e" ]; then
echo " 范围不合法 (1-65535 且起<止)" >&2; continue
fi
if [ "$1" -lt "$_s" ] || [ "$1" -gt "$_e" ]; then
echo " 跳跃段必须包含主端口 $1" >&2; continue
fi
HOP_START_TMP="$_s"; HOP_END_TMP="$_e"
if hop_conflict "$_s" "$_e" "$1" "$2"; then
continue
fi
HOP_START="$_s"
HOP_END="$_e"
echo "提示: NAT 机器请确认跳跃段在服务商映射的端口段内, 否则段外端口进不来" >&2
return
done
}

hop_fw_backend() {
# 输出 iptables 或 nft, 都没有输出空
if command -v iptables >/dev/null 2>&1; then echo "iptables";
elif command -v nft >/dev/null 2>&1; then echo "nft"; fi
}

hop_clear_rules() {
# 清掉本脚本加的全部跳跃规则 (iptables 按 comment 匹配, nft 删自有表)
if command -v iptables >/dev/null 2>&1; then
for _ipt in iptables ip6tables; do
command -v "$_ipt" >/dev/null 2>&1 || continue
while _line=$("$_ipt" -t nat -S PREROUTING 2>/dev/null | grep -m1 'singbox-hop'); do
# -A PREROUTING ... -> -D PREROUTING ...
_del=$(printf '%s' "$_line" | sed 's/^-A /-D /')
# shellcheck disable=SC2086
"$_ipt" -t nat $_del 2>/dev/null || break
done
done
fi
if command -v nft >/dev/null 2>&1; then
nft delete table inet singbox_hop 2>/dev/null || true
fi
}

hop_apply_all() {
# 按全部 sidecar 重建跳跃规则; 无跳跃节点时只清理。失败只警告不中断 (节点本身可用)
hop_clear_rules
_any=""
for _h in "$CONF_DIR"/*.hop; do [ -f "$_h" ] && _any=1; done
if [ -z "$_any" ]; then
hop_persist_remove
return 0
fi
_backend=$(hop_fw_backend)
if [ -z "$_backend" ]; then
warn "未找到 iptables/nft, 端口跳跃规则未生效 (请安装 iptables 或 nftables 后重新添加/更改节点)"
return 1
fi
if [ "$_backend" = "nft" ]; then
nft add table inet singbox_hop 2>/dev/null
nft add chain inet singbox_hop prerouting '{ type nat hook prerouting priority -100; }' 2>/dev/null
fi
for _h in "$CONF_DIR"/*.hop; do
[ -f "$_h" ] || continue
_t=$(basename "$_h" .hop)
[ -f "$CONF_DIR/$_t.json" ] || continue
read -r _s _e < "$_h" || continue
case "$_s$_e" in *[!0-9]*|"") continue;; esac
_main=$(jq -r '.listen_port' "$CONF_DIR/$_t.json")
if [ "$_backend" = "iptables" ]; then
for _ipt in iptables ip6tables; do
command -v "$_ipt" >/dev/null 2>&1 || continue
"$_ipt" -t nat -A PREROUTING -p udp --dport "$_s:$_e" -m comment --comment "singbox-hop-$_t" -j REDIRECT --to-ports "$_main" 2>/dev/null \
|| warn "跳跃规则添加失败 ($_ipt $_s-$_e -> $_main)"
done
else
nft add rule inet singbox_hop prerouting udp dport "$_s-$_e" redirect to ":$_main" comment "\"singbox-hop-$_t\"" 2>/dev/null \
|| warn "跳跃规则添加失败 (nft $_s-$_e -> $_main)"
fi
done
hop_persist_install
}

hop_persist_install() {
# 开机恢复: systemd oneshot / openrc local.d, 都调 sb hop-apply 按 sidecar 重建
case "$INIT" in
systemd)
cat > /etc/systemd/system/singbox-hop.service <<'UEOF'
[Unit]
Description=sing-box Hy2 port hopping rules
After=network-pre.target
Before=network.target sing-box-nodes.service
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sb hop-apply
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UEOF
systemctl daemon-reload 2>/dev/null || true
systemctl enable singbox-hop.service >/dev/null 2>&1 || true
;;
openrc)
mkdir -p /etc/local.d
printf '#!/bin/sh\n/usr/local/bin/sb hop-apply\n' > /etc/local.d/singbox-hop.start
chmod +x /etc/local.d/singbox-hop.start
rc-update add local default >/dev/null 2>&1 || true
;;
esac
}

hop_persist_remove() {
case "$INIT" in
systemd)
systemctl disable singbox-hop.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/singbox-hop.service
systemctl daemon-reload 2>/dev/null || true
;;
openrc)
rm -f /etc/local.d/singbox-hop.start
;;
esac
}

# ---------- 打印单条节点链接 ----------
print_link() {
# $1=tag (碎片文件名去掉.json)
_f="$CONF_DIR/$1.json"
[ -f "$_f" ] || return
_type=$(jq -r '.type' "$_f")
_port=$(jq -r '.listen_port' "$_f")
case "$_type" in
vless)
_uuid=$(jq -r '.users[0].uuid' "$_f")
_sid=$(jq -r '.tls.reality.short_id[0]' "$_f")
_sni=$(jq -r '.tls.server_name // empty' "$_f")
[ -n "$_sni" ] || _sni="$SNI"
_pub=""
[ -f "$CONF_DIR/$1.pub" ] && _pub=$(cat "$CONF_DIR/$1.pub")
[ -z "$_pub" ] && _pub=$(grep "^VLESS Reality:.*PublicKey: " "$INSTALL_DIR/info.txt" 2>/dev/null | sed 's/.*PublicKey: *//' | head -1)
[ -n "$_pub" ] || { echo "[$1] VLESS Reality: 缺少公钥 (请查看 info.txt)"; return; }
echo "vless://${_uuid}@${HOST_B}:${_port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${_sni}&fp=chrome&pbk=${_pub}&sid=${_sid}&type=tcp#$1"
;;
hysteria2)
_pass=$(jq -r '.users[0].password' "$_f")
if _r=$(hop_range "$1"); then
_hs=${_r%% *}; _he=${_r##* }
echo "hysteria2://${_pass}@${HOST_B}:${_port}?insecure=1&sni=${SNI}&mport=${_hs}-${_he}#$1"
else
echo "hysteria2://${_pass}@${HOST_B}:${_port}?insecure=1&sni=${SNI}#$1"
fi
;;
tuic)
_uuid=$(jq -r '.users[0].uuid' "$_f")
_pass=$(jq -r '.users[0].password' "$_f")
echo "tuic://${_uuid}:${_pass}@${HOST_B}:${_port}?congestion_control=bbr&udp_relay_mode=native&alpn=h3&sni=${SNI}&allow_insecure=1#$1"
;;
anytls)
_pass=$(jq -r '.users[0].password' "$_f")
echo "anytls://${_pass}@${HOST_B}:${_port}?insecure=1&sni=${SNI}#$1"
;;
socks)
_suser=$(jq -r '.users[0].username' "$_f")
_pass=$(jq -r '.users[0].password' "$_f")
echo "socks5://${_suser}:${_pass}@${HOST_B}:${_port}#$1"
;;
shadowsocks)
_method=$(jq -r '.method' "$_f")
_pass=$(jq -r '.password' "$_f")
_ui=$(printf '%s' "${_method}:$_pass" | openssl base64 -A | tr '+/' '-_' | tr -d '=')
echo "ss://${_ui}@${HOST_B}:${_port}#$1"
;;
snell)
_psk=$(jq -r '.psk' "$_f")
echo "$1 = snell, ${HOST_B}, ${_port}, psk=${_psk}, version=6"
;;
naive)
_nuser=$(jq -r '.users[0].username' "$_f")
_pass=$(jq -r '.users[0].password' "$_f")
_ndomain=$(jq -r '.tls.server_name' "$_f")
echo "naive+https://${_nuser}:${_pass}@${_ndomain}:${_port}#$1"
;;
direct)
_oa=$(jq -r '.override_address' "$_f")
_op=$(jq -r '.override_port' "$_f")
echo "[$1] Direct 转发: [${HOST_B}]:${_port} -> ${_oa}:${_op} (TCP+UDP)"
;;
esac
}

# ---------- 打印单条节点的 sing-box 客户端 (outbound) 格式, 可直接贴入 SFM 等客户端配置 ----------
print_client_json() {
# $1=tag; Direct 是端口转发, 无客户端格式, 不打印
_f="$CONF_DIR/$1.json"
[ -f "$_f" ] || return
_type=$(jq -r '.type' "$_f")
_port=$(jq -r '.listen_port' "$_f")
case "$_type" in
vless)
_uuid=$(jq -r '.users[0].uuid' "$_f")
_sid=$(jq -r '.tls.reality.short_id[0]' "$_f")
_sni=$(jq -r '.tls.server_name // empty' "$_f")
[ -n "$_sni" ] || _sni="$SNI"
_pub=""
[ -f "$CONF_DIR/$1.pub" ] && _pub=$(cat "$CONF_DIR/$1.pub")
[ -z "$_pub" ] && _pub=$(grep "^VLESS Reality:.*PublicKey: " "$INSTALL_DIR/info.txt" 2>/dev/null | sed 's/.*PublicKey: *//' | head -1)
[ -n "$_pub" ] || { echo "[$1] VLESS Reality: 缺少公钥, 无法生成客户端格式"; return; }
jq -n --arg tag "$1" --arg server "$HOST" --argjson port "$_port" --arg uuid "$_uuid" --arg sni "$_sni" --arg pub "$_pub" --arg sid "$_sid" \
'{tag: $tag, type: "vless", server: $server, server_port: $port, uuid: $uuid, packet_encoding: "xudp", flow: "xtls-rprx-vision", tls: {enabled: true, insecure: false, server_name: $sni, reality: {enabled: true, public_key: $pub, short_id: $sid}, utls: {enabled: true, fingerprint: "chrome"}}}' | sed 's/^/    /; $s/$/,/'
;;
hysteria2)
_pass=$(jq -r '.users[0].password' "$_f")
if _r=$(hop_range "$1"); then
_hs=${_r%% *}; _he=${_r##* }
jq -n --arg tag "$1" --arg server "$HOST" --arg ports "${_hs}:${_he}" --arg pass "$_pass" --arg sni "$SNI" \
'{tag: $tag, type: "hysteria2", server: $server, server_ports: [$ports], hop_interval: "30s", password: $pass, tls: {enabled: true, server_name: $sni, insecure: true, alpn: ["h3"]}}' | sed 's/^/    /; $s/$/,/'
else
jq -n --arg tag "$1" --arg server "$HOST" --argjson port "$_port" --arg pass "$_pass" --arg sni "$SNI" \
'{tag: $tag, type: "hysteria2", server: $server, server_port: $port, password: $pass, tls: {enabled: true, server_name: $sni, insecure: true, alpn: ["h3"]}}' | sed 's/^/    /; $s/$/,/'
fi
;;
tuic)
_uuid=$(jq -r '.users[0].uuid' "$_f")
_pass=$(jq -r '.users[0].password' "$_f")
jq -n --arg tag "$1" --arg server "$HOST" --argjson port "$_port" --arg uuid "$_uuid" --arg pass "$_pass" --arg sni "$SNI" \
'{tag: $tag, type: "tuic", server: $server, server_port: $port, uuid: $uuid, password: $pass, tls: {enabled: true, server_name: $sni, alpn: ["h3"], insecure: true}}' | sed 's/^/    /; $s/$/,/'
;;
anytls)
_pass=$(jq -r '.users[0].password' "$_f")
jq -n --arg tag "$1" --arg server "$HOST" --argjson port "$_port" --arg pass "$_pass" --arg sni "$SNI" \
'{tag: $tag, type: "anytls", server: $server, server_port: $port, password: $pass, tls: {enabled: true, server_name: $sni, insecure: true}}' | sed 's/^/    /; $s/$/,/'
;;
socks)
_suser=$(jq -r '.users[0].username' "$_f")
_pass=$(jq -r '.users[0].password' "$_f")
jq -n --arg tag "$1" --arg server "$HOST" --argjson port "$_port" --arg user "$_suser" --arg pass "$_pass" \
'{tag: $tag, type: "socks", server: $server, server_port: $port, version: "5", username: $user, password: $pass}' | sed 's/^/    /; $s/$/,/'
;;
naive)
_nuser=$(jq -r '.users[0].username' "$_f")
_pass=$(jq -r '.users[0].password' "$_f")
_ndomain=$(jq -r '.tls.server_name' "$_f")
jq -n --arg tag "$1" --arg server "$_ndomain" --argjson port "$_port" --arg user "$_nuser" --arg pass "$_pass" --arg sni "$_ndomain" \
'{tag: $tag, type: "naive", server: $server, server_port: $port, username: $user, password: $pass, tls: {enabled: true, server_name: $sni}}' | sed 's/^/    /; $s/$/,/'
;;
shadowsocks)
_method=$(jq -r '.method' "$_f")
_pass=$(jq -r '.password' "$_f")
jq -n --arg tag "$1" --arg server "$HOST" --argjson port "$_port" --arg method "$_method" --arg pass "$_pass" \
'{tag: $tag, type: "shadowsocks", server: $server, server_port: $port, method: $method, password: $pass}' | sed 's/^/    /; $s/$/,/'
;;
snell)
_psk=$(jq -r '.psk' "$_f")
_mode=$(jq -r '.mode // "default"' "$_f")
jq -n --arg tag "$1" --arg server "$HOST" --argjson port "$_port" --arg psk "$_psk" --arg mode "$_mode" \
'{tag: $tag, type: "snell", server: $server, server_port: $port, version: 6, psk: $psk, mode: $mode}' | sed 's/^/    /; $s/$/,/'
;;
esac
}

print_clash_yaml() {
# $1=tag; 仅 Hy2 跳跃节点打印 Clash (mihomo) 格式
_f="$CONF_DIR/$1.json"
[ -f "$_f" ] || return
[ "$(jq -r '.type' "$_f")" = "hysteria2" ] || return
_r=$(hop_range "$1") || return
_hs=${_r%% *}; _he=${_r##* }
_pass=$(jq -r '.users[0].password' "$_f")
_port=$(jq -r '.listen_port' "$_f")
cat <<EOF
  - name: "$1"
    type: hysteria2
    server: $HOST
    port: $_port
    ports: "${_hs}-${_he}"
    hop-interval: 30
    password: "$_pass"
    sni: $SNI
    skip-cert-verify: true
    alpn:
      - h3
EOF
}

print_all_links() {
# 按固定协议顺序打印全部节点, 排版与首次安装一致 (标签+空行+分隔线)
echo ""
echo "==================== 全部节点 ===================="
for _type in vless hysteria2 tuic naive anytls socks shadowsocks snell direct; do
for _f in "$CONF_DIR"/*.json; do
[ -f "$_f" ] || continue
[ "$(jq -r '.type' "$_f")" = "$_type" ] || continue
_tag=$(basename "$_f" .json)
echo ""
echo "$(proto_name "$_type"):"
print_link "$_tag"
done
done
echo ""
echo "=================================================="
}

# ---------- 更改用的小函数 ----------
change_port() {
# $1=碎片文件 $2=tag
_oldport=$(jq -r '.listen_port' "$1")
NEWPORT=$(ask_port "新端口")
jq_set "$1" --argjson p "$NEWPORT" '.listen_port = $p' || die "修改失败"
echo "$2 端口改为 $NEWPORT" >> "$INSTALL_DIR/info.txt"
if _r=$(hop_range "$2"); then
_hs=${_r%% *}; _he=${_r##* }
_span=$((_he - _hs))
_nhs=$NEWPORT
_nhe=$((NEWPORT + _span))
[ "$_nhe" -gt 65535 ] && _nhe=65535
printf '%s %s\n' "$_nhs" "$_nhe" > "$CONF_DIR/$2.hop"
echo "$2 端口跳跃改为 $_nhs-$_nhe" >> "$INSTALL_DIR/info.txt"
echo "端口跳跃段已同步平移: $_nhs-$_nhe"
fi
}

change_uuid() {
# $1=碎片文件 $2=tag
printf "请输入新 UUID (直接回车=自动生成): "
read_tty NEWUUID
[ -z "$NEWUUID" ] && NEWUUID=$(cat /proc/sys/kernel/random/uuid)
jq_set "$1" --arg u "$NEWUUID" '.users[0].uuid = $u' || die "修改失败"
echo "$2 UUID 改为 $NEWUUID" >> "$INSTALL_DIR/info.txt"
}

change_password() {
# $1=碎片文件 $2=tag $3=jq 路径 (.users[0].password 或.password) $4=生成方式 (可选: base64-32, SS 2022 专用)
printf "请输入新密码 (直接回车=自动生成): "
read_tty NEWPASS
if [ -z "$NEWPASS" ]; then
if [ "$4" = "base64-32" ]; then
NEWPASS=$(openssl rand -base64 32 | tr -d '\n')
else
NEWPASS=$(openssl rand -hex 12)
fi
elif [ "$4" = "base64-32" ]; then
# SS 2022 的密钥必须是 32 字节的 Base64, 手输不合法就不动配置
_klen=$(printf '%s' "$NEWPASS" | base64 -d 2>/dev/null | wc -c | tr -d ' ')
if [ "$_klen" != "32" ]; then
echo "2022 密钥不合法: 必须是 32 字节密钥的 Base64 (44 字符), 已取消修改"
return
fi
fi
jq_set "$1" --arg pw "$NEWPASS" "$3 = \$pw" || die "修改失败"
echo "$2 密码改为 $NEWPASS" >> "$INSTALL_DIR/info.txt"
}

change_sni() {
# $1=碎片文件 $2=tag (仅 VLESS Reality: server_name 与 handshake.server 必须同步)
_cur=$(jq -r '.tls.server_name' "$1")
printf "当前 SNI: %s, 请输入新 SNI (域名, 直接回车=取消): " "$_cur"
read_tty NEWSNI
[ -n "$NEWSNI" ] || { echo "已取消修改"; return; }
case "$NEWSNI" in
*[!A-Za-z0-9.-]*) echo "SNI 不合法: 只能包含字母/数字/点/连字符"; return;;
esac
jq_set "$1" --arg s "$NEWSNI" '.tls.server_name = $s | .tls.reality.handshake.server = $s' || die "修改失败"
echo "$2 SNI 改为 $NEWSNI" >> "$INSTALL_DIR/info.txt"
}

change_target_addr() {
# $1=碎片文件 $2=tag
printf "请输入新目标地址 (IP 或域名): "
read_tty NEWADDR
[ -n "$NEWADDR" ] || { echo "目标地址不能为空"; return; }
jq_set "$1" --arg a "$NEWADDR" '.override_address = $a' || die "修改失败"
echo "$2 目标地址改为 $NEWADDR" >> "$INSTALL_DIR/info.txt"
}

change_target_port() {
# $1=碎片文件 $2=tag
printf "请输入新目标端口: "
read_tty NEWTPORT
case "$NEWTPORT" in
*[!0-9]*|"") echo "目标端口无效"; return;;
esac
[ "$NEWTPORT" -ge 1 ] && [ "$NEWTPORT" -le 65535 ] || { echo "目标端口无效"; return; }
jq_set "$1" --argjson p "$NEWTPORT" '.override_port = $p' || die "修改失败"
echo "$2 目标端口改为 $NEWTPORT" >> "$INSTALL_DIR/info.txt"
}

# ---------- 1) 添加配置 ----------
do_add() {
get_host
echo ""
echo "请选择要添加的协议:"
printf " \033[38;5;208m1)\033[0m TUIC\033[0m\n"
printf " \033[38;5;208m2)\033[0m Naive\033[0m\n"
printf " \033[38;5;208m3)\033[0m AnyTLS\033[0m\n"
printf " \033[38;5;208m4)\033[0m Socks 5\033[0m\n"
printf " \033[38;5;208m5)\033[0m Snell v6\033[0m\n"
printf " \033[38;5;208m6)\033[0m Hysteria2\033[0m\n"
printf " \033[38;5;208m7)\033[0m Shadowsocks\033[0m\n"
printf " \033[38;5;208m8)\033[0m VLESS Reality\033[0m\n"
printf " \033[38;5;208m9)\033[0m Direct (端口转发)\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-9]: "
read_tty PICK
case "$PICK" in
1) PROTO="tuic"; BASE_TAG="tuic";;
2) PROTO="naive"; BASE_TAG="naive";;
3) PROTO="anytls"; BASE_TAG="anytls";;
4) PROTO="socks"; BASE_TAG="socks";;
5) PROTO="snell"; BASE_TAG="snell";;
6) PROTO="hy2"; BASE_TAG="hy2";;
7) PROTO="ss"; BASE_TAG="ss";;
8) PROTO="vless"; BASE_TAG="vless-reality";;
9) PROTO="direct"; BASE_TAG="direct";;
0) return;;
*) echo "无效选择"; return;;
esac

# Naive 先问域名并校验解析到本机 (顺序: 域名 -> 端口, Otis 定)
NDOMAIN=""
NAIVE_INFO=""
if [ "$PROTO" = "naive" ]; then
printf "请输入 Naive 域名 (需解析到本机, 证书将自动签发): "
read_tty NDOMAIN
[ -n "$NDOMAIN" ] || { echo "域名不能为空, 已取消"; return; }
echo "正在检测域名解析..."
if ! check_domain_local "$NDOMAIN"; then
echo "域名 $NDOMAIN 未解析到本机 ($HOST), 无法安装 Naive 协议"
echo "请先把该域名解析到本机地址, 再回来添加"
return
fi
echo "域名解析正常: $NDOMAIN"
echo "提示: 证书签发需要本机 80 端口可达 (Let's Encrypt 验证)"
fi

# 同协议已存在时, 新节点用 <协议>-<端口> 做 tag, 保证唯一
if [ -f "$CONF_DIR/$BASE_TAG.json" ]; then
echo "提示: 已存在 $BASE_TAG 节点, 将添加第二个同协议节点"
NEED_SUFFIX=1
else
NEED_SUFFIX=0
fi

case "$PROTO" in
vless) PORT=$(ask_port "VLESS Reality");;
hy2) PORT=$(ask_port "Hysteria2");;
tuic) PORT=$(ask_port "TUIC");;
anytls) PORT=$(ask_port "AnyTLS");;
socks) PORT=$(ask_port "Socks 5");;
naive) PORT=$(ask_port "Naive");;
ss) PORT=$(ask_port "Shadowsocks");;
snell) PORT=$(ask_port "Snell");;
direct) PORT=$(ask_port "Direct");;
esac

if [ "$NEED_SUFFIX" = "1" ]; then
TAG="$BASE_TAG-$PORT"
else
TAG="$BASE_TAG"
fi

case "$PROTO" in
vless)
UUID=$(cat /proc/sys/kernel/random/uuid)
KEYPAIR=$("$BIN" generate reality-keypair)
PRIV=$(printf '%s' "$KEYPAIR" | grep -i 'PrivateKey' | awk '{print $2}')
PUB=$(printf '%s' "$KEYPAIR" | grep -i 'PublicKey' | awk '{print $2}')
SID=$(openssl rand -hex 4)
[ -n "$PRIV" ] && [ -n "$PUB" ] || die "Reality 密钥生成失败"
write_frag_vless "$TAG" "$PORT" "$UUID" "$PRIV" "$SID"
printf '%s' "$PUB" > "$CONF_DIR/$TAG.pub"
{
echo ""
echo "VLESS Reality: 端口 $PORT, UUID $UUID"
echo " PrivateKey: $PRIV"
echo " PublicKey: $PUB"
echo " ShortID: $SID"
} >> "$INSTALL_DIR/info.txt"
;;
hy2)
ask_hop "$PORT" "$TAG"
PASS=$(openssl rand -hex 12)
write_frag_hy2 "$TAG" "$PORT" "$PASS"
if [ -n "$HOP_START" ]; then
printf '%s %s\n' "$HOP_START" "$HOP_END" > "$CONF_DIR/$TAG.hop"
echo "Hysteria2: 端口 $PORT, 密码 $PASS, 端口跳跃 $HOP_START-$HOP_END" >> "$INSTALL_DIR/info.txt"
else
echo "Hysteria2: 端口 $PORT, 密码 $PASS" >> "$INSTALL_DIR/info.txt"
fi
;;
tuic)
UUID=$(cat /proc/sys/kernel/random/uuid)
PASS=$(openssl rand -hex 12)
write_frag_tuic "$TAG" "$PORT" "$UUID" "$PASS"
echo "TUIC: 端口 $PORT, UUID $UUID, 密码 $PASS" >> "$INSTALL_DIR/info.txt"
;;
anytls)
PASS=$(openssl rand -hex 12)
write_frag_anytls "$TAG" "$PORT" "$PASS"
echo "AnyTLS: 端口 $PORT, 密码 $PASS" >> "$INSTALL_DIR/info.txt"
;;
socks)
SUSER=$(openssl rand -hex 4)
PASS=$(openssl rand -hex 12)
write_frag_socks "$TAG" "$PORT" "$SUSER" "$PASS"
echo "Socks 5: 端口 $PORT, 用户名 $SUSER, 密码 $PASS" >> "$INSTALL_DIR/info.txt"
;;
ss)
printf "加密方式 (直接回车=aes-256-gcm, 输入任意字符=2022-blake3-aes-256-gcm): "
read_tty _method_in
if [ -z "$_method_in" ]; then
METHOD="aes-256-gcm"
PASS=$(openssl rand -hex 16)
else
METHOD="2022-blake3-aes-256-gcm"
PASS=$(openssl rand -base64 32 | tr -d '\n')
fi
write_frag_ss "$TAG" "$PORT" "$PASS" "$METHOD"
echo "Shadowsocks: 端口 $PORT, 方法 $METHOD, 密码 $PASS" >> "$INSTALL_DIR/info.txt"
;;
naive)
NUSER=$(openssl rand -hex 4)
PASS=$(openssl rand -hex 12)
write_frag_naive "$TAG" "$PORT" "$NUSER" "$PASS" "$NDOMAIN"
NAIVE_INFO="Naive: 端口 $PORT, 域名 $NDOMAIN, 用户名 $NUSER, 密码 $PASS"
;;
snell)
PASS=$(openssl rand -hex 16)
write_frag_snell "$TAG" "$PORT" "$PASS"
echo "Snell v6: 端口 $PORT, PSK $PASS" >> "$INSTALL_DIR/info.txt"
;;
direct)
printf "请输入目标地址 (IP 或域名): "
read_tty TADDR
[ -n "$TADDR" ] || die "目标地址不能为空"
printf "请输入目标端口: "
read_tty TPORT
case "$TPORT" in
*[!0-9]*|"") die "目标端口无效";;
esac
[ "$TPORT" -ge 1 ] && [ "$TPORT" -le 65535 ] || die "目标端口无效"
write_frag_direct "$TAG" "$PORT" "$TADDR" "$TPORT"
echo "Direct: 监听端口 $PORT -> $TADDR:$TPORT (TCP+UDP)" >> "$INSTALL_DIR/info.txt"
;;
esac

if [ "$PROTO" = "naive" ]; then
# Naive 的证书在服务启动时才向 Let's Encrypt 签发, 失败则回滚本次添加, 不留坏节点
# 注意: 进程存活不等于签发成功 (certmagic 失败时在后台重试, 进程不退出), 必须探到端口真能完成 TLS 握手才算成功
echo "正在启动服务并等待证书签发 (最长约 90 秒)..."
NAIVE_FAIL=""
if ! (assemble_config) || ! restart_service_wait; then
NAIVE_FAIL=1
else
_i=0
while [ "$_i" -lt 15 ]; do
curl -sk --max-time 4 -o /dev/null "https://127.0.0.1:$PORT/" 2>/dev/null && break
sleep 3
_i=$((_i + 1))
done
[ "$_i" -ge 15 ] && NAIVE_FAIL=1
fi
if [ -n "$NAIVE_FAIL" ]; then
echo ""
echo "Naive 节点启动失败, 已回滚本次添加 (原有节点不受影响)"
echo "常见原因: 域名未真正解析到本机 / 80 端口不可达 / Let's Encrypt 签发失败"
rm -f "$CONF_DIR/$TAG.json"
assemble_config
restart_service
return
fi
[ -n "$NAIVE_INFO" ] && echo "$NAIVE_INFO" >> "$INSTALL_DIR/info.txt"
else
assemble_config
restart_service
[ "$PROTO" = "hy2" ] && hop_apply_all
fi
echo ""
echo "==================== 添加完成 ===================="
print_link "$TAG"
if [ "$(jq -r '.type' "$CONF_DIR/$TAG.json")" != "direct" ]; then
echo ""
echo "sing-box 客户端格式:"
print_client_json "$TAG"
if hop_range "$TAG" >/dev/null; then
echo ""
echo "Clash 客户端格式:"
print_clash_yaml "$TAG"
fi
fi
echo "=================================================="
}

# ---------- 2) 更改配置 ----------
do_change() {
_n=$(node_count)
[ "$_n" -gt 0 ] || { echo "暂无节点"; return; }
echo ""
echo "请选择要更改的节点:"
list_nodes
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-%s]: " "$_n"
read_tty PICK
case "$PICK" in
0) return;;
*[!0-9]*) echo "无效选择"; return;;
esac
[ "$PICK" -ge 1 ] && [ "$PICK" -le "$_n" ] || { echo "无效选择"; return; }
TAG=$(node_tag_by_index "$PICK") || { echo "无效选择"; return; }
_f="$CONF_DIR/$TAG.json"
_type=$(jq -r '.type' "$_f")
_port=$(jq -r '.listen_port' "$_f")
echo ""
echo "节点 $TAG ($(proto_name "$_type"), 端口 $_port), 请选择要更改的项:"
case "$_type" in
vless)
printf " \033[38;5;208m1)\033[0m 端口\033[0m\n"
printf " \033[38;5;208m2)\033[0m UUID\033[0m\n"
printf " \033[38;5;208m3)\033[0m Reality 密钥 (重新生成)\033[0m\n"
printf " \033[38;5;208m4)\033[0m Short ID\033[0m\n"
printf " \033[38;5;208m5)\033[0m SNI\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-5]: "
read_tty FIELD
case "$FIELD" in
1) change_port "$_f" "$TAG";;
2) change_uuid "$_f" "$TAG";;
3)
KEYPAIR=$("$BIN" generate reality-keypair)
PRIV=$(printf '%s' "$KEYPAIR" | grep -i 'PrivateKey' | awk '{print $2}')
PUB=$(printf '%s' "$KEYPAIR" | grep -i 'PublicKey' | awk '{print $2}')
[ -n "$PRIV" ] && [ -n "$PUB" ] || die "Reality 密钥生成失败"
jq_set "$_f" --arg k "$PRIV" '.tls.reality.private_key = $k' || die "修改失败"
printf '%s' "$PUB" > "$CONF_DIR/$TAG.pub"
{
echo ""
echo "$TAG Reality 密钥已重新生成"
echo " PrivateKey: $PRIV"
echo " PublicKey: $PUB"
} >> "$INSTALL_DIR/info.txt"
;;
4)
printf "请输入新 Short ID (直接回车=自动生成, 8 位 hex): "
read_tty NEWSID
[ -z "$NEWSID" ] && NEWSID=$(openssl rand -hex 4)
jq_set "$_f" --arg s "$NEWSID" '.tls.reality.short_id = [$s]' || die "修改失败"
echo "$TAG Short ID 改为 $NEWSID" >> "$INSTALL_DIR/info.txt"
;;
5) change_sni "$_f" "$TAG";;
0) return;;
*) echo "无效选择"; return;;
esac
;;
hysteria2)
printf " \033[38;5;208m1)\033[0m 端口\033[0m\n"
printf " \033[38;5;208m2)\033[0m 密码\033[0m\n"
if _r=$(hop_range "$TAG"); then
printf " \033[38;5;208m3)\033[0m 端口跳跃 (当前 %s-%s)\033[0m\n" "${_r%% *}" "${_r##* }"
else
printf " \033[38;5;208m3)\033[0m 端口跳跃 (当前未开启)\033[0m\n"
fi
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-3]: "
read_tty FIELD
case "$FIELD" in
1) change_port "$_f" "$TAG";;
2) change_password "$_f" "$TAG" ".users[0].password";;
3)
if hop_range "$TAG" >/dev/null; then
printf "已开启端口跳跃, 输入 y 关闭, 直接回车=重新设置范围: "
read_tty _hopans
case "$_hopans" in
y|Y)
rm -f "$CONF_DIR/$TAG.hop"
echo "$TAG 端口跳跃已关闭" >> "$INSTALL_DIR/info.txt"
echo "端口跳跃已关闭"
;;
*)
ask_hop "$_port" "$TAG"
if [ -n "$HOP_START" ]; then
printf '%s %s\n' "$HOP_START" "$HOP_END" > "$CONF_DIR/$TAG.hop"
echo "$TAG 端口跳跃改为 $HOP_START-$HOP_END" >> "$INSTALL_DIR/info.txt"
fi
;;
esac
else
ask_hop "$_port" "$TAG"
if [ -n "$HOP_START" ]; then
printf '%s %s\n' "$HOP_START" "$HOP_END" > "$CONF_DIR/$TAG.hop"
echo "$TAG 端口跳跃开启 $HOP_START-$HOP_END" >> "$INSTALL_DIR/info.txt"
fi
fi
;;
0) return;;
*) echo "无效选择"; return;;
esac
;;
tuic)
printf " \033[38;5;208m1)\033[0m 端口\033[0m\n"
printf " \033[38;5;208m2)\033[0m UUID\033[0m\n"
printf " \033[38;5;208m3)\033[0m 密码\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-3]: "
read_tty FIELD
case "$FIELD" in
1) change_port "$_f" "$TAG";;
2) change_uuid "$_f" "$TAG";;
3) change_password "$_f" "$TAG" ".users[0].password";;
0) return;;
*) echo "无效选择"; return;;
esac
;;
anytls)
printf " \033[38;5;208m1)\033[0m 端口\033[0m\n"
printf " \033[38;5;208m2)\033[0m 密码\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-2]: "
read_tty FIELD
case "$FIELD" in
1) change_port "$_f" "$TAG";;
2) change_password "$_f" "$TAG" ".users[0].password";;
0) return;;
*) echo "无效选择"; return;;
esac
;;
socks)
printf " \033[38;5;208m1)\033[0m 端口\033[0m\n"
printf " \033[38;5;208m2)\033[0m 密码\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-2]: "
read_tty FIELD
case "$FIELD" in
1) change_port "$_f" "$TAG";;
2) change_password "$_f" "$TAG" ".users[0].password";;
0) return;;
*) echo "无效选择"; return;;
esac
;;
naive)
printf " \033[38;5;208m1)\033[0m 端口\033[0m\n"
printf " \033[38;5;208m2)\033[0m 密码\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-2]: "
read_tty FIELD
case "$FIELD" in
1) change_port "$_f" "$TAG";;
2) change_password "$_f" "$TAG" ".users[0].password";;
0) return;;
*) echo "无效选择"; return;;
esac
;;
shadowsocks)
printf " \033[38;5;208m1)\033[0m 端口\033[0m\n"
printf " \033[38;5;208m2)\033[0m 密码\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-2]: "
read_tty FIELD
case "$FIELD" in
1) change_port "$_f" "$TAG";;
2)
if [ "$(jq -r '.method' "$_f")" = "2022-blake3-aes-256-gcm" ]; then
change_password "$_f" "$TAG" ".password" "base64-32"
else
change_password "$_f" "$TAG" ".password"
fi
;;
0) return;;
*) echo "无效选择"; return;;
esac
;;
snell)
printf " \033[38;5;208m1)\033[0m 端口\033[0m\n"
printf " \033[38;5;208m2)\033[0m PSK\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-2]: "
read_tty FIELD
case "$FIELD" in
1) change_port "$_f" "$TAG";;
2) change_password "$_f" "$TAG" ".psk";;
0) return;;
*) echo "无效选择"; return;;
esac
;;
direct)
printf " \033[38;5;208m1)\033[0m 端口\033[0m\n"
printf " \033[38;5;208m2)\033[0m 目标地址\033[0m\n"
printf " \033[38;5;208m3)\033[0m 目标端口\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-3]: "
read_tty FIELD
case "$FIELD" in
1) change_port "$_f" "$TAG";;
2) change_target_addr "$_f" "$TAG";;
3) change_target_port "$_f" "$TAG";;
0) return;;
*) echo "无效选择"; return;;
esac
;;
*)
echo "未知协议类型: $_type"; return;;
esac

assemble_config
restart_service
[ "$_type" = "hysteria2" ] && hop_apply_all
get_host
echo ""
echo "==================== 更改完成 ===================="
print_link "$TAG"
echo "=================================================="
}

# ---------- 3) 查看配置 ----------
do_view() {
get_host
_n=$(node_count)
[ "$_n" -gt 0 ] || { echo "暂无节点"; return; }
echo ""
echo "请选择要查看的节点:"
list_nodes
echo " a) 查看全部"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-%s / a]: " "$_n"
read_tty PICK
case "$PICK" in
0) return;;
a|A)
print_all_links
;;
*[!0-9]*) echo "无效选择"; return;;
*)
[ "$PICK" -ge 1 ] && [ "$PICK" -le "$_n" ] || { echo "无效选择"; return; }
TAG=$(node_tag_by_index "$PICK") || { echo "无效选择"; return; }
echo ""
print_link "$TAG"
if [ "$(jq -r '.type' "$CONF_DIR/$TAG.json")" != "direct" ]; then
echo ""
echo "sing-box 客户端格式:"
print_client_json "$TAG"
if hop_range "$TAG" >/dev/null; then
echo ""
echo "Clash 客户端格式:"
print_clash_yaml "$TAG"
fi
fi
;;
esac
}

# ---------- 4) 删除配置 ----------
do_del() {
_n=$(node_count)
[ "$_n" -gt 0 ] || { echo "暂无节点"; return; }
if [ "$_n" -le 1 ]; then
echo "只剩最后一个节点, 不能删除 (要清空请用 9) 卸载脚本)"
return
fi
echo ""
echo "请选择要删除的节点:"
list_nodes
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-%s]: " "$_n"
read_tty PICK
case "$PICK" in
0) return;;
*[!0-9]*) echo "无效选择"; return;;
esac
[ "$PICK" -ge 1 ] && [ "$PICK" -le "$_n" ] || { echo "无效选择"; return; }
TAG=$(node_tag_by_index "$PICK") || { echo "无效选择"; return; }
_f="$CONF_DIR/$TAG.json"
_type=$(jq -r '.type' "$_f")
_port=$(jq -r '.listen_port' "$_f")
printf "确定删除 %s (%s, 端口 %s) 吗? [y/N]: " "$TAG" "$(proto_name "$_type")" "$_port"
read_tty CONFIRM
case "$CONFIRM" in
y|Y);;
*) echo "已取消"; return;;
esac
rm -f "$_f" "$CONF_DIR/$TAG.pub" "$CONF_DIR/$TAG.hop"
echo "$TAG ($(proto_name "$_type"), 端口 $_port) 已删除" >> "$INSTALL_DIR/info.txt"
assemble_config
restart_service
[ "$_type" = "hysteria2" ] && hop_apply_all
echo "已删除 $TAG"
}

# ---------- 5) 启动/停止/重启 ----------
do_manage() {
echo ""
echo "请选择操作:"
printf " \033[38;5;208m1)\033[0m 启动\033[0m\n"
printf " \033[38;5;208m2)\033[0m 停止\033[0m\n"
printf " \033[38;5;208m3)\033[0m 重启\033[0m\n"
printf " \033[38;5;208m4)\033[0m 切换核心\033[0m\n"
printf " \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-4]: "
read_tty ACT
case "$ACT" in
1) start_service;;
2) stop_service;;
3) restart_service; echo "服务已重启";;
4) do_switch_core;;
0) return;;
*) echo "无效选择"; return;;
esac
}

# ---------- 5) 切换核心 (运行管理子菜单) ----------
do_switch_core() {
_cur=$(get_core_type)
if [ "$_cur" = "official" ]; then _curname="原版"; else _curname="精简"; fi
_curver=$(get_core_version)
[ -n "$_curver" ] || _curver="(未知)"
echo ""
echo "当前核心: $_curname v$_curver"
echo "请选择操作:"
printf "  \033[38;5;208m1)\033[0m 精简核心\033[0m\n"
printf "  \033[38;5;208m2)\033[0m 原版核心\033[0m\n"
printf "  \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-2]: "
read_tty SACT
case "$SACT" in
1) _target="slim"; _targetname="精简";;
2) _target="official"; _targetname="原版";;
0) return;;
*) echo "无效选择"; return;;
esac
if [ "$_target" = "$_cur" ]; then
echo "当前核心已经是$_targetname,无需切换"
return
fi
fetch_latest_core_ver || { echo "获取最新版本失败"; return; }
echo "将切换到$_targetname核心 v$LATEST (当前: $_curname v$_curver)"
printf "确认切换? [Y/n] (回车默认切换): "
read_tty SANS
case "$SANS" in
n|N) echo "已取消"; return;;
esac
download_core_binary "$_target" "$LATEST"
stop_service
cp -f "$NEWBIN" "$BIN"
chmod +x "$BIN"
printf '%s\n' "$_target" > "$CORE_TYPE_FILE"
rm -rf "$TMPD"
restart_service
NEW_VER=$(get_core_version)
echo "核心已切换到 v$NEW_VER ($_targetname)"
}

# ---------- 6) 更新 (二级菜单) ----------
do_update_menu() {
  echo ""
  echo "请选择操作:"
  _cv=$(get_core_version)
  if [ -n "$_cv" ] && [ -n "$LATEST_CORE_VER" ] && ver_newer "$LATEST_CORE_VER" "$_cv"; then
    printf "  \033[38;5;208m1)\033[0m 更新内核\033[38;5;39m（可更新）⤴️\033[0m\n"
  else
    printf "  \033[38;5;208m1)\033[0m 更新内核\033[0m\n"
  fi
  if [ -n "$LATEST_SB_VER" ] && ver_newer "$LATEST_SB_VER" "$SB_VERSION"; then
    printf "  \033[38;5;208m2)\033[0m 更新脚本\033[38;5;39m（可更新）⤴️\033[0m\n"
  else
    printf "  \033[38;5;208m2)\033[0m 更新脚本\033[0m\n"
  fi
  printf "  \033[38;5;205m0) 退出\033[0m\n"
  printf "请选择 [0-2]: "
  read_tty UACT
  case "$UACT" in
    1) do_update_core ;;
    2) do_update_script ;;
    0) return ;;
    *) echo "无效选择"; return ;;
  esac
}

do_update_script() {
  echo "正在下载最新版 install.sh..."
  TMPDL=$(mktemp)
  if ! curl -fsSL --max-time 30 -o "$TMPDL" "https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/install.sh" \
  && ! curl -fsSL --max-time 30 -o "$TMPDL" "https://sb.shabby.skin/install.sh" \
  && ! curl -fsSL --max-time 30 -o "$TMPDL" "https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/install.sh"; then
    rm -f "$TMPDL"
    echo "下载失败, 请检查网络"
    return
  fi
  _dl="SB_EO""F"
  _s=$(grep -nFx "cat > /usr/local/bin/sb <<'$_dl'" "$TMPDL" | head -1 | cut -d: -f1)
  _e=$(grep -nFx "$_dl" "$TMPDL" | head -1 | cut -d: -f1)
  if [ -z "$_s" ] || [ -z "$_e" ] || [ "$_e" -le "$_s" ]; then echo "提取 sb 失败"; rm -f "$TMPDL"; return; fi
  sed -n "$((_s+1)),$((_e-1))p" "$TMPDL" > /tmp/sb.new
  rm -f "$TMPDL"
  [ -s /tmp/sb.new ] || { echo "提取 sb 失败"; rm -f /tmp/sb.new; return; }
  sh -n /tmp/sb.new || { echo "新版 sb 语法校验失败, 已保留旧版"; rm -f /tmp/sb.new; return; }
  cp -f /tmp/sb.new /usr/local/bin/sb
  chmod +x /usr/local/bin/sb
  ln -sf /usr/local/bin/sb /usr/local/bin/sing-box-nodes 2>/dev/null || true
  rm -f /tmp/sb.new
  echo "脚本已更新到最新版, 正在重新进入菜单..."
  exec /usr/local/bin/sb
}

# ---------- 6) 更新内核 ----------
get_core_version() {
"$BIN" version 2>/dev/null | head -n1 | awk '{print $3}' | sed 's/^v//'
}

# 取仓库最新核心版本号 (raw -> sb.shabby.skin -> jsDelivr), 存入 LATEST, 失败返回 1
fetch_latest_core_ver() {
LATEST=$(curl -fsSL --max-time 15 "https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/core/latest.txt" 2>/dev/null | tr -d ' \r\n')
[ -n "$LATEST" ] || LATEST=$(curl -fsSL --max-time 15 "https://sb.shabby.skin/core/latest.txt" 2>/dev/null | tr -d ' \r\n')
[ -n "$LATEST" ] || LATEST=$(curl -fsSL --max-time 15 "https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/core/latest.txt" 2>/dev/null | tr -d ' \r\n')
[ -n "$LATEST" ]
}

# 读当前核心类型 (core_type 文件; 无记录/非法值默认 slim), 输出 slim 或 official
get_core_type() {
_ctype=""
[ -f "$CORE_TYPE_FILE" ] && _ctype=$(cat "$CORE_TYPE_FILE" 2>/dev/null)
case "$_ctype" in official) echo "official";; *) echo "slim";; esac
}

# 下载并校验指定类型/版本的核心; 成功后新二进制路径存入 NEWBIN、临时目录存入 TMPD (调用方替换后 rm -rf "$TMPD"); 失败 die, 旧内核不动
download_core_binary() {
_ctype="$1"
LATEST="$2"
case $(uname -m) in
x86_64|amd64) ARCH="amd64";;
aarch64|arm64|armv8*) ARCH="arm64";;
*) die "不支持的架构: $(uname -m)";;
esac
TMPD=$(mktemp -d)
NEWBIN="$TMPD/sing-box"
SLIM_OK=""
if [ "$_ctype" != "official" ]; then
for URL in "https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/core/v$LATEST/sing-box-linux-$ARCH.gz" "https://sb.shabby.skin/core/v$LATEST/sing-box-linux-$ARCH.gz" "https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/core/v$LATEST/sing-box-linux-$ARCH.gz"; do
echo "下载精简版核心： $URL"
if curl -fsSL --max-time 120 -o "$TMPD/sb.gz" "$URL" \
&& curl -fsSL --max-time 30 -o "$TMPD/sb.sha256" "$URL.sha256" \
&& [ "$(sha256sum "$TMPD/sb.gz" | awk '{print $1}')" = "$(awk '{print $1}' "$TMPD/sb.sha256")" ] \
&& gzip -dc "$TMPD/sb.gz" > "$NEWBIN" 2>/dev/null; then
chmod +x "$NEWBIN"
SLIM_OK=1
break
fi
rm -f "$TMPD/sb.gz" "$TMPD/sb.sha256"
done
fi
if [ -z "$SLIM_OK" ]; then
if [ "$_ctype" = "official" ]; then echo "下载官方版本核心..."; else echo "精简版下载失败, 回退 GitHub 官方版..."; fi
TARBALL="$TMPD/sing-box.tar.gz"
GHURL="https://github.com/SagerNet/sing-box/releases/download/v$LATEST/sing-box-$LATEST-linux-$ARCH.tar.gz"
if ! curl -fsSL --max-time 120 -o "$TARBALL" "$GHURL"; then
echo "GitHub 直连失败, 尝试 gh-proxy 镜像..."
curl -fsSL --max-time 180 -o "$TARBALL" "https://gh-proxy.com/$GHURL" \
|| { rm -rf "$TMPD"; die "下载失败, 已保留旧内核"; }
fi
tar -xzf "$TARBALL" -C "$TMPD" || { rm -rf "$TMPD"; die "解压失败, 已保留旧内核"; }
NEWBIN=$(find "$TMPD" -name "sing-box" -type f | head -1)
[ -n "$NEWBIN" ] || { rm -rf "$TMPD"; die "未找到新内核文件, 已保留旧内核"; }
fi
# 先验新内核能跑、配置能过, 再交给调用方替换
"$NEWBIN" version >/dev/null 2>&1 || { rm -rf "$TMPD"; die "新内核无法运行, 已保留旧内核"; }
"$NEWBIN" check -c "$INSTALL_DIR/config.json" || { rm -rf "$TMPD"; die "新内核校验配置失败, 已保留旧内核"; }
}

do_update_core() {
CUR_VER=$(get_core_version)
[ -n "$CUR_VER" ] || CUR_VER="(未知)"
echo ""
echo "当前内核版本: v$CUR_VER"
printf "是否更新内核? [Y/n] (回车默认更新): "
read_tty ANS
case "$ANS" in
n|N) echo "已退出"; exit 0;;
esac
# 核心类型沿用安装时的选择 (精简版/官方版本), 记录在 core_type 文件; 无记录默认精简版
_ctype=$(get_core_type)
# 精简版核心主源为 GitHub 仓库 (core/ 目录), sb.shabby.skin 反代与 jsDelivr 为双栈兜底; 版本以仓库清单为准
fetch_latest_core_ver || die "获取最新版本失败"
if [ "$_ctype" = "official" ]; then echo "最新版本: v$LATEST (官方版本)"; else echo "精简版最新版本: v$LATEST"; fi
if [ "$LATEST" = "$CUR_VER" ]; then
echo "已是最新版本, 无需更新"
return
fi
download_core_binary "$_ctype" "$LATEST"
cp -f "$NEWBIN" "$BIN"
chmod +x "$BIN"
rm -rf "$TMPD"
restart_service
NEW_VER=$(get_core_version)
echo "内核已更新到 v$NEW_VER"
}

# ---------- 7) 安装加速 ----------
do_accel_menu() {
  echo ""
  echo "请选择加速:"
  printf "  \033[38;5;208m1)\033[0m BBR\033[0m\n"
  printf "  \033[38;5;208m2)\033[0m eBPF\033[0m\n"
  printf "  \033[38;5;205m0) 退出\033[0m\n"
  printf "请选择 [0-2]: "
  read_tty AACT
  case "$AACT" in
    1) do_accel_bbr ;;
    2) do_accel_skyline ;;
    0) return ;;
    *) echo "无效选择"; return ;;
  esac
}

do_accel_bbr() {
  echo "正在安装 BBR + FQ_PIE 加速..."
  if [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" = "bbr" ]; then
    echo "BBR 已启用, 当前拥塞控制: bbr, 默认队列: $(sysctl -n net.core.default_qdisc 2>/dev/null)"
    return
  fi
  if ! modprobe tcp_bbr 2>/dev/null; then
    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
      echo "本台机器不适合安装 BBR: 内核不支持 BBR (需要 Linux 4.9+ 且开启 BBR)"
      return
    fi
  fi
  _qdisc="fq_pie"
  if ! modprobe sch_fq_pie 2>/dev/null; then
    _qdisc="fq"
    if ! modprobe sch_fq 2>/dev/null; then
      _qdisc="fq_codel"
    fi
  fi
  echo "使用队列: $_qdisc"
  mkdir -p /etc/sysctl.d 2>/dev/null || true
  printf "net.core.default_qdisc=%s\nnet.ipv4.tcp_congestion_control=bbr\n" "$_qdisc" > /etc/sysctl.d/99-singbox-bbr.conf
  if ! sysctl -p /etc/sysctl.d/99-singbox-bbr.conf 2>/dev/null; then
    rm -f /etc/sysctl.d/99-singbox-bbr.conf
    echo "本台机器不适合安装 BBR: 无法修改系统参数 (容器内内核参数由宿主机控制)"
    return
  fi
  _cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  _qd=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  if [ "$_cc" = "bbr" ]; then
    echo "BBR 已启用, 当前拥塞控制: $_cc, 默认队列: $_qd"
  else
    echo "BBR 启用失败, 当前拥塞控制: $_cc (本台机器可能不适合)"
  fi
}

SKYLINE_PIN="v0.6.0"

# Skyline 版本锁定: 不拉列表、不给选项, 直接装 SKYLINE_PIN (Otis 定; 新版本由他通知再升脚本)

do_accel_skyline() {
  echo "正在安装 eBPF 加速..."
  echo "提示: eBPF 为源码编译安装, 约需 1 - 3 分钟, 请耐心等待。"
  if [ -x /usr/local/sbin/skyline-speederd ]; then
    echo "eBPF 已安装 ($(skyline-speederd --version 2>/dev/null | awk '{print $2}'))"
    return
  fi
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    echo "本台机器不适合安装 eBPF: 缺少 curl/wget"
    return
  fi
  _skyline_ok() { [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" = "skyline_cc" ]; }
  _ver="$SKYLINE_PIN"
  if have_ipv4; then
    _skyline_dl "$_ver"
  else
    # 纯 IPv6: GitHub 无 AAAA, 先走 NAT64 临时解析, 不通再开 usque 临时 WARP 通道
    echo "检测到纯 IPv6 网络, 先用 NAT64 通道拉取 GitHub..."
    gh64_on
    _skyline_dl "$_ver"
    gh64_off
    if ! _skyline_ok; then
      echo "NAT64 通道未成功, 改用临时 WARP (usque) 通道重试..."
      if usque_begin; then
        _skyline_dl "$_ver"
        usque_end
      else
        echo "usque 临时通道建立失败"
      fi
    fi
  fi
  if _skyline_ok; then
    echo "eBPF 安装成功, 当前拥塞控制: skyline_cc"
  else
    echo "eBPF 未启用 (本台机器可能不适合, 详见 /var/log/skyline-speeder-install.log)"
  fi
}

_skyline_dl() {
  local _rel="${1:-}" _args=""
  [ -n "$_rel" ] && _args="--release $_rel"
  if command -v curl >/dev/null 2>&1 && command -v bash >/dev/null 2>&1; then
    if [ -n "$_args" ]; then
      curl -fsSL https://raw.githubusercontent.com/CYBERVERSE-Research/skyline-speeder/main/scripts/bootstrap.sh | SKYLINE_FEEDBACK=no bash -s -- $_args
    else
      curl -fsSL https://raw.githubusercontent.com/CYBERVERSE-Research/skyline-speeder/main/scripts/bootstrap.sh | SKYLINE_FEEDBACK=no bash
    fi
  elif command -v wget >/dev/null 2>&1; then
    if [ -n "$_args" ]; then
      wget -qO- https://raw.githubusercontent.com/CYBERVERSE-Research/skyline-speeder/main/scripts/bootstrap.sh | SKYLINE_FEEDBACK=no sh -s -- $_args
    else
      wget -qO- https://raw.githubusercontent.com/CYBERVERSE-Research/skyline-speeder/main/scripts/bootstrap.sh | SKYLINE_FEEDBACK=no sh
    fi
  fi
}

# ---------- 9) 卸载脚本 ----------
do_uninstall() {
echo ""
echo "卸载将删除: 服务、sing-box 二进制、/opt/sing-box-nodes (含全部节点配置与证书)、sb 管理命令，以及已安装的加速 (BBR / eBPF)。"
printf "确定卸载吗? [y/N] (回车默认不卸载): "
read_tty ANS
case "$ANS" in
y|Y);;
*) echo "已取消"; return;;
esac
# ---------- 清理加速 (Skyline 先, 再 BBR, 最后拥塞控制回到 cubic) ----------
if [ -x /usr/local/sbin/skyline-speederd ] || [ -d /usr/local/src/skyline-speeder ]; then
  if [ -x /usr/local/src/skyline-speeder/install.sh ]; then
    SKYLINE_FEEDBACK=no /usr/local/src/skyline-speeder/install.sh --uninstall 2>/dev/null || true
  elif command -v curl >/dev/null 2>&1 && command -v bash >/dev/null 2>&1; then
    curl -fsSL https://raw.githubusercontent.com/CYBERVERSE-Research/skyline-speeder/main/scripts/bootstrap.sh | SKYLINE_FEEDBACK=no bash -s -- --uninstall 2>/dev/null || true
  elif command -v wget >/dev/null 2>&1; then
    wget -qO- https://raw.githubusercontent.com/CYBERVERSE-Research/skyline-speeder/main/scripts/bootstrap.sh | SKYLINE_FEEDBACK=no sh -s -- --uninstall 2>/dev/null || true
  fi
  echo "已清理 eBPF 加速"
fi
if [ -f /etc/sysctl.d/99-singbox-bbr.conf ]; then
  rm -f /etc/sysctl.d/99-singbox-bbr.conf
  sysctl -w net.ipv4.tcp_congestion_control=cubic 2>/dev/null || true
  sysctl -w net.core.default_qdisc=fq_codel 2>/dev/null || true
  echo "已清理 BBR 加速"
fi
if [ -x /usr/local/bin/usque ] || [ -f /etc/systemd/system/usque.service ] || [ -f /etc/init.d/usque ]; then
  remove_v4exit
  echo "已清理 IPv4 出口 (usque)"
fi
case "$INIT" in
systemd)
systemctl stop "$SVC_NAME" 2>/dev/null || true
systemctl disable "$SVC_NAME" 2>/dev/null || true
rm -f "/etc/systemd/system/${SVC_NAME}.service"
systemctl daemon-reload 2>/dev/null || true
;;
openrc)
rc-service "$SVC_NAME" stop 2>/dev/null || true
rc-update del "$SVC_NAME" default 2>/dev/null || true
rm -f "/etc/init.d/$SVC_NAME"
;;
*)
pkill -f "sing-box run -c $INSTALL_DIR/config.json" 2>/dev/null || true
if command -v crontab >/dev/null 2>&1; then
crontab -l 2>/dev/null | grep -v "$INSTALL_DIR/config.json" | crontab - 2>/dev/null || true
fi
;;
esac
hop_clear_rules
hop_persist_remove
rm -f "$BIN"
rm -rf "$INSTALL_DIR"
rm -f /usr/local/bin/sb /usr/local/bin/sing-box-nodes
echo "已卸载"
exit 0
}

# ---------- 8) 出口设置 ----------
egress_current() {
jq -r '.dns.strategy // ""' "$INSTALL_DIR/config.json" 2>/dev/null
}

egress_label() {
case "$(egress_current)" in
prefer_ipv4) printf '\033[38;5;46mIPv4 优先\033[0m\n';;
prefer_ipv6) printf '\033[38;5;46mIPv6 优先\033[0m\n';;
*) echo "未设置 (默认)";;
esac
}


set_egress_strategy() {
printf '%s\n' "$1" > "$EGRESS_FILE" || die "写入出口偏好失败"
assemble_config
restart_service_wait || echo "警告: 服务重启后未确认稳定运行, 请到运行管理里检查"
echo "已切换, 当前出口: $(egress_label)"
}

# 屏蔽回国流量: 规则集随仓库分发 (rules/*.srs), 装到 $RULES_DIR 本地引用,
# 不用远程 rule-set, 启动不依赖外网。缺失时按主源->反代->jsDelivr 补下载。
ensure_rules() {
mkdir -p "$RULES_DIR" || return 1
for _rf in geosite-cn.srs geoip-cn.srs; do
if [ ! -s "$RULES_DIR/$_rf" ]; then
if curl -fsSL --max-time 60 -o "$RULES_DIR/.$_rf.tmp" "https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/rules/$_rf" \
|| curl -fsSL --max-time 60 -o "$RULES_DIR/.$_rf.tmp" "https://sb.shabby.skin/rules/$_rf" \
|| curl -fsSL --max-time 60 -o "$RULES_DIR/.$_rf.tmp" "https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/rules/$_rf"; then
mv "$RULES_DIR/.$_rf.tmp" "$RULES_DIR/$_rf"
else
rm -f "$RULES_DIR/.$_rf.tmp"
return 1
fi
fi
done
return 0
}

blockcn_on() {
[ -f "$BLOCKCN_FILE" ]
}

blockcn_label() {
if blockcn_on; then printf '\033[38;5;39m开\033[0m\n'; else printf '\033[38;5;196m关\033[0m\n'; fi
}

set_block_cn() {
if [ "$1" = "on" ]; then
echo "正在准备国内规则集..."
ensure_rules || { echo "规则集下载失败, 未开启屏蔽回国流量"; return; }
printf 'on\n' > "$BLOCKCN_FILE" || die "写入屏蔽回国流量开关失败"
else
rm -f "$BLOCKCN_FILE"
fi
assemble_config
restart_service_wait || echo "警告: 服务重启后未确认稳定运行, 请到运行管理里检查"
if [ "$1" = "on" ]; then
echo "屏蔽回国流量已开启: 去往中国大陆的连接 (域名/IP) 将被拒绝"
else
echo "屏蔽回国流量已关闭"
fi
}

do_egress_menu() {
echo ""
echo "当前出口: $(egress_label)"
echo "屏蔽回国流量: $(blockcn_label)"
echo "请选择:"
printf "  \033[38;5;208m1)\033[0m IPv4 优先\033[0m\n"
printf "  \033[38;5;208m2)\033[0m IPv6 优先\033[0m\n"
printf "  \033[38;5;208m3)\033[0m 屏蔽回国流量\033[0m\n"
printf "  \033[38;5;205m0) 退出\033[0m\n"
printf "请选择 [0-3]: "
read_tty EACT
case "$EACT" in
1) set_egress_strategy prefer_ipv4;;
2) set_egress_strategy prefer_ipv6;;
3) if blockcn_on; then set_block_cn off; else set_block_cn on; fi;;
0) return;;
*) echo "无效选择"; return;;
esac
}

# ---------- 启动检查脚本更新 ----------
LATEST_SB_VER=""
LATEST_CORE_VER=""

ver_newer() {
  awk -v r="$1" -v l="$2" 'BEGIN { split(r, a, "."); split(l, b, "."); for (i = 1; i <= 3; i++) { if (a[i] + 0 > b[i] + 0) exit 0; if (a[i] + 0 < b[i] + 0) exit 1 } exit 1 }'
}

check_script_update() {
  _tmp=$(mktemp) || return
  if curl -fsSL --connect-timeout 3 --max-time 5 -o "$_tmp" "https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/sb" 2>/dev/null \
  || curl -fsSL --connect-timeout 3 --max-time 5 -o "$_tmp" "https://sb.shabby.skin/sb" 2>/dev/null \
  || curl -fsSL --connect-timeout 3 --max-time 5 -o "$_tmp" "https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/sb" 2>/dev/null; then
    _v=$(sed -n 's/^SB_VERSION="\([0-9][0-9.]*\)"$/\1/p' "$_tmp" | head -1)
    [ -n "$_v" ] && LATEST_SB_VER="$_v"
  fi
  if curl -fsSL --connect-timeout 3 --max-time 5 -o "$_tmp" "https://raw.githubusercontent.com/CilantroPU/Sing-Box-PU/main/core/latest.txt" 2>/dev/null \
  || curl -fsSL --connect-timeout 3 --max-time 5 -o "$_tmp" "https://sb.shabby.skin/core/latest.txt" 2>/dev/null \
  || curl -fsSL --connect-timeout 3 --max-time 5 -o "$_tmp" "https://cdn.jsdelivr.net/gh/CilantroPU/Sing-Box-PU@main/core/latest.txt" 2>/dev/null; then
    _v=$(tr -d ' \r\n' < "$_tmp")
    case "$_v" in *[!0-9.]*) _v="";; esac
    [ -n "$_v" ] && LATEST_CORE_VER="$_v"
  fi
  rm -f "$_tmp"
}

# ---------- 菜单 ----------
show_menu() {
echo ""
printf "\033[1;38;5;46m=======\033[1;38;5;82m=======\033[1;38;5;118mSing-B\033[1;38;5;226mox-PU \033[1;38;5;220mv%s\033[1;38;5;208m ======\033[1;38;5;199m========\033[0m\n" "$SB_VERSION"
  echo ""
  _ver=$(get_core_version)
  [ -n "$_ver" ] || _ver="(未知)"
  _ctype=""
  [ -f "$CORE_TYPE_FILE" ] && _ctype=$(cat "$CORE_TYPE_FILE" 2>/dev/null)
  if [ "$_ctype" = "official" ]; then _ctname="原版"; else _ctname="精简"; fi
  printf "核心：  \033[38;5;51mSing-Box %s %s\033[0m\n" "$_ver" "$_ctname"
  if svc_is_active; then
    printf "状态：  \033[38;5;46mrunning\033[0m ✅\n"
  else
    printf "状态：  \033[38;5;196mstopping\033[0m ❌\n"
  fi
  echo ""
printf " \033[38;5;208m1)\033[0m \033[1m添加配置\033[0m\n"
printf " \033[38;5;208m2)\033[0m \033[1m更改配置\033[0m\n"
printf " \033[38;5;208m3)\033[0m \033[1m查看配置\033[0m\n"
printf " \033[38;5;208m4)\033[0m \033[1m删除配置\033[0m\n"
printf " \033[38;5;208m5)\033[0m \033[1m运行管理\033[0m\n"
_upd=""
  if [ -n "$LATEST_SB_VER" ] && ver_newer "$LATEST_SB_VER" "$SB_VERSION"; then _upd=1; fi
  if [ "$_ver" != "(未知)" ] && [ -n "$LATEST_CORE_VER" ] && ver_newer "$LATEST_CORE_VER" "$_ver"; then _upd=1; fi
  if [ -n "$_upd" ]; then
    printf " \033[38;5;208m6)\033[0m \033[1m版本更新\033[0m\033[38;5;39m（可更新）⤴️\033[0m\n"
  else
    printf " \033[38;5;208m6)\033[0m \033[1m版本更新\033[0m\n"
  fi
printf " \033[38;5;208m7)\033[0m \033[1m安装加速\033[0m\n"
printf " \033[38;5;208m8)\033[0m \033[1m出口设置\033[0m\n"
printf " \033[38;5;208m9)\033[0m \033[1m卸载脚本\033[0m\n"
printf "\033[1;38;5;46m=======\033[1;38;5;82m=======\033[1;38;5;118m=======\033[1;38;5;226m=======\033[1;38;5;220m=======\033[1;38;5;208m=======\033[1;38;5;199m======\033[0m\n"
printf "请选择 [\033[38;5;208m1\033[0m-\033[38;5;208m9\033[0m]: "
read_tty CHOICE
case "$CHOICE" in
1) do_add;;
2) do_change;;
3) do_view;;
4) do_del;;
5) do_manage;;
6) do_update_menu;;
7) do_accel_menu;;
8) do_egress_menu;;
9) do_uninstall;;
*) echo "无效选择";;
esac
}

if [ "$1" = "hop-apply" ]; then
hop_apply_all
exit 0
fi

check_script_update
show_menu
SB_EOF
chmod +x /usr/local/bin/sb
ln -sf /usr/local/bin/sb /usr/local/bin/sing-box-nodes 2>/dev/null || true

# ---------- 保存凭证备份 ----------
{
  echo "sing-box $SINGBOX_VERSION 节点 (生成于 $(date '+%Y-%m-%d %H:%M:%S'))"
  echo "地址: $HOST"
  echo "SNI: $REALITY_SNI"
  echo ""
  echo "VLESS Reality: 端口 $PORT_VLESS, UUID $UUID_VLESS"
  echo "  PrivateKey: $PRIVATE_KEY"
  echo "  PublicKey: $PUBLIC_KEY"
  echo "  ShortID: $SHORT_ID"
  echo ""
  echo "配置: $INSTALL_DIR/config.json"
  echo "证书: $INSTALL_DIR/cert.pem / $INSTALL_DIR/cert.key (菜单后加 Hy2/TUIC/AnyTLS 时用)"
} > "$INSTALL_DIR/info.txt"
chmod 600 "$INSTALL_DIR/info.txt"

# ---------- 打印节点链接 ----------
echo ""
echo "==================== 搭建完成 ===================="
echo "VLESS Reality:"
echo "vless://${UUID_VLESS}@${HOST_B}:${PORT_VLESS}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp#VLESS-Reality"
echo ""
echo "sing-box 客户端格式:"
jq -n --arg server "$HOST" --argjson port "$PORT_VLESS" --arg uuid "$UUID_VLESS" --arg sni "$REALITY_SNI" --arg pub "$PUBLIC_KEY" --arg sid "$SHORT_ID" \
'{tag: "vless-reality", type: "vless", server: $server, server_port: $port, uuid: $uuid, packet_encoding: "xudp", flow: "xtls-rprx-vision", tls: {enabled: true, insecure: false, server_name: $sni, reality: {enabled: true, public_key: $pub, short_id: $sid}, utls: {enabled: true, fingerprint: "chrome"}}}' | sed 's/^/    /; $s/$/,/'
echo ""
echo "如需其他协议, 进管理菜单 1) 添加配置 (sb)"
echo "凭证已保存到: $INSTALL_DIR/info.txt"
echo "=================================================="


