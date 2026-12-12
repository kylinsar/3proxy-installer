#!/usr/bin/env bash
#
# 3proxy 一键安装 / 管理脚本（源码编译 + systemd 服务）
#
# 支持系统：Debian / Ubuntu / CentOS / RHEL / Rocky / AlmaLinux / Fedora（需 systemd）
#
# 用法：
#   bash install-3proxy.sh              # 交互式菜单
#   bash install-3proxy.sh <命令>       # 直接执行某个命令
#
# 命令：
#   install [参数]  安装 / 重装（不带参数时全部默认）
#               -u, --user USER     代理用户名（默认 proxyuser）
#               -p, --pass PASS     代理密码（默认随机 16 位）
#               -s, --socks PORT    SOCKS5 端口（默认随机，0 不启用）
#               -H, --http PORT     HTTP 端口（默认随机，0 不启用）
#               -v, --version VER   3proxy 版本（默认最新）
#               -f, --force         已安装过时，用新参数覆盖原有账号和端口
#   check       检查运行状态（有异常时退出码为 1）
#   info        查看账号与连接信息
#   port [S] [H] 修改端口：S=SOCKS5 端口，H=HTTP 端口（r 随机，0 关闭，不填则交互询问）
#   lines [port|ip] 多线路：本机每个 IP 一条线路
#               port = 按端口区分（都连同一个 IP，端口决定出口，默认）
#               ip   = 按 IP 区分（连接哪个 IP 就从哪个 IP 出去，端口相同）
#   lines off   恢复单线路
#   addip <IP...> 绑定服务商分配的额外 IP（支持 1.2.3.10-20 范围），开机自动绑定
#   start | stop | restart
#   log         查看日志
#   uninstall   卸载
#
# 通过 curl 管道运行时，用 "bash -s <命令>" 传命令，例如：
#   curl -fsSL <脚本链接> | bash              # 菜单
#   curl -fsSL <脚本链接> | bash -s check     # 直接检查
#   curl -fsSL <脚本链接> | bash -s install -u myuser -p mypass -s 23456 -H 34567
#
# 安装参数也可通过环境变量指定（均为可选，命令行参数优先）：
#   VERSION=0.9.4          3proxy 版本，默认自动获取 GitHub 最新 release
#   PROXY_USER=myuser      代理用户名，默认 proxyuser
#   PROXY_PASS=secret      代理密码，默认随机生成 16 位
#   SOCKS_PORT=23456       SOCKS5 端口，默认随机（20000-60000），设为 0 则不启用
#   HTTP_PORT=34567        HTTP/HTTPS 代理端口，默认随机，设为 0 则不启用
#   FORCE_CONFIG=1         覆盖已存在的 /etc/3proxy/3proxy.cfg

set -euo pipefail

# ---------- 默认参数 ----------
VERSION="${VERSION:-}"
FALLBACK_VERSION="0.9.4"
PROXY_USER="${PROXY_USER:-proxyuser}"
PROXY_PASS="${PROXY_PASS:-}"
# 默认使用随机端口（r），避开 1080/3128 等常被服务商封禁的代理端口
SOCKS_PORT="${SOCKS_PORT:-r}"
HTTP_PORT="${HTTP_PORT:-r}"
FORCE_CONFIG="${FORCE_CONFIG:-0}"

BIN_PATH="/usr/local/bin/3proxy"
CONF_DIR="/etc/3proxy"
CONF_FILE="${CONF_DIR}/3proxy.cfg"
VERSION_FILE="${CONF_DIR}/.version"
LOG_DIR="/var/log/3proxy"
SERVICE_FILE="/etc/systemd/system/3proxy.service"
EXTRA_IPS_FILE="${CONF_DIR}/extra-ips"          # 每行：IP 网卡
EXTRA_IPS_BIN="/usr/local/sbin/3proxy-extra-ips"
EXTRA_IPS_UNIT="/etc/systemd/system/3proxy-extra-ips.service"
EXTRA_IPS_TIMER="/etc/systemd/system/3proxy-extra-ips.timer"
RUN_USER="3proxy"

# ---------- 输出工具 ----------
info()  { echo -e "\033[32m[INFO]\033[0m $*"; }
warn()  { echo -e "\033[33m[WARN]\033[0m $*" >&2; }
error() { echo -e "\033[31m[ERROR]\033[0m $*" >&2; exit 1; }

# 是否有可交互的终端（curl | bash 时 stdin 是管道，需从 /dev/tty 读取）
HAS_TTY=0
if { : </dev/tty; } 2>/dev/null; then HAS_TTY=1; fi

# ask "提示" 变量名 —— 从终端读取一行输入，无终端时返回空
ask() {
  local __a=""
  if [[ $HAS_TTY == 1 ]]; then
    read -r -p "$1" __a </dev/tty || true
  fi
  printf -v "$2" '%s' "$__a"
}

require_root() {
  [[ $EUID -eq 0 ]] || error "请使用 root 或 sudo 运行此脚本"
}

# ---------- 读取现有配置 ----------
# 设置 CFG_USER / CFG_PASS / CFG_HTTP / CFG_SOCKS，配置不存在时返回 1
read_config() {
  CFG_USER=""; CFG_PASS=""; CFG_HTTP=""; CFG_SOCKS=""
  [[ -f "$CONF_FILE" ]] || return 1
  local line
  line="$(grep -m1 -E '^[[:space:]]*users[[:space:]]' "$CONF_FILE" | awk '{print $2}' || true)"
  if [[ -n "$line" ]]; then
    CFG_USER="${line%%:*}"
    CFG_PASS="${line##*:}"
  fi
  line="$(grep -m1 -E '^[[:space:]]*proxy([[:space:]]|$)' "$CONF_FILE" || true)"
  if [[ -n "$line" ]]; then
    CFG_HTTP="$(grep -oE -- '-p[0-9]+' <<<"$line" | head -n1 | cut -c3- || true)"
    CFG_HTTP="${CFG_HTTP:-3128}"
  fi
  line="$(grep -m1 -E '^[[:space:]]*socks([[:space:]]|$)' "$CONF_FILE" || true)"
  if [[ -n "$line" ]]; then
    CFG_SOCKS="$(grep -oE -- '-p[0-9]+' <<<"$line" | head -n1 | cut -c3- || true)"
    CFG_SOCKS="${CFG_SOCKS:-1080}"
  fi
  return 0
}

PUBLIC_IP=""
get_ip() {
  if [[ -z "$PUBLIC_IP" ]]; then
    PUBLIC_IP="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    [[ -n "$PUBLIC_IP" ]] || PUBLIC_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    [[ -n "$PUBLIC_IP" ]] || PUBLIC_IP="<服务器IP>"
  fi
  echo "$PUBLIC_IP"
}

# ---------- 多线路相关 ----------
# 配置中多线路使用的出口 IP（每行一个；单线路时无输出）
config_line_ips() {
  [[ -f "$CONF_FILE" ]] || return 0
  { grep -E '^[[:space:]]*(proxy|socks)[[:space:]]' "$CONF_FILE" || true; } \
    | grep -oE -- '-e[0-9.]+' | cut -c3- | awk '!seen[$0]++' || true
}

# 本机网卡上的全局 IPv4 地址（排除 docker / wg 等虚拟网卡）
local_ipv4s() {
  ip -4 -o addr show scope global 2>/dev/null \
    | awk '$2 !~ /^(docker|br-|veth|wg|tun|tap|virbr|lo)/ { split($4, a, "/"); print a[1] }' \
    | awk '!seen[$0]++' || true
}

# 从某个本机 IP 发出请求时，外界看到的公网 IP
public_ip_of() {
  curl -4 -fsS --max-time 6 --interface "$1" https://api.ipify.org 2>/dev/null || true
}

# 列出配置中的每个监听项，每行：类型(proxy|socks) 端口 入口IP 出口IP（未指定时为 -）
listen_entries() {
  [[ -f "$CONF_FILE" ]] || return 0
  local t rest pt in out
  while read -r t rest; do
    pt="$(grep -oE -- '-p[0-9]+' <<<"$rest" | head -n1 | cut -c3- || true)"
    in="$(grep -oE -- '-i[0-9.]+' <<<"$rest" | head -n1 | cut -c3- || true)"
    out="$(grep -oE -- '-e[0-9.]+' <<<"$rest" | head -n1 | cut -c3- || true)"
    if [[ -z "$pt" ]]; then
      if [[ "$t" == proxy ]]; then pt=3128; else pt=1080; fi
    fi
    echo "$t $pt ${in:--} ${out:--}"
  done < <(grep -E '^[[:space:]]*(proxy|socks)([[:space:]]|$)' "$CONF_FILE" || true)
}

# 线路模式：single（单线路）/ ip（按 IP 区分）/ port（按端口区分）
lines_mode() {
  local ents
  ents="$(listen_entries)"
  if ! grep -qE ' [0-9.]+$' <<<"$ents"; then
    echo single
  elif grep -qE '^[a-z]+ [0-9]+ - [0-9.]+$' <<<"$ents"; then
    echo port
  else
    echo ip
  fi
}

# 配置中所有监听端口（去重，空格分隔）
listen_ports() {
  listen_entries | awk '!seen[$2]++ { printf "%s ", $2 }'
}

# =====================================================================
#                               安装
# =====================================================================
check_env() {
  require_root
  command -v systemctl >/dev/null 2>&1 || error "未检测到 systemd，本脚本仅支持 systemd 系统"

  # r = 随机端口
  if [[ "$SOCKS_PORT" == [rR] ]]; then SOCKS_PORT="$(random_port)"; fi
  if [[ "$HTTP_PORT" == [rR] ]]; then
    HTTP_PORT="$(random_port)"
    while [[ "$HTTP_PORT" == "$SOCKS_PORT" ]]; do HTTP_PORT="$(random_port)"; done
  fi

  for p in "$SOCKS_PORT" "$HTTP_PORT"; do
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 0 && p <= 65535 )) || error "端口无效：$p"
  done
  (( SOCKS_PORT > 0 || HTTP_PORT > 0 )) || error "SOCKS_PORT 和 HTTP_PORT 不能同时为 0"
  (( SOCKS_PORT != HTTP_PORT )) || error "SOCKS_PORT 与 HTTP_PORT 不能相同"

  # 3proxy 配置中用户名/密码以 ':' 分隔，且不能含空白
  [[ "$PROXY_USER" =~ ^[A-Za-z0-9._-]+$ ]] || error "PROXY_USER 只能包含字母、数字、. _ -"
  if [[ -n "$PROXY_PASS" && ( "$PROXY_PASS" == *:* || "$PROXY_PASS" =~ [[:space:]] ) ]]; then
    error "PROXY_PASS 不能包含冒号或空白字符"
  fi
}

# 等待系统中其他 apt/dpkg 进程（如开机自动更新）结束，避免 "Could not get lock"
wait_for_apt() {
  local waited=0
  while pgrep -x apt-get >/dev/null || pgrep -x apt >/dev/null || pgrep -x dpkg >/dev/null \
        || pgrep -f '/usr/bin/unattended-upgrade( |$)' >/dev/null; do
    if (( waited == 0 )); then
      info "系统正在运行其他 apt 任务（通常是开机自动更新），等待其完成，最多 15 分钟..."
    fi
    if (( waited >= 900 )); then
      error "等待 apt 超时。可用 ps -ef | grep -E 'apt|dpkg' 查看占用进程，结束后重新运行脚本"
    fi
    sleep 5
    waited=$((waited + 5))
  done
  if (( waited > 0 )); then info "apt 已空闲，继续安装"; fi
}

# Ubuntu 官方源不可达时（部分机房线路到 Canonical 不通），自动切换到 kernel.org 镜像
ensure_apt_mirror() {
  grep -qi '^ID=ubuntu' /etc/os-release 2>/dev/null || return 0
  command -v curl >/dev/null 2>&1 || return 0
  local files=() f
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/ubuntu.sources; do
    if [[ -f "$f" ]] && grep -qE '(archive|security)\.ubuntu\.com' "$f"; then files+=("$f"); fi
  done
  (( ${#files[@]} > 0 )) || return 0
  if curl -4 -m 8 -fsSI http://archive.ubuntu.com/ubuntu/ >/dev/null 2>&1; then return 0; fi

  warn "无法访问 Ubuntu 官方软件源 archive.ubuntu.com"
  curl -4 -m 8 -fsSI http://mirrors.edge.kernel.org/ubuntu/ >/dev/null 2>&1 \
    || error "官方源和备用镜像 mirrors.edge.kernel.org 都无法访问，请检查服务器网络"
  for f in "${files[@]}"; do
    cp -a "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)"
    sed -i -E 's#https?://([a-z]+\.)?(archive|security)\.ubuntu\.com/ubuntu/?#http://mirrors.edge.kernel.org/ubuntu/#g' "$f"
  done
  info "已切换到镜像 mirrors.edge.kernel.org（原配置已备份为 .bak 文件）"
}

install_deps() {
  info "安装编译依赖..."
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    wait_for_apt
    ensure_apt_mirror
    apt-get -o DPkg::Lock::Timeout=600 -o Acquire::ForceIPv4=true update -y
    apt-get -o DPkg::Lock::Timeout=600 -o Acquire::ForceIPv4=true install -y build-essential curl ca-certificates tar libssl-dev
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y gcc make curl ca-certificates tar openssl-devel
  elif command -v yum >/dev/null 2>&1; then
    yum install -y gcc make curl ca-certificates tar openssl-devel
  else
    error "不支持的包管理器，请手动安装 gcc、make、curl、tar"
  fi
}

resolve_version() {
  if [[ -z "$VERSION" ]]; then
    info "获取 3proxy 最新版本..."
    VERSION="$(curl -fsSL --max-time 15 https://api.github.com/repos/3proxy/3proxy/releases/latest 2>/dev/null \
      | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/' || true)"
    if [[ -z "$VERSION" ]]; then
      warn "无法获取最新版本，使用默认版本 ${FALLBACK_VERSION}"
      VERSION="$FALLBACK_VERSION"
    fi
  fi
  info "将安装 3proxy ${VERSION}"
}

build_3proxy() {
  local workdir
  workdir="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$workdir'" EXIT

  local url="https://github.com/3proxy/3proxy/archive/refs/tags/${VERSION}.tar.gz"
  info "下载源码：${url}"
  curl -fL --retry 3 -o "${workdir}/3proxy.tar.gz" "$url" || error "下载失败，请检查版本号或网络"

  tar -xzf "${workdir}/3proxy.tar.gz" -C "$workdir"
  local srcdir
  srcdir="$(find "$workdir" -mindepth 1 -maxdepth 1 -type d -name '3proxy*' | head -n1)"
  [[ -n "$srcdir" ]] || error "解压后未找到源码目录"

  info "编译中（可能需要一两分钟）..."
  # 主程序先于插件编译；插件缺少可选依赖时编译失败不影响主程序
  if ! make -C "$srcdir" -f Makefile.Linux -j"$(nproc)" >"${workdir}/build.log" 2>&1; then
    warn "部分组件（通常是可选插件）编译失败，日志见下方末尾："
    tail -n 20 "${workdir}/build.log" >&2 || true
  fi

  local built="${srcdir}/bin/3proxy"
  [[ -x "$built" ]] || error "编译失败：未生成 3proxy 可执行文件"

  # 若服务正在运行，先停止，避免 "Text file busy"
  systemctl stop 3proxy 2>/dev/null || true
  install -m 0755 "$built" "$BIN_PATH"
  info "已安装可执行文件：${BIN_PATH}"
}

setup_user_dirs() {
  if ! id "$RUN_USER" >/dev/null 2>&1; then
    local nologin
    nologin="$(command -v nologin || echo /sbin/nologin)"
    useradd --system --no-create-home --shell "$nologin" "$RUN_USER"
    info "已创建系统用户：${RUN_USER}"
  fi
  mkdir -p "$CONF_DIR" "$LOG_DIR"
  chown "$RUN_USER":"$RUN_USER" "$LOG_DIR"
  chmod 750 "$LOG_DIR"
  echo "$VERSION" >"$VERSION_FILE"
}

write_config() {
  if [[ -f "$CONF_FILE" && "$FORCE_CONFIG" != "1" ]]; then
    warn "配置文件已存在，保留原配置：${CONF_FILE}（如需覆盖请设置 FORCE_CONFIG=1）"
    return
  fi

  if [[ -z "$PROXY_PASS" ]]; then
    PROXY_PASS="$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16 || true)"
  fi

  if [[ -f "$CONF_FILE" ]]; then
    cp -a "$CONF_FILE" "${CONF_FILE}.bak.$(date +%Y%m%d%H%M%S)"
  fi

  {
    echo "# 由 install-3proxy.sh 生成于 $(date '+%F %T')"
    echo "nserver 1.1.1.1"
    echo "nserver 8.8.8.8"
    echo "nscache 65536"
    echo "timeouts 1 5 30 60 180 1800 15 60"
    echo ""
    echo "log ${LOG_DIR}/3proxy.log D"
    echo 'logformat "L%Y-%m-%d %H:%M:%S %N.%p %E %U %C:%c %R:%r %O %I %h %T"'
    echo "rotate 30"
    echo ""
    echo "users ${PROXY_USER}:CL:${PROXY_PASS}"
    echo "auth strong"
    echo "allow ${PROXY_USER}"
    echo ""
    if (( HTTP_PORT  > 0 )); then echo "proxy -p${HTTP_PORT}"; fi
    if (( SOCKS_PORT > 0 )); then echo "socks -p${SOCKS_PORT}"; fi
  } >"$CONF_FILE"

  # 配置中含明文密码，仅允许 root 与运行用户读取
  chown root:"$RUN_USER" "$CONF_FILE"
  chmod 640 "$CONF_FILE"
  info "已生成配置文件：${CONF_FILE}"
}

write_service() {
  cat >"$SERVICE_FILE" <<EOF
[Unit]
Description=3proxy tiny proxy server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${RUN_USER}
Group=${RUN_USER}
ExecStart=${BIN_PATH} ${CONF_FILE}
ExecReload=/bin/kill -USR1 \$MAINPID
Restart=on-failure
RestartSec=3
LimitNOFILE=65535
# 允许以非 root 用户监听 1024 以下端口
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now 3proxy
  sleep 1
  systemctl is-active --quiet 3proxy || {
    journalctl -u 3proxy -n 20 --no-pager >&2 || true
    error "3proxy 服务启动失败"
  }
  info "3proxy 服务已启动并设为开机自启"
}

open_firewall() {
  [[ -f "$CONF_FILE" ]] || return 0
  local ports=() p fw
  for p in $(listen_ports); do ports+=("$p"); done
  (( ${#ports[@]} > 0 )) || return 0

  fw="$(ufw status 2>/dev/null || true)"
  if [[ "$fw" == *"Status: active"* ]]; then
    for p in "${ports[@]}"; do ufw allow "${p}/tcp" >/dev/null; done
    info "已在 ufw 放行端口：${ports[*]}"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    for p in "${ports[@]}"; do firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null; done
    firewall-cmd --reload >/dev/null
    info "已在 firewalld 放行端口：${ports[*]}"
  else
    info "未检测到启用中的 ufw/firewalld，跳过防火墙配置（云服务器请记得在安全组放行端口）"
  fi
}

do_install() {
  check_env
  install_deps
  resolve_version
  build_3proxy
  setup_user_dirs
  write_config
  write_service
  open_firewall
  echo
  info "安装完成！"
  show_info
}

# 全自动安装：等同于在「安装 / 重装」里每一步都直接回车
#   新装：用户名 proxyuser、随机密码、SOCKS5 和 HTTP 各一个随机端口
#   已装过：保留原有账号、端口和线路，只重新编译程序、更新服务
auto_install() {
  if [[ -f "$CONF_FILE" ]]; then
    info "检测到已有配置，将保留原有账号、端口和线路"
  else
    info "全部使用默认设置：用户名 ${PROXY_USER}，随机密码，SOCKS5 和 HTTP 各一个随机端口"
  fi
  do_install
}

# 菜单中的安装：交互式询问参数
menu_install() {
  local v=""
  if [[ -f "$CONF_FILE" ]]; then
    ask "检测到已有配置，是否重新生成（会覆盖账号和端口）？[y/N] " v
    if [[ "$v" =~ ^[Yy]$ ]]; then FORCE_CONFIG=1; fi
  fi
  if [[ ! -f "$CONF_FILE" || "$FORCE_CONFIG" == "1" ]]; then
    ask "代理用户名 [${PROXY_USER}]: " v;              if [[ -n "$v" ]]; then PROXY_USER="$v"; fi
    ask "代理密码（留空随机生成）: " v;                if [[ -n "$v" ]]; then PROXY_PASS="$v"; fi
    ask "SOCKS5 端口（回车随机，0 不启用）: " v; SOCKS_PORT="${v:-r}"
    ask "HTTP 端口（回车随机，0 不启用）: " v;   HTTP_PORT="${v:-r}"
  fi
  do_install
}

# =====================================================================
#                              信息与检查
# =====================================================================
show_info() {
  if ! read_config; then
    warn "未找到配置文件 ${CONF_FILE}，请先安装"
    return 0
  fi
  local ip mode t pt in out host pub lastout="__none__" n=0
  ip="$(get_ip)"
  mode="$(lines_mode)"
  echo
  echo "================ 3proxy 连接信息 ================"
  echo " 版本      : $(cat "$VERSION_FILE" 2>/dev/null || echo 未知)"
  echo " 配置文件  : ${CONF_FILE}"
  echo " 日志目录  : ${LOG_DIR}"
  echo " 用户名    : ${CFG_USER}"
  echo " 密码      : ${CFG_PASS}"
  case "$mode" in
    port) echo " 线路模式  : 多线路 · 按端口区分（都连 ${ip}，端口决定出口 IP）" ;;
    ip)   echo " 线路模式  : 多线路 · 按 IP 区分（连接哪个 IP，就从哪个 IP 出去）" ;;
  esac
  while read -r t pt in out; do
    [[ -n "$t" ]] || continue
    if [[ "$mode" != single && "$out" != "$lastout" ]]; then
      n=$((n + 1))
      lastout="$out"
      pub="$(public_ip_of "$out")"
      pub="${pub:-$out}"
      echo " ---- 线路 ${n}：出口 IP ${pub}"
    fi
    if [[ "$in" == - ]]; then
      host="$ip"
    elif [[ "$in" == "$out" ]]; then
      host="$pub"
    else
      host="$(public_ip_of "$in")"
      host="${host:-$in}"
    fi
    if [[ "$t" == socks ]]; then
      echo "   SOCKS5  : socks5://${CFG_USER}:${CFG_PASS}@${host}:${pt}"
    else
      echo "   HTTP    : http://${CFG_USER}:${CFG_PASS}@${host}:${pt}"
    fi
  done < <(listen_entries)
  echo "================================================="
}

CHECK_FAIL=0
chk_ok()   { echo -e "  \033[32m✓\033[0m $*"; }
chk_bad()  { echo -e "  \033[31m✗\033[0m $*"; CHECK_FAIL=$((CHECK_FAIL + 1)); }
chk_warn() { echo -e "  \033[33m!\033[0m $*"; }

check_status() {
  CHECK_FAIL=0
  echo
  echo "================ 3proxy 状态检查 ================"

  # 1. 程序
  if [[ -x "$BIN_PATH" ]]; then
    chk_ok "程序已安装：${BIN_PATH}（版本 $(cat "$VERSION_FILE" 2>/dev/null || echo 未知)）"
  else
    chk_bad "程序未安装：${BIN_PATH} 不存在"
  fi

  # 2. 配置
  if read_config; then
    chk_ok "配置文件存在：${CONF_FILE}"
    if [[ -z "$CFG_HTTP" && -z "$CFG_SOCKS" ]]; then
      chk_bad "配置中没有 proxy / socks 监听项"
    fi
  else
    chk_bad "配置文件不存在：${CONF_FILE}"
  fi

  # 3. 服务
  if systemctl is-active --quiet 3proxy 2>/dev/null; then
    local since
    since="$(systemctl show 3proxy -p ActiveEnterTimestamp --value 2>/dev/null || true)"
    chk_ok "服务运行中（启动于 ${since:-未知}）"
  else
    chk_bad "服务未运行（$(systemctl is-active 3proxy 2>/dev/null || true)）"
  fi
  if systemctl is-enabled --quiet 3proxy 2>/dev/null; then
    chk_ok "已设为开机自启"
  else
    chk_warn "未设为开机自启（可执行 systemctl enable 3proxy）"
  fi

  # 4. 端口监听
  local listen ents t pt in out name seen=" "
  ents="$(listen_entries)"
  listen="$(ss -lnt 2>/dev/null || netstat -lnt 2>/dev/null || true)"
  while read -r t pt in out; do
    [[ -n "$t" ]] || continue
    [[ "$seen" == *" $pt "* ]] && continue
    seen+="$pt "
    if [[ "$t" == socks ]]; then name=SOCKS5; else name=HTTP; fi
    if grep -qE ":${pt}[[:space:]]" <<<"$listen"; then
      chk_ok "${name} 端口 ${pt} 正在监听"
    else
      chk_bad "${name} 端口 ${pt} 未监听"
    fi
  done <<<"$ents"

  # 5. 多线路的出口 IP 是否还在网卡上
  local have_ips missing=() ip
  have_ips="$(local_ipv4s)"
  while read -r t pt in out; do
    [[ -n "$t" && "$out" != - ]] || continue
    grep -qxF "$out" <<<"$have_ips" && continue
    [[ " ${missing[*]-} " == *" $out "* ]] || missing+=("$out")
  done <<<"$ents"
  # 记录过的额外 IP 掉了：直接补绑，再看还缺哪些
  if (( ${#missing[@]} > 0 )) && [[ $EUID -eq 0 && -x "$EXTRA_IPS_BIN" && -s "$EXTRA_IPS_FILE" ]]; then
    "$EXTRA_IPS_BIN" >/dev/null 2>&1 || true
    have_ips="$(local_ipv4s)"
    local still=()
    for ip in "${missing[@]}"; do
      if grep -qxF "$ip" <<<"$have_ips"; then
        chk_warn "出口 IP ${ip} 曾从网卡上掉了，已自动重新绑定"
      else
        still+=("$ip")
      fi
    done
    missing=(${still[@]+"${still[@]}"})
  fi
  for ip in ${missing[@]+"${missing[@]}"}; do
    chk_bad "出口 IP ${ip} 不在网卡上（可能被系统网络服务清掉了），对应线路无法出网"
  done
  if (( ${#missing[@]} > 0 )); then
    echo "      修复：执行 addip ${missing[*]}，会重新绑定，并启用每 30 秒自动补回"
  elif [[ -s "$EXTRA_IPS_FILE" ]] && ! systemctl is-active --quiet 3proxy-extra-ips.timer 2>/dev/null; then
    chk_warn "额外 IP 只在开机时绑定，被系统清掉后不会自动补回（执行 addip 任一已有 IP 即可升级）"
  fi

  # 6. 本机代理连通性（多线路时逐条测试）
  if [[ -n "${CFG_USER:-}" ]]; then
    local host label scheme res
    while read -r t pt in out; do
      [[ -n "$t" ]] || continue
      if [[ "$in" == - ]]; then host=127.0.0.1; else host="$in"; fi
      if [[ "$out" == - ]]; then label=""; else label="[出口 ${out}] "; fi
      if [[ "$t" == socks ]]; then scheme=socks5h; name=SOCKS5; else scheme=http; name=HTTP; fi
      res="$(curl -sS --max-time 10 -x "${scheme}://${host}:${pt}" -U "${CFG_USER}:${CFG_PASS}" https://api.ipify.org 2>&1 || echo "__FAIL__ $?")"
      if [[ "$res" == *__FAIL__* ]]; then
        chk_bad "${label}${name} 端口 ${pt} 测试失败：$(head -n1 <<<"$res")"
      else
        chk_ok "${label}${name} 端口 ${pt} 可用，出口 IP：${res}"
      fi
    done <<<"$ents"
  fi

  # 7. 防火墙
  local fw p ports=()
  for p in $(listen_ports); do ports+=("$p"); done
  fw="$(ufw status 2>/dev/null || true)"
  if [[ "$fw" == *"Status: active"* ]]; then
    for p in ${ports[@]+"${ports[@]}"}; do
      if grep -qE "^${p}(/tcp)?[[:space:]].*ALLOW" <<<"$fw"; then
        chk_ok "ufw 已放行端口 ${p}"
      else
        chk_bad "ufw 未放行端口 ${p}（可执行 ufw allow ${p}/tcp）"
      fi
    done
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    for p in ${ports[@]+"${ports[@]}"}; do
      if firewall-cmd --query-port="${p}/tcp" >/dev/null 2>&1; then
        chk_ok "firewalld 已放行端口 ${p}"
      else
        chk_bad "firewalld 未放行端口 ${p}"
      fi
    done
  else
    chk_ok "系统防火墙未启用（云服务器请确认安全组已放行端口 ${ports[*]:-}）"
  fi

  # 8. 日志
  local latest
  latest="$(ls -t "${LOG_DIR}"/3proxy.log* 2>/dev/null | head -n1 || true)"
  if [[ -n "$latest" ]]; then
    chk_ok "最新访问日志：${latest}（$(wc -l <"$latest" | tr -d ' ') 条记录）"
  else
    chk_warn "暂无访问日志（还没有人使用过代理时属于正常）"
  fi

  echo "-------------------------------------------------"
  if (( CHECK_FAIL == 0 )); then
    echo -e " 结论：\033[32m一切正常\033[0m"
  else
    echo -e " 结论：\033[31m发现 ${CHECK_FAIL} 项异常\033[0m"
    if ! systemctl is-active --quiet 3proxy 2>/dev/null && [[ -x "$BIN_PATH" ]]; then
      echo " 最近的服务日志："
      journalctl -u 3proxy -n 10 --no-pager 2>/dev/null | sed 's/^/   /' || true
    fi
  fi
  echo "================================================="
  return 0
}

show_log() {
  echo "------ 服务日志（最近 30 行）------"
  journalctl -u 3proxy -n 30 --no-pager 2>/dev/null || true
  local latest
  latest="$(ls -t "${LOG_DIR}"/3proxy.log* 2>/dev/null | head -n1 || true)"
  if [[ -n "$latest" ]]; then
    echo
    echo "------ 访问日志 ${latest}（最近 20 行）------"
    tail -n 20 "$latest"
  fi
}

# ---------- 修改端口 ----------
random_port() {
  # $1：额外要避开的端口（空格分隔）
  local p listen exclude=" ${1:-} "
  listen="$(ss -lnt 2>/dev/null || netstat -lnt 2>/dev/null || true)"
  while :; do
    p=$(( ((RANDOM << 15) | RANDOM) % 40000 + 20000 ))
    [[ "$exclude" == *" $p "* ]] && continue
    if ! grep -qE ":${p}[[:space:]]" <<<"$listen"; then break; fi
  done
  echo "$p"
}

# change_ports [新SOCKS端口] [新HTTP端口]；不传参数时交互式询问
# 端口值：数字 = 新端口，r = 随机，0 = 关闭，留空 = 保持不变
change_ports() {
  require_root
  read_config || error "未找到配置文件 ${CONF_FILE}，请先安装"
  if [[ "$(lines_mode)" == port ]]; then
    warn "当前是「按端口区分」的多线路，每条线路端口不同。"
    echo "  如需重新分配端口，请重新运行多线路功能：bash install-3proxy.sh lines port"
    return 0
  fi
  local new_socks="${1:-}" new_http="${2:-}" p listen
  if [[ -z "$new_socks" && -z "$new_http" ]]; then
    echo "当前端口：SOCKS5=${CFG_SOCKS:-未启用}  HTTP=${CFG_HTTP:-未启用}"
    ask "新的 SOCKS5 端口（回车保持不变，r 随机，0 关闭）: " new_socks
    ask "新的 HTTP 端口（回车保持不变，r 随机，0 关闭）: " new_http
  fi
  [[ -n "$new_socks" ]] || new_socks="${CFG_SOCKS:-0}"
  [[ -n "$new_http"  ]] || new_http="${CFG_HTTP:-0}"
  if [[ "$new_socks" == [rR] ]]; then new_socks="$(random_port)"; fi
  if [[ "$new_http"  == [rR] ]]; then new_http="$(random_port)"; fi

  for p in "$new_socks" "$new_http"; do
    [[ "$p" =~ ^[0-9]+$ ]] && (( p <= 65535 )) || error "端口无效：$p"
  done
  (( new_socks > 0 || new_http > 0 )) || error "SOCKS5 和 HTTP 不能同时关闭"
  (( new_socks != new_http )) || error "SOCKS5 与 HTTP 端口不能相同"

  listen="$(ss -lnt 2>/dev/null || netstat -lnt 2>/dev/null || true)"
  for p in "$new_socks" "$new_http"; do
    (( p > 0 )) || continue
    [[ "$p" == "${CFG_SOCKS:-}" || "$p" == "${CFG_HTTP:-}" ]] && continue
    if grep -qE ":${p}[[:space:]]" <<<"$listen"; then
      error "端口 ${p} 已被其他程序占用，请换一个"
    fi
  done

  if [[ "$new_socks" == "${CFG_SOCKS:-0}" && "$new_http" == "${CFG_HTTP:-0}" ]]; then
    info "端口没有变化"
    return 0
  fi

  # 保留多线路设置，只换端口
  local lips=() lip
  while IFS= read -r lip; do [[ -n "$lip" ]] && lips+=("$lip"); done < <(config_line_ips)
  apply_listen "$new_socks" "$new_http" ${lips[@]+"${lips[@]}"}
  info "端口已修改：SOCKS5=$( (( new_socks > 0 )) && echo "$new_socks" || echo 关闭)  HTTP=$( (( new_http > 0 )) && echo "$new_http" || echo 关闭)"
  open_firewall
  show_info
  warn "云服务器请记得在安全组放行新端口，并同步修改客户端设置"
}

# apply_listen <SOCKS端口> <HTTP端口> [出口IP...]
# 重写监听配置并重启。带出口 IP 时每个 IP 一条线路（入口 IP = 出口 IP）。
# 启动失败自动恢复原配置。端口为 0 表示不启用。
# commit_listen <监听配置文本>：替换配置中的全部 proxy/socks 行并重启，失败自动回滚
commit_listen() {
  local text=$1 backup rest
  backup="${CONF_FILE}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$CONF_FILE" "$backup"
  rest="$(grep -vE '^[[:space:]]*(proxy|socks)([[:space:]]|$)' "$CONF_FILE" || true)"
  printf '%s\n%s' "$rest" "$text" >"$CONF_FILE"
  chown root:"$RUN_USER" "$CONF_FILE"
  chmod 640 "$CONF_FILE"

  systemctl restart 3proxy
  sleep 1
  if ! systemctl is-active --quiet 3proxy; then
    journalctl -u 3proxy -n 10 --no-pager >&2 || true
    cp -a "$backup" "$CONF_FILE"
    systemctl restart 3proxy || true
    error "新配置启动失败，已恢复原配置"
  fi
}

# apply_listen <SOCKS端口> <HTTP端口> [出口IP...]
# 不带 IP：单线路；带 IP：按 IP 区分的多线路（每个 IP 一条线路，入口 IP = 出口 IP，端口相同）
apply_listen() {
  local s=$1 h=$2 ip text=""
  shift 2
  if (( $# == 0 )); then
    if (( s > 0 )); then text+="socks -p${s}"$'\n'; fi
    if (( h > 0 )); then text+="proxy -p${h}"$'\n'; fi
  else
    for ip in "$@"; do
      if (( s > 0 )); then text+="socks -p${s} -i${ip} -e${ip}"$'\n'; fi
      if (( h > 0 )); then text+="proxy -p${h} -i${ip} -e${ip}"$'\n'; fi
    done
  fi
  commit_listen "$text"
}

# apply_lines_by_port <出口IP...>
# 按端口区分的多线路：所有线路监听全部 IP，每条线路分配不同的随机端口，端口决定出口 IP
apply_lines_by_port() {
  local ip sp hp used="" text=""
  for ip in "$@"; do
    if [[ -n "${CFG_SOCKS:-}" ]]; then
      sp="$(random_port "$used")"; used+=" $sp"
      text+="socks -p${sp} -e${ip}"$'\n'
    fi
    if [[ -n "${CFG_HTTP:-}" ]]; then
      hp="$(random_port "$used")"; used+=" $hp"
      text+="proxy -p${hp} -e${ip}"$'\n'
    fi
  done
  commit_listen "$text"
}

# ---------- 绑定额外 IP ----------
valid_ipv4() {
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  local i
  for i in 1 2 3 4; do (( 10#${BASH_REMATCH[$i]} <= 255 )) || return 1; done
}

# 确保有 iputils 版 arping（检测 IP 冲突、通知网关用）；装不上返回 1，相关步骤跳过
ensure_arping() {
  [[ "$(arping -V 2>&1 || true)" == *iputils* ]] && return 0
  command -v arping >/dev/null 2>&1 && return 1   # 其他实现的 arping，参数不兼容
  if command -v apt-get >/dev/null 2>&1; then
    wait_for_apt
    apt-get -o DPkg::Lock::Timeout=600 -o Acquire::ForceIPv4=true install -y iputils-arping >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y iputils >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y iputils >/dev/null 2>&1 || true
  fi
  [[ "$(arping -V 2>&1 || true)" == *iputils* ]]
}

# 绑定前做重复地址检测：如果局域网里有别的机器在用这个 IP，输出它的 MAC
# （网关自己代答的回复不算冲突）
ip_owner_mac() {
  local ip=$1 nic=$2 gwmac=$3 out mac
  out="$(arping -D -c 2 -w 3 -I "$nic" "$ip" 2>/dev/null || true)"
  mac="$(grep -oiE '\[[0-9a-f]{2}(:[0-9a-f]{2}){5}\]' <<<"$out" | head -n1 | tr -d '[]' | tr 'A-F' 'a-f' || true)"
  if [[ -n "$mac" && "$mac" != "$gwmac" ]]; then echo "$mac"; fi
  return 0
}

# 绑定后主动通知网关「这个 IP 现在在我这」，刷新它可能残留的旧 ARP 记录
announce_ip() {
  local ip=$1 nic=$2 gw=$3 have_arping=$4
  if (( have_arping )); then
    arping -U -c 2 -I "$nic" -s "$ip" "$ip" >/dev/null 2>&1 || true
    if [[ -n "$gw" ]]; then arping -c 2 -w 3 -I "$nic" -s "$ip" "$gw" >/dev/null 2>&1 || true; fi
  fi
  if [[ -n "$gw" ]]; then ping -c 2 -W 1 -I "$ip" "$gw" >/dev/null 2>&1 || true; fi
  return 0
}

# 用指定源 IP 访问外网，换 3 个检测站各试一次；成功时输出公网出口 IP
probe_egress() {
  local ip=$1 url pub first=1
  for url in https://api.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
    if (( ! first )); then sleep 2; fi
    first=0
    pub="$(curl -4 -fsS --max-time 8 --interface "$ip" "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if valid_ipv4 "$pub"; then echo "$pub"; return 0; fi
  done
  return 0
}

# 写入自动绑定服务：开机绑定一次，之后每 30 秒检查，被系统清掉的 IP 自动补回
# （不修改系统网络配置，出错也不会导致断网）
persist_extra_ips() {
  local nic=$1 ip
  shift
  mkdir -p "$CONF_DIR"
  touch "$EXTRA_IPS_FILE"
  for ip in "$@"; do
    if ! grep -qE "^${ip//./\\.}[[:space:]]" "$EXTRA_IPS_FILE"; then
      echo "${ip} ${nic}" >>"$EXTRA_IPS_FILE"
    fi
  done

  cat >"$EXTRA_IPS_BIN" <<'EOF'
#!/bin/sh
# 由 install-3proxy.sh 生成：把额外 IP 绑定到网卡。
# 开机时运行，之后由定时器每 30 秒运行一次：系统网络服务重启或更新时
# 可能清掉不在其配置里的 IP，这里发现缺了就补回。
LIST=/etc/3proxy/extra-ips
[ -f "$LIST" ] || exit 0
GW=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
while read -r addr nic; do
  [ -n "$addr" ] && [ -n "$nic" ] || continue
  # 已在网卡上时 ip addr add 会失败，什么也不做
  if ip addr add "$addr/32" dev "$nic" 2>/dev/null; then
    logger -t 3proxy-extra-ips "已重新绑定 $addr 到 $nic" 2>/dev/null || true
    # 通知网关刷新 ARP 记录，避免新绑上的 IP 不通
    if command -v arping >/dev/null 2>&1; then
      arping -U -c 2 -I "$nic" -s "$addr" "$addr" >/dev/null 2>&1 || true
    fi
    if [ -n "$GW" ]; then ping -c 1 -W 1 -I "$addr" "$GW" >/dev/null 2>&1 || true; fi
  fi
done < "$LIST"
exit 0
EOF
  chmod 755 "$EXTRA_IPS_BIN"

  cat >"$EXTRA_IPS_UNIT" <<EOF
[Unit]
Description=Bind extra IPv4 addresses for 3proxy
After=network-online.target
Wants=network-online.target
Before=3proxy.service

[Service]
Type=oneshot
ExecStart=${EXTRA_IPS_BIN}

[Install]
WantedBy=multi-user.target
EOF

  cat >"$EXTRA_IPS_TIMER" <<EOF
[Unit]
Description=Re-bind extra IPv4 addresses for 3proxy if they disappear

[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable 3proxy-extra-ips.service >/dev/null 2>&1
  systemctl enable --now 3proxy-extra-ips.timer >/dev/null 2>&1
  # 立即补绑一次：此前被清掉的 IP 马上恢复
  systemctl start 3proxy-extra-ips.service >/dev/null 2>&1 || true
}

# 已记录额外 IP、但自动补绑定时器还没装（旧版本只在开机时绑定一次）时，自动装上，
# 并立即把掉了的 IP 补回来。脚本每次以 root 运行菜单 / 检查等命令时都会调用。
upgrade_extra_ips() {
  [[ $EUID -eq 0 && -s "$EXTRA_IPS_FILE" && ! -f "$EXTRA_IPS_TIMER" ]] || return 0
  command -v systemctl >/dev/null 2>&1 || return 0
  persist_extra_ips "$(awk 'NF >= 2 { print $2; exit }' "$EXTRA_IPS_FILE")"
  info "已启用额外 IP 自动补绑（$(awk 'NF >= 2' "$EXTRA_IPS_FILE" | wc -l | tr -d ' ') 个 IP，每 30 秒检查一次，掉了自动补回）"
}

# add_ips [IP...]：逐个绑定并测试，可用的永久保存，然后建立多线路
# 支持空格或逗号分隔，以及 70.240.41.80-90 这样的末段范围
add_ips() {
  require_root
  local input="$*" tok base a b i ip nic cur pub ans="" gw="" gwmac="" have_arping owner
  local ips=() ok=() bad=()
  if [[ -z "$input" ]]; then
    echo "请输入服务商分配的额外 IP（空格或逗号分隔，支持 70.240.41.80-90 这样的范围）"
    ask "> " input
  fi
  input="${input//,/ }"
  [[ -n "${input// /}" ]] || error "没有输入 IP"

  for tok in $input; do
    if [[ "$tok" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})\.([0-9]{1,3})-([0-9]{1,3})$ ]]; then
      base="${BASH_REMATCH[1]}"; a=$((10#${BASH_REMATCH[2]})); b=$((10#${BASH_REMATCH[3]}))
      (( a <= b && b <= 255 )) && valid_ipv4 "${base}.${a}" || error "范围无效：$tok"
      for (( i = a; i <= b; i++ )); do ips+=("${base}.${i}"); done
    elif valid_ipv4 "$tok"; then
      ips+=("$tok")
    else
      error "IP 格式无效：$tok"
    fi
  done
  (( ${#ips[@]} <= 256 )) || error "一次最多添加 256 个 IP"

  nic="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  [[ -n "$nic" ]] || error "无法检测默认网卡"
  cur="$(ip -4 -o addr show 2>/dev/null | awk '{split($4, x, "/"); print x[1]}')"

  gw="$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')"
  have_arping=0
  if ensure_arping; then
    have_arping=1
  else
    warn "未能安装 arping，将跳过 IP 冲突检测"
  fi
  if [[ -n "$gw" ]]; then
    ping -c 1 -W 1 "$gw" >/dev/null 2>&1 || true
    gwmac="$(ip neigh show "$gw" dev "$nic" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="lladdr"){print tolower($(i+1)); exit}}')"
  fi

  info "使用网卡 ${nic}，逐个测试 ${#ips[@]} 个 IP（可用的几秒完成，不可用的最多约 40 秒）..."
  for ip in "${ips[@]}"; do
    if grep -qxF "$ip" <<<"$cur"; then
      echo "  - ${ip} 已在网卡上，跳过"
      continue
    fi
    if (( have_arping )); then
      owner="$(ip_owner_mac "$ip" "$nic" "$gwmac")"
      if [[ -n "$owner" ]]; then
        bad+=("${ip}|conflict")
        echo -e "  \033[31m✗\033[0m ${ip} 正被另一台设备（MAC ${owner}）使用，未绑定"
        continue
      fi
    fi
    ip addr add "${ip}/32" dev "$nic"
    announce_ip "$ip" "$nic" "$gw" "$have_arping"
    pub="$(probe_egress "$ip")"
    if [[ -n "$pub" ]]; then
      ok+=("$ip")
      echo -e "  \033[32m✓\033[0m ${ip} 可用（出口 ${pub}）"
    else
      ip addr del "${ip}/32" dev "$nic" 2>/dev/null || true
      bad+=("${ip}|noroute")
      echo -e "  \033[31m✗\033[0m ${ip} 无法出网，已撤销"
    fi
  done

  if (( ${#bad[@]} > 0 )); then
    echo
    warn "以下 IP 没有绑定成功："
    for i in "${bad[@]}"; do
      if [[ "${i#*|}" == conflict ]]; then
        echo "  ${i%%|*}：局域网里已有别的机器在用它。请让服务商确认这个 IP 是否真的只分给了你，或者换一个。"
      else
        echo "  ${i%%|*}：已通知网关并重试 3 次，仍然不通。通常是服务商还没开通这个 IP 的路由。"
        echo "      先在服务商面板里重启一次 VPS（很多服务商重启时才下发新 IP），再执行 addip 重试；"
        echo "      还不行就发工单：「${i%%|*} 已分配给本机，但从该 IP 无法出站」。"
      fi
    done
  fi

  if (( ${#ok[@]} == 0 )); then
    if [[ -s "$EXTRA_IPS_FILE" ]]; then
      # 已有额外 IP 时刷新自动绑定服务（旧版本只在开机时绑定一次）
      persist_extra_ips "$nic"
      info "没有新增 IP；已更新自动绑定服务（每 30 秒检查一次，掉了自动补回）"
    else
      warn "没有新增可用 IP"
    fi
    return 0
  fi
  persist_extra_ips "$nic" "${ok[@]}"
  info "已绑定 ${#ok[@]} 个 IP，并设为自动绑定（开机时绑定，之后每 30 秒检查一次，掉了自动补回）"

  if [[ -f "$CONF_FILE" ]]; then
    ask "现在为所有 IP 建立多线路？[Y/n] " ans
    if [[ ! "$ans" =~ ^[Nn]$ ]]; then setup_lines; fi
  fi
}

# ---------- 多线路 ----------
# setup_lines        检测本机所有 IP，每个 IP 建一条线路
# setup_lines off    恢复为单线路
setup_lines() {
  require_root
  read_config || error "未找到配置文件 ${CONF_FILE}，请先安装"
  local arg="${1:-}"

  if [[ "$arg" == "off" ]]; then
    if [[ "$(lines_mode)" == port ]]; then
      # 按端口模式下各线路端口不同，恢复单线路时重新随机一组端口
      apply_listen "$( [[ -n "${CFG_SOCKS:-}" ]] && random_port || echo 0)" \
                   "$( [[ -n "${CFG_HTTP:-}"  ]] && random_port "${CFG_SOCKS:-}" || echo 0)"
    else
      apply_listen "${CFG_SOCKS:-0}" "${CFG_HTTP:-0}"
    fi
    open_firewall
    info "已恢复为单线路"
    show_info
    return 0
  fi
  [[ -z "$arg" || "$arg" == port || "$arg" == ip ]] || error "用法：lines [port|ip|off]"

  local ips=() sel=() ip pub ans="" n=0 mode="$arg"
  while IFS= read -r ip; do [[ -n "$ip" ]] && ips+=("$ip"); done < <(local_ipv4s)
  info "网卡上检测到 ${#ips[@]} 个 IPv4 地址，正在逐个测试出网..."
  for ip in ${ips[@]+"${ips[@]}"}; do
    pub="$(public_ip_of "$ip")"
    if [[ -n "$pub" ]]; then
      n=$((n + 1))
      sel+=("$ip")
      echo "  线路 ${n}：本机地址 ${ip}  →  出口公网 IP ${pub}"
    else
      echo "  跳过 ${ip}（无法通过该地址访问外网）"
    fi
  done

  if (( ${#sel[@]} < 2 )); then
    warn "可用的 IP 少于 2 个，无法建立多线路。"
    echo "  服务商分配的额外 IP 需要先绑定到网卡上，脚本才能识别。"
    echo "  请使用菜单「绑定额外 IP」，或执行：bash install-3proxy.sh addip <IP...>"
    return 0
  fi

  if [[ -z "$mode" ]]; then
    echo
    echo "线路区分方式："
    echo "  1) 按端口区分：所有线路都连同一个 IP（$(get_ip)），每条线路端口不同（默认）"
    echo "  2) 按 IP 区分：每条线路连各自的 IP，端口相同"
    ask "请选择 [1/2，回车默认 1]: " ans
    if [[ "$ans" == 2 ]]; then mode=ip; else mode=port; fi
  fi

  if [[ "$mode" == ip ]]; then
    ask "为以上 ${#sel[@]} 个 IP 各建立一条线路（按 IP 区分，账号和端口不变）？[Y/n] " ans
  else
    ask "为以上 ${#sel[@]} 个 IP 各建立一条线路（按端口区分，账号不变，每条线路分配新的随机端口）？[Y/n] " ans
  fi
  if [[ "$ans" =~ ^[Nn]$ ]]; then
    info "已取消"
    return 0
  fi

  if [[ "$mode" == ip ]]; then
    apply_listen "${CFG_SOCKS:-0}" "${CFG_HTTP:-0}" "${sel[@]}"
  else
    apply_lines_by_port "${sel[@]}"
  fi
  open_firewall
  info "已建立 ${#sel[@]} 条线路"
  show_info
  warn "云服务器请确认安全组已放行以上所有端口"
}

service_ctl() {
  require_root
  [[ -f "$SERVICE_FILE" ]] || error "3proxy 未安装"
  systemctl "$1" 3proxy
  sleep 1
  if systemctl is-active --quiet 3proxy; then
    info "3proxy 当前状态：运行中"
  else
    info "3proxy 当前状态：已停止"
  fi
}

# =====================================================================
#                               卸载
# =====================================================================
uninstall() {
  require_root
  local ans=""
  ask "确认卸载 3proxy？[y/N] " ans
  if [[ $HAS_TTY == 1 && ! "$ans" =~ ^[Yy]$ ]]; then
    info "已取消"
    return 0
  fi
  info "卸载 3proxy..."
  systemctl disable --now 3proxy 2>/dev/null || true
  systemctl disable --now 3proxy-extra-ips.timer 2>/dev/null || true
  systemctl disable 3proxy-extra-ips 2>/dev/null || true
  rm -f "$SERVICE_FILE" "$BIN_PATH" "$EXTRA_IPS_UNIT" "$EXTRA_IPS_TIMER" "$EXTRA_IPS_BIN"
  systemctl daemon-reload 2>/dev/null || true
  ask "是否同时删除配置 ${CONF_DIR} 和日志 ${LOG_DIR}？[y/N] " ans
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    rm -rf "$CONF_DIR" "$LOG_DIR"
    userdel "$RUN_USER" 2>/dev/null || true
    info "已删除配置、日志和运行用户"
  fi
  info "卸载完成"
}

# =====================================================================
#                               菜单
# =====================================================================
status_text() {
  if [[ ! -x "$BIN_PATH" ]]; then
    echo -e "\033[33m未安装\033[0m"
  elif systemctl is-active --quiet 3proxy 2>/dev/null; then
    echo -e "\033[32m运行中\033[0m"
  else
    echo -e "\033[31m已停止\033[0m"
  fi
}

menu() {
  require_root
  local choice="" _
  while true; do
    echo
    echo "=========== 3proxy 管理菜单 ==========="
    echo -e " 当前状态：$(status_text)"
    echo "---------------------------------------"
    echo "  1. 安装 / 重装 3proxy（逐项设置）"
    echo "  2. 全自动安装（全部默认，不用回答问题）"
    echo "  3. 检查运行状态"
    echo "  4. 查看账号与连接信息"
    echo "  5. 修改端口"
    echo "  6. 绑定额外 IP"
    echo "  7. 多线路（每个 IP 一条线路，可按端口或按 IP 区分）"
    echo "  8. 恢复单线路"
    echo "  9. 启动服务"
    echo " 10. 停止服务"
    echo " 11. 重启服务"
    echo " 12. 查看日志"
    echo " 13. 卸载 3proxy"
    echo "  0. 退出"
    echo "======================================="
    ask "请输入选项 [0-13]: " choice
    case "$choice" in
      1) menu_install ;;
      2) auto_install ;;
      3) check_status ;;
      4) show_info ;;
      5) change_ports ;;
      6) add_ips ;;
      7) setup_lines ;;
      8) setup_lines off ;;
      9) service_ctl start ;;
      10) service_ctl stop ;;
      11) service_ctl restart ;;
      12) show_log ;;
      13) uninstall ;;
      0|q|Q) exit 0 ;;
      *) warn "无效选项：${choice}" ;;
    esac
    ask "按回车键返回菜单..." _
  done
}

# 解析 install 的命令行参数（支持 --user x 和 --user=x 两种写法）
parse_install_args() {
  local given=0 opt
  while (( $# > 0 )); do
    if [[ "$1" == --*=* ]]; then
      opt="$1"; shift
      set -- "${opt%%=*}" "${opt#*=}" "$@"
    fi
    case "$1" in
      -f|--force) FORCE_CONFIG=1; shift; continue ;;
      -h|--help)  usage; exit 0 ;;
      -u|--user|-p|--pass|--password|-s|--socks|--socks-port|-H|--http|--http-port|-v|--version)
        (( $# >= 2 )) || error "参数 $1 需要一个值" ;;
      *) error "未知参数：$1（查看用法：bash install-3proxy.sh help）" ;;
    esac
    case "$1" in
      -u|--user)                PROXY_USER="$2"; given=1 ;;
      -p|--pass|--password)     PROXY_PASS="$2"; given=1 ;;
      -s|--socks|--socks-port)  SOCKS_PORT="$2"; given=1 ;;
      -H|--http|--http-port)    HTTP_PORT="$2";  given=1 ;;
      -v|--version)             VERSION="$2" ;;
    esac
    shift 2
  done
  # 已安装过又传了账号/端口：不加 --force 就停下，避免以为改了其实没改，或者误覆盖多线路配置
  if (( given )) && [[ -f "$CONF_FILE" && "$FORCE_CONFIG" != "1" ]]; then
    error "已有配置 ${CONF_FILE}。要用新的账号/端口覆盖（多线路会恢复为单线路），请加 --force；只改端口可用 port 命令"
  fi
  return 0
}

usage() {
  echo "用法: $0 [install|check|info|port|lines|start|stop|restart|log|uninstall]"
  echo "      $0 install -u 用户名 -p 密码 -s SOCKS5端口 -H HTTP端口 [-f]   # 不填的项用默认值；-f 覆盖已有配置"
  echo "      $0 lines [port|ip]  # 每个 IP 一条线路：port=按端口区分，ip=按 IP 区分；lines off 恢复单线路"
  echo "      $0 addip 1.2.3.4 1.2.3.10-20   # 绑定额外 IP 并建立多线路"
  echo "      $0 port <SOCKS5端口> <HTTP端口>   # 端口填 r 随机、0 关闭"
  echo "不带参数运行时进入交互式菜单"
}

main() {
  local cmd="${1:-}"
  if [[ -z "$cmd" ]]; then
    # 无终端（如自动化环境）时保持旧行为：直接安装
    if [[ $HAS_TTY == 1 ]]; then cmd="menu"; else cmd="install"; fi
  fi

  case "$cmd" in
    menu|check|status|info|port|ports|lines|start|restart) upgrade_extra_ips ;;
  esac

  case "$cmd" in
    menu)            menu ;;
    install)         shift $(( $# > 0 ? 1 : 0 )); parse_install_args "$@"; do_install ;;
    check|status)    check_status; exit $(( CHECK_FAIL > 0 ? 1 : 0 )) ;;
    info)            show_info ;;
    port|ports)      change_ports "${2:-}" "${3:-}" ;;
    lines)           setup_lines "${2:-}" ;;
    addip)           shift; add_ips "$@" ;;
    start|stop|restart) service_ctl "$cmd" ;;
    log|logs)        show_log ;;
    uninstall)       uninstall ;;
    -h|--help|help)  usage ;;
    -*)              parse_install_args "$@"; do_install ;;   # 直接传参数，如 -u a -p b
    *)               usage; exit 1 ;;
  esac
}

main "$@"
