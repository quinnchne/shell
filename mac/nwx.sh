#!/bin/zsh
# nwx - 网络工具统一入口
#   route  静态路由管理
#   ss     Shadowsocks(rust) 客户端
#   sys-proxy    系统代理: socks / http / https
#   term-proxy   终端环境变量代理（需要 shell 集成，见 `nwx help term-proxy`）
# 运行 `nwx help` 查看用法

VERSION="3.1.1"
set -u

ORIG_ARGS=("$@")
SELF="${(%):-%x}"
[[ $SELF == */* ]] || SELF="$(command -v "$SELF" 2>/dev/null || echo "./$SELF")"

# ======================== 默认配置 ========================
# 直接修改下面的默认值即可（不再读取任何配置文件）；网卡可在命令中用 -i 临时指定

# --- route ---
DEFAULT_INET_GW="172.20.10.1"     # route default 不带 -g 时使用的网关

# --- ss ---
SS_BIN="/Users/sharp/nm/sdk/ss/ssrust/bin/sslocal"
SS_CFG="/Users/sharp/nm/sdk/ss/ssrust/cfg.json"
SS_PID_FILE="/Users/sharp/Documents/caches/ss/ssrust/ss_rust_client.pid"
SS_LOG_FILE="/Users/sharp/Documents/caches/ss/ssrust/ss_rust_client.log"  # ss 日志文件路径
AUTO_START_SS=1                   # 开启 sys/term 代理时，ss 客户端没运行就自动启动 (1/0)
SS_STRICT=1                       # 自动启动失败时中止设置代理；改为 0 则仅警告

# --- sys / term ---
# 网络服务名称（即"网卡"）可在命令中用 -i 指定，可选值见 `nwx iface`，例如: "Wi-Fi"、"iPhone USB"
# 不指定 -i 时的默认网卡是动态的：取 `nwx iface` 列表中排第一的网卡（见 default_iface 函数）
SOCKS_PROXY_HOST="127.0.0.1"; SOCKS_PROXY_PORT="1086"
HTTP_PROXY_HOST="127.0.0.1";  HTTP_PROXY_PORT="1088"
HTTPS_PROXY_HOST="127.0.0.1"; HTTPS_PROXY_PORT="1088"
# 仅在用户未设置 no_proxy / NO_PROXY 时补充。部分客户端不支持 CIDR。
TERM_NO_PROXY="localhost,127.0.0.1,::1,.local,169.254.0.0/16,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fe80::/10,fc00::/7"
# 系统代理的绕过域名
BYPASS_DOMAINS=(
  "localhost" "127.0.0.1" "::1" "*.local" "169.254.*"
  "10.*" "172.16.*" "172.17.*" "172.18.*" "172.19.*"
  "172.20.*" "172.21.*" "172.22.*" "172.23.*" "172.24.*"
  "172.25.*" "172.26.*" "172.27.*" "172.28.*" "172.29.*"
  "172.30.*" "172.31.*" "192.168.*" "fe80::%*"
)

INSTALL_PATH="$HOME/.local/bin/nwx"   # install 在此创建指向本脚本的软链接
# =========================================================

SS_PROC_NAME="$(basename "$SS_BIN")"

# 加载用户配置文件（如果存在），覆盖上面的默认值
# 配置文件格式为 KEY=VALUE，每行一个，支持注释 # 开头
NWX_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/nwx"
NWX_CONFIG_FILE="$NWX_CONFIG_DIR/config"
if [ -r "$NWX_CONFIG_FILE" ]; then
  # 安全加载配置：只允许已知的配置变量被覆盖
  _config_key="" _config_value=""
  while IFS='=' read -r _config_key _config_value || [ -n "$_config_key" ]; do
    # 去掉注释和前后空白
    _config_key=${_config_key%%#*}
    _config_key=${_config_key##[[:space:]]}
    _config_key=${_config_key%%[[:space:]]}
    [ -z "$_config_key" ] && continue
    _config_value=${_config_value%%#*}
    _config_value=${_config_value##[[:space:]]}
    _config_value=${_config_value%%[[:space:]]}
    # 去掉可能的引号
    _config_value=${_config_value#\'}
    _config_value=${_config_value%\'}
    _config_value=${_config_value#\"}
    _config_value=${_config_value%\"}
    case $_config_key in
      DEFAULT_INET_GW|SS_BIN|SS_CFG|SS_PID_FILE|SS_LOG_FILE|AUTO_START_SS|SS_STRICT|\
      SOCKS_PROXY_HOST|SOCKS_PROXY_PORT|HTTP_PROXY_HOST|HTTP_PROXY_PORT|\
      HTTPS_PROXY_HOST|HTTPS_PROXY_PORT|TERM_NO_PROXY|INSTALL_PATH)
        eval "$_config_key=\$_config_value"
        ;;
      BYPASS_DOMAINS)
        # 支持数组配置，逗号分隔
        BYPASS_DOMAINS=( ${(s:,:)_config_value} )
        ;;
      *)
        msg "警告: 忽略未知配置项: $_config_key"
        ;;
    esac
  done <"$NWX_CONFIG_FILE"
  unset _config_key _config_value
fi

# ======================== 通用函数 ========================
# 彩色输出支持
if [ -t 2 ]; then
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_RESET=$'\033[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_RESET=""
fi
ok() { echo "${C_GREEN}$*${C_RESET}" >&2; }
warn() { echo "${C_YELLOW}警告: $*${C_RESET}" >&2; }
die() { echo "${C_RED}错误: $*${C_RESET}" >&2; exit 1; }
msg() { echo "$@" >&2; }

need_root() {
  [ "$(id -u)" -eq 0 ] && return 0
  # 保留 HOME 环境变量，避免 sudo 重置后指向 /var/root
  # ss 命令永远不会走到这里（ss 不需要 root），所以不会出现 root 拥有 PID 文件的问题
  exec sudo -H -- "$SELF" "${ORIG_ARGS[@]}" || die "提权失败：sudo 不可用或被拒绝，请检查 sudo 配置"
}

valid_ip() {
  local ip=${1:-} IFS=.
  [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  local -a o
  o=( ${(s:.:)ip} )
  local x
  for x in "${o[@]}"; do
    # 部分系统工具可能将前导零解释为八进制。
    [[ $x == 0 || $x != 0* ]] || return 1
    [ "$x" -le 255 ] || return 1
  done
}

valid_cidr() {
  local ip=${1%/*} mask=32
  valid_ip "$ip" || return 1
  [[ $1 == */* ]] && mask=${1#*/}
  [[ $mask =~ ^(0|[1-9][0-9]?)$ ]] && (( mask <= 32 )) || return 1
  return 0
}

normalize_net() {
  local ip=${1%/*} mask=32
  [[ $1 == */* ]] && mask=${1#*/}
  local -a o=( ${(s:.:)ip} )
  local addr=$(( (o[1]<<24) | (o[2]<<16) | (o[3]<<8) | o[4] ))
  local network=$(( addr & (0xffffffff ^ ((1 << (32-mask)) - 1)) ))
  printf '%d.%d.%d.%d/%d\n' $(( (network >> 24) & 255 )) $(( (network >> 16) & 255 )) \
    $(( (network >> 8) & 255 )) $(( network & 255 )) "$mask"
}

valid_host() {
  local host=$1 part
  if [[ $host != *:* ]]; then
    if [[ $host =~ ^[0-9.]+$ ]]; then valid_ip "$host"; return; fi
    [[ $host =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*([.][A-Za-z0-9_][A-Za-z0-9_-]*)*$ ]] || return 1
    (( ${#host} <= 253 )) || return 1
    local -a labels=( ${(s:.:)host} )
    for part in "${labels[@]}"; do
      (( ${#part} <= 63 )) && [[ $part != *- && $part != -* ]] || return 1
    done
    return 0
  fi
  if [[ $host == *.* ]]; then
    local ipv4=${host##*:}
    valid_ip "$ipv4" || return 1
    local -a v4=( ${(s:.:)ipv4} )
    local hi=$(( v4[1] * 256 + v4[2] )) lo=$(( v4[3] * 256 + v4[4] ))
    printf -v host '%s:%x:%x' "${host%:*}" "$hi" "$lo"
  fi
  [[ $host != *:::* && $host != *::*::* && $host != :[^:]* && $host != *[^:]: ]] || return 1
  local -a parts=( ${(s.:.)host} )
  for part in "${parts[@]}"; do [[ $part =~ ^[a-fA-F0-9]{1,4}$ ]] || return 1; done
  if [[ $host == *::* ]]; then (( $#parts < 8 )); else (( $#parts == 8 )); fi
}
valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]; }

url_host() {
  [[ $1 == *:* && $1 != \[*\] ]] && printf '[%s]' "$1" || printf '%s' "$1"
}

# 判断代理地址是否指向本机。先验证 IPv4，避免 127.* 误匹配域名。
is_local_proxy_host() {
  local host=${1:l}
  [[ $host == localhost ]] && return 0
  # 匹配所有 IPv6 环回地址写法
  if [[ $host == *:* ]]; then
    # 处理 IPv4 映射地址的点分十进制结尾（如 ::ffff:127.0.0.1）
    if [[ $host == *.* ]]; then
      local ipv4=${host##*:}
      valid_ip "$ipv4" || return 1
      local -a v4=( ${(s:.:)ipv4} )
      local hi=$(( v4[1] * 256 + v4[2] )) lo=$(( v4[3] * 256 + v4[4] ))
      printf -v host '%s:%x:%x' "${host%:*}" "$hi" "$lo"
    fi
    # 简单匹配环回：所有格式的 ::1 和 IPv4 映射环回
    # ::1 变体：::1、0:0:0:0:0:0:0:1、0::1、::0:1 等
    # 先把 :: 替换为 :0: 重复，确保总共有 8 段
    local tmp="$host"
    if [[ $tmp == *::* ]]; then
      local before="${tmp%%::*}" after="${tmp##*::}"
      local -a before_parts after_parts
      # 处理空字符串分割问题
      if [ -n "$before" ]; then before_parts=( ${(s.:.)before} ); else before_parts=(); fi
      if [ -n "$after" ]; then after_parts=( ${(s.:.)after} ); else after_parts=(); fi
      local fill=$((8 - ${#before_parts[@]} - ${#after_parts[@]}))
      tmp="$before"
      local i
      for ((i=0; i<fill; i++)); do tmp+=":0"; done
      if [ -n "$after" ]; then tmp+=":$after"; fi
    fi
    local -a parts=( ${(s.:.)tmp} )
    # 必须 8 段
    (( ${#parts[@]} == 8 )) || return 1
    # 先检查是不是纯环回地址 ::1：前 7 段全是 0，第 8 段是 1
    local p all_zero=1
    i=1
    for ((; i<=7; i++)); do
      p="${parts[i]}"
      # 允许前导零省略，允许全零
      if [[ ! $p =~ ^0*$ ]]; then all_zero=0; break; fi
    done
    if (( all_zero == 1 )); then
      # 第 8 段必须是 1
      [[ ${parts[8]} =~ ^0*1$ ]] && return 0
    fi
    # 再检查 IPv4 映射环回 ::ffff:127.x.x.x：前 5 段全零，第6段 ffff，最后两段合起来是 127.x.x.x
    all_zero=1
    i=1
    for ((; i<=5; i++)); do
      p="${parts[i]}"
      [[ $p =~ ^0*$ ]] || { all_zero=0; break; }
    done
    (( all_zero == 1 )) || return 1
    p="${parts[6]}"
    [[ $p =~ ^0*[fF][fF][fF][fF]$ ]] || return 1
    # 最后两段是 IPv4 地址，每段转成十进制后合并
    local hi=$(( 0x${parts[7]} )) lo=$(( 0x${parts[8]} ))
    local mapped_v4="$(( (hi >> 8) & 255 )).$(( hi & 255 )).$(( (lo >> 8) & 255 )).$(( lo & 255 ))"
    valid_ip "$mapped_v4" || return 1
    [[ $mapped_v4 == 127.* ]] && return 0
    return 1
  fi
  valid_ip "$host" || return 1
  [[ $host == 127.* ]]
}

# macOS route 写入失败也可能返回 0。先检查诊断，再核对实际路由表。
route_output_failed() {
  local out=$1
  [[ $out == *"writing to routing socket"* ||
     $out == *": File exists"* ||
     $out == *": not in table"* ||
     $out == *": Network is unreachable"* ||
     $out == *": No such"* ||
     $out == *": Permission denied"* ||
     $out == *": bad address:"* ||
     $out == *": invalid"* ]]
}

route_run() {
  local out
  out=$(LC_ALL=C route -n "$@" 2>&1)
  local rc=$?
  if [ "$rc" -ne 0 ] || route_output_failed "$out"; then
    printf '%s' "$out"
    return 1
  fi
  printf '%s' "$out"
  return 0
}

# route get 可能命中较宽或较窄的前缀。按 netstat 的缩写格式还原网段，
# 并用 I 标记区分全局路由和限定接口的路由。删除时要求该条目确实消失。
route_verify() {
  local net=$1 gw=$2 dev=$3 table
  table=$(LC_ALL=C netstat -rnW -f inet) || return 1
  awk -v net="$net" -v gw="$gw" -v dev="$dev" '
    $1=="Destination" && $2=="Gateway" && $3=="Flags" && $4=="Netif" { header=1; next }
    !header || NF<4 { next }
    (dev=="" && $3~/I/) || (dev!="" && ($3!~/I/ || $4!=dev)) { next }
    {
      dest="0.0.0.0/0"
      if ($1!="default") {
        n=split($1,p,"/"); len=split(p[1],a,"[.]")
        for (i=len+1; i<=4; i++) a[i]=0
        if (n==2) bits=p[2]
        else if ($3~/H/) bits=32
        else {
          # 非主机路由：netstat 在 macOS 上对非自然掩码网段都会显示 /mask 后缀
          # 如果没有后缀且 len<4，说明是有类网络，按有类规则推断
          if (len==4) bits=32
          else if (len==1) bits=(a[1]<128 ? 8 : (a[1]<192 ? 16 : 24))
          else bits=len*8
        }
        dest=sprintf("%d.%d.%d.%d/%d",a[1],a[2],a[3],a[4],bits)
      }
      if (dest==net && (dev=="" || $4==dev)) {
        found=1
        if ($2==gw) matches=1
      }
    }
    END { exit !(header && (gw=="" ? !found : matches)) }
  ' <<<"$table"
}

# ======================== route：静态路由 ========================
# 缓存网络服务顺序查询结果，避免重复调用 networksetup
typeset -g NWX_SERVICE_ORDER_CACHE=""
nwx_get_service_order() {
  if [ -z "$NWX_SERVICE_ORDER_CACHE" ]; then
    NWX_SERVICE_ORDER_CACHE=$(networksetup -listnetworkserviceorder 2>/dev/null) || return 1
  fi
  printf '%s\n' "$NWX_SERVICE_ORDER_CACHE"
}

# 同时返回服务名和设备名，一次查询完成两个转换
iface_resolve() {
  local name=$1 output service dev
  if ifconfig "$name" >/dev/null 2>&1; then
    # 已经是设备名，查找对应的服务名
    output=$(nwx_get_service_order) || return 1
    service=$(printf '%s\n' "$output" | awk -v dev="$name" '
      /^\([0-9]+\) / {
        svc=$0
        sub(/^\([0-9]+\) /, "", svc)
        sub(/^\*/, "", svc)
        next
      }
      /^\(Hardware Port: / {
        d=$0
        sub(/^.*Device: /, "", d)
        sub(/\).*$/, "", d)
        if (d == dev) { print svc; exit }
      }')
    echo "$name"
    echo "$service"
    return 0
  fi
  output=$(nwx_get_service_order) || return 1
  # 先按服务名匹配，同时拿到设备名
  service=$(printf '%s\n' "$output" | awk -v wanted="$name" '
    /^\([0-9]+\) / {
      svc=$0
      sub(/^\([0-9]+\) /, "", svc)
      sub(/^\*/, "", svc)
      if (svc == wanted) { found_svc=1; next }
      next
    }
    found_svc && /^\(Hardware Port: / {
      d=$0
      sub(/^.*Device: /, "", d)
      sub(/\).*$/, "", d)
      print svc
      print d
      exit
    }')
  if [ -n "$service" ]; then
    echo "${service#*$'\n'}"
    echo "${service%%$'\n'*}"
    return 0
  fi
  # 再按硬件端口名匹配（listallhardwareports）
  dev=$(networksetup -listallhardwareports 2>/dev/null | awk -v rp="$name" '
    $0 == "Hardware Port: " rp { found=1; next }
    found && /^Device: / { print $2; exit }
    /^Hardware Port: / { found=0 }
  ')
  if [ -n "$dev" ]; then
    # 反向查找服务名
    service=$(printf '%s\n' "$output" | awk -v dev="$dev" '
      /^\([0-9]+\) / {
        svc=$0
        sub(/^\([0-9]+\) /, "", svc)
        sub(/^\*/, "", svc)
        next
      }
      /^\(Hardware Port: / {
        d=$0
        sub(/^.*Device: /, "", d)
        sub(/\).*$/, "", d)
        if (d == dev) { print svc; exit }
      }')
    echo "$dev"
    echo "$service"
    return 0
  fi
  return 1
}

# 把网卡标识解析成 ifconfig 的设备名（如 en0），供 route -ifscope 使用：
# route -ifscope 认的是设备名，不是 networksetup 的网络服务名，这里做一层转换，
# 允许直接传设备名，或传 networksetup 的网络服务名（如 "iPhone USB"）
iface_device() {
  local name=$1 resolved dev svc
  resolved=$(iface_resolve "$name") || die "找不到网卡 \"$name\" 对应的系统设备名；用 nwx iface 查看网络服务名，或用 ifconfig 查看的设备名（如 en0）"
  dev=${resolved%%$'\n'*}
  echo "$dev"
}

# 把网卡标识解析成 networksetup 网络服务名
iface_service_name() {
  local name=$1 resolved dev svc
  # 先尝试直接匹配服务名
  resolved=$(nwx_get_service_order 2>/dev/null) || return 1
  svc=$(printf '%s\n' "$resolved" | awk -v wanted="$name" '
    /^\([0-9]+\) / {
      service=$0
      sub(/^\([0-9]+\) /, "", service)
      sub(/^\*/, "", service)
      if (service == wanted) { print service; exit }
      next
    }
    /^\(Hardware Port: / {
      device=$0
      sub(/^.*Device: /, "", device)
      sub(/\).*$/, "", device)
      if (device == wanted) { print service; exit }
    }')
  if [ -n "$svc" ]; then echo "$svc"; return 0; fi
  # 如果是设备名，查找对应的服务名
  if ifconfig "$name" >/dev/null 2>&1; then
    svc=$(printf '%s\n' "$resolved" | awk -v dev="$name" '
      /^\([0-9]+\) / {
        service=$0
        sub(/^\([0-9]+\) /, "", service)
        sub(/^\*/, "", service)
        next
      }
      /^\(Hardware Port: / {
        d=$0
        sub(/^.*Device: /, "", d)
        sub(/\).*$/, "", d)
        if (d == dev) { print service; exit }
      }')
    [ -n "$svc" ] && echo "$svc"
    return 0
  fi
  return 1
}

do_route_add() {
  local net gw dev=${3:-} out action=添加
  valid_cidr "$1" || { echo "网段格式不正确: $1" >&2; return 1; }
  net=$(normalize_net "$1"); gw=$2
  # 保持参数数组非空，兼容 set -u 下的数组展开。
  local -a args=(-net "$net" "$gw")
  [ -n "$dev" ] && args+=(-ifscope "$dev")

  if ! out=$(route_run add "${args[@]}"); then
    [[ $out == *"File exists"* ]] || { msg "添加失败: $net -> $gw ($out)"; return 1; }
    action=更新
    out=$(route_run change "${args[@]}") || { msg "更新失败: $net -> $gw ($out)"; return 1; }
  fi
  if ! route_verify "$net" "$gw" "$dev"; then
    msg "路由核验失败: $net -> $gw${dev:+ (限定网卡 $dev)} ($out)"
    return 1
  fi
  ok "已${action}: $net -> $gw${dev:+ (限定网卡 $dev)}"
}

do_route_del() {
  local net dev=${2:-} out
  valid_cidr "$1" || { echo "网段格式不正确: $1" >&2; return 1; }
  net=$(normalize_net "$1")
  local -a args=(-net "$net")
  [ -n "$dev" ] && args+=(-ifscope "$dev")
  if out=$(route_run delete "${args[@]}"); then
    if ! route_verify "$net" "" "$dev"; then
      msg "无法确认已删除: $net${dev:+ (限定网卡 $dev)} ($out)"
      return 1
    fi
    ok "已删除: $net${dev:+ (限定网卡 $dev)}"
  else
    echo "删除失败: $net ($out)" >&2; return 1
  fi
}

env_value() {
  local name=$1
  print -r -- "${(P)name:-}"
}

route_cmd_add() {
  local gw="" iface="" dev="" rc=0 n
  local -a nets=()
  while [ $# -gt 0 ]; do
    case $1 in
      -g|--gateway) [ $# -ge 2 ] || die "$1 需要指定网关"; gw=$2; shift 2 ;;
      -i|--iface)   [ $# -ge 2 ] || die "$1 需要指定网卡"; iface=$2; shift 2 ;;
      -h|--help)    help_route; exit 0 ;;
      -*)           die "未知选项: $1" ;;
      *)            nets+=("$1"); shift ;;
    esac
  done
  [ "${#nets[@]}" -gt 0 ] || { help_route >&2; exit 1; }
  [ -n "$gw" ] || die "必须用 -g 指定网关，例如: nwx route add ${nets[1]} -g <网关>"
  valid_ip "$gw" || die "网关格式不正确: $gw"
  for n in "${nets[@]}"; do valid_cidr "$n" || die "网段格式不正确: $n"; done
  if [ -n "$iface" ]; then
    dev=$(iface_device "$iface") || exit 1
  fi

  need_root
  for n in "${nets[@]}"; do do_route_add "$n" "$gw" "$dev" || rc=1; done
  return $rc
}

route_cmd_delete() {
  local rc=0 n iface="" dev=""
  local -a nets=()
  while [ $# -gt 0 ]; do
    case $1 in
      -i|--iface) [ $# -ge 2 ] || die "$1 需要指定网卡"; iface=$2; shift 2 ;;
      -h|--help)  help_route; exit 0 ;;
      -*)         die "未知选项: $1" ;;
      *)          nets+=("$1"); shift ;;
    esac
  done
  [ "${#nets[@]}" -ge 1 ] || { help_route >&2; exit 1; }
  for n in "${nets[@]}"; do valid_cidr "$n" || die "网段格式不正确: $n"; done
  if [ -n "$iface" ]; then
    dev=$(iface_device "$iface") || exit 1
  fi
  need_root
  for n in "${nets[@]}"; do do_route_del "$n" "$dev" || rc=1; done
  return $rc
}

route_cmd_list() {
  local output
  [ $# -le 1 ] || die "用法: nwx route list [关键字]"
  output=$(netstat -rn -f inet) || { msg "无法读取 IPv4 路由表"; return 1; }
  if [ $# -eq 0 ]; then
    print -r -- "$output"
    return
  fi
  # 按字面量匹配，避免关键字以 - 开头或含正则元字符时被误解析
  printf '%s\n' "$output" | awk -v kw="$1" '/^Destination/ || index($0, kw)'
}

route_cmd_check() {
  local output
  [ $# -eq 1 ] || die "用法: nwx route check <IP>"
  valid_ip "$1" || die "请提供合法 IP，例如: nwx route check 10.104.1.1"
  output=$(route -n get "$1") || return $?
  printf '%s\n' "$output" | grep -E "route to|gateway|interface"
}

route_cmd_default() {
  local gw="$DEFAULT_INET_GW" iface="" dev="" out
  while [ $# -gt 0 ]; do
    case $1 in
      -g|--gateway) [ $# -ge 2 ] || die "$1 需要指定网关"; gw=$2; shift 2 ;;
      -i|--iface)   [ $# -ge 2 ] || die "$1 需要指定网卡"; iface=$2; shift 2 ;;
      -h|--help)    help_route; exit 0 ;;
      -*)           die "未知选项: $1" ;;
      *)            die "未知参数: $1（网关需用 -g 指定，例如: nwx route default -g $DEFAULT_INET_GW）" ;;
    esac
  done
  valid_ip "$gw" || die "网关格式不正确: $gw"
  if [ -n "$iface" ]; then
    dev=$(iface_device "$iface") || exit 1
  fi
  need_root
  local -a args=(default "$gw")
  [ -n "$dev" ] && args+=(-ifscope "$dev")
  if ! out=$(route_run change "${args[@]}"); then
    [[ $out == *"not in table"* ]] || { msg "设置默认路由失败: $out"; return 1; }
    out=$(route_run add "${args[@]}") || { msg "新增默认路由失败: $out"; return 1; }
  fi
  route_verify 0.0.0.0/0 "$gw" "$dev" || { msg "默认路由核验失败: $gw${dev:+ (限定网卡 $dev)} ($out)"; return 1; }
  ok "已设置 default -> $gw${dev:+ (限定网卡 $dev)}"
}

route_cmd_apply() {
  local f="" rc=0 net gw ln=0 bad=0 reason extra canonical
  local -a nets=() gateways=()
  while [ $# -gt 0 ]; do
    case $1 in
      -f|--file) [ $# -ge 2 ] || die "$1 需要指定文件"; f=$2; shift 2 ;;
      -h|--help) help_route; exit 0 ;;
      *)         die "未知参数: $1" ;;
    esac
  done
  [ -n "$f" ] || die "请用 -f 指定路由文件（每行一条: <网段> <网关>）"
  [ -f "$f" ] && [ -r "$f" ] || die "路由文件不存在、不是普通文件或不可读: ${f}"

  # 每次执行只解析一次；sudo 重新执行时同样校验实际要应用的数据。
  while IFS=$' \t\r' read -r net gw extra || [ -n "${net:-}" ]; do
    ln=$((ln+1))
    [ -z "${net:-}" ] && continue
    [[ $net == \#* ]] && continue
    reason=""
    if [ -z "${gw:-}" ] || [[ $gw == \#* ]]; then
      reason="缺少网关: ${net}"
    elif [[ -n $extra && $extra != \#* ]]; then
      reason="存在多余字段: $extra"
    elif ! valid_ip "$gw"; then
      reason="网关格式不正确: ${gw}"
    elif ! valid_cidr "$net"; then
      reason="网段格式不正确: ${net}"
    else
      canonical=$(normalize_net "$net")
    fi
    if [ -n "$reason" ]; then
      echo "第 ${ln} 行${reason}" >&2
      bad=$((bad+1))
    else
      nets+=("$canonical")
      gateways+=("$gw")
    fi
  done <"$f" || die "无法读取路由文件: $f"
  [ "$bad" -eq 0 ] || die "路由文件 ${f} 有 ${bad} 行格式不正确，未做任何修改（每行格式: <网段> <网关>）"
  [ "${#nets[@]}" -gt 0 ] || die "路由文件 ${f} 没有可应用的路由"

  need_root
  local i
  for (( i=1; i <= ${#nets[@]}; i++ )); do
    do_route_add "${nets[i]}" "${gateways[i]}" || rc=1
  done
  return $rc
}

cmd_route() {
  local sub=${1:-help}; [ $# -gt 0 ] && shift
  case $sub in
    add)           route_cmd_add "$@" ;;
    delete|del|rm) route_cmd_delete "$@" ;;
    list|ls)       route_cmd_list "$@" ;;
    check|get)     route_cmd_check "$@" ;;
    default)       route_cmd_default "$@" ;;
    apply)         route_cmd_apply "$@" ;;
    help|-h|--help)
      [ $# -eq 0 ] || die "用法: nwx route help"
      help_route
      ;;
    *) echo "未知子命令: route $sub" >&2; help_route >&2; exit 1 ;;
  esac
}

# ======================== ss：Shadowsocks(rust) 客户端 ========================
# 只认当前用户、进程名匹配且启动参数包含正确配置和 PID 文件的实例；状态查询不改动 PID 文件。
ss_owned() {
  local pid=$1 info owner name args
  [[ $pid =~ ^[1-9][0-9]{0,8}$ && $pid != 1 ]] || return 1
  info=$(ps -ww -p "$pid" -o uid=,ucomm=,command= 2>/dev/null) || return 1
  read -r owner name args <<<"$info"
  [[ $owner == "$EUID" && $name == "$SS_PROC_NAME" ]] || return 1
  # 检查必须包含正确的配置文件和 PID 文件参数，不要求位置完全一致，忽略其他参数（如 --log）
  [[ $args == *" -c $SS_CFG"* || $args == *" -c$SS_CFG"* || $args == "$SS_BIN -c"* ]] || return 1
  [[ $args == *" --daemonize-pid $SS_PID_FILE"* ]]
}

ss_pid() {
  local pid
  [[ -f $SS_PID_FILE && ! -L $SS_PID_FILE ]] || return 1
  pid=$(<"$SS_PID_FILE") || return 1
  ss_owned "$pid" || return 1
  print -r -- "$pid"
}

# 一次加锁覆盖 restart 的两个步骤。子 shell 退出自动释放锁，不删除锁文件。
ss_locked() (
  local lock="${SS_PID_FILE}.lock" fd
  ( umask 077; mkdir -p "$(dirname "$SS_PID_FILE")" ) || die "无法创建 PID 目录"
  zmodload zsh/system || die "无法加载 zsh/system"
  ( umask 077; : >>"$lock" ) || die "无法打开锁文件: $lock"
  zsystem flock -t 10 -f fd "$lock" || die "无法获取 ss 操作锁，请稍后重试"
  [[ ! -L $SS_PID_FILE ]] || die "PID 文件不能是符号链接"
  "ss_cmd_$1"
)

# PID 文件丢失时，只重新关联完全匹配的实例。同名的其他客户端保持原样。
# 传入 readonly 时仅查询不回写 PID 文件（供 status 使用）。
ss_find() {
  local mode=${1:-} pid candidate candidates rc
  if pid=$(ss_pid); then print -r -- "$pid"; return 0; fi
  candidates=$(pgrep -x "$SS_PROC_NAME")
  rc=$?
  (( rc < 2 )) || return 2
  pid=""
  for candidate in ${(f)candidates}; do
    if ss_owned "$candidate"; then
      [[ -z $pid ]] || { msg "发现多个匹配实例，无法确定归属"; return 2; }
      pid=$candidate
    elif [[ $mode != readonly ]]; then
      msg "跳过其他 $SS_PROC_NAME 实例 [$candidate]"
    fi
  done
  [[ -n $pid ]] || return 1
  if [[ $mode != readonly ]]; then
    ( umask 077; print -r -- "$pid" >"$SS_PID_FILE" ) || return 2
  fi
  print -r -- "$pid"
}

# 从 sslocal 配置读出每个本地监听的代理类型，每行输出 "<地址>:<端口> <类型>"
# 支持 locals 数组和旧版顶层 local_address/local_port 两种写法；未写 protocol 时按 sslocal 默认值 socks
# 依赖 macOS 12+ 的 plutil -extract ... raw；读不出来时不输出（端口照常显示，只是不带类型）
# 注意：plutil 仅支持标准 JSON，JSON 注释会导致解析失败，不影响代理功能，仅无法显示端口类型
ss_local_protos() {
  local n i proto addr port
  [ -r "$SS_CFG" ] || return 0
  command -v plutil >/dev/null 2>&1 || return 0
  if n=$(plutil -extract locals raw -o - "$SS_CFG" 2>/dev/null); then
    case $n in ''|*[!0-9]*) return 0 ;; esac
    i=0
    while [ "$i" -lt "$n" ]; do
      port=$(plutil -extract "locals.$i.local_port" raw -o - "$SS_CFG" 2>/dev/null) || { i=$((i+1)); continue; }
      proto=$(plutil -extract "locals.$i.protocol" raw -o - "$SS_CFG" 2>/dev/null) || proto=socks
      addr=$(plutil -extract "locals.$i.local_address" raw -o - "$SS_CFG" 2>/dev/null) || addr=""
      echo "$addr:$port $proto"
      i=$((i+1))
    done
  elif port=$(plutil -extract local_port raw -o - "$SS_CFG" 2>/dev/null); then
    proto=$(plutil -extract protocol raw -o - "$SS_CFG" 2>/dev/null) || proto=socks
    addr=$(plutil -extract local_address raw -o - "$SS_CFG" 2>/dev/null) || addr=""
    echo "$addr:$port $proto"
  fi
  return 0
}

# 列出 sslocal 正在监听的 TCP 地址并标注代理类型，如 "127.0.0.1:1086 (socks), 127.0.0.1:1088 (http)"
# 先按 "地址:端口" 精确匹配配置；匹配不上（如配置写 0.0.0.0、lsof 显示 *）再只按端口匹配
ss_ports() {
  local map
  map=$(ss_local_protos | tr '\n' ';')
  lsof -nP -a -p "$1" -iTCP -sTCP:LISTEN 2>/dev/null \
    | awk -v map="$map" '
        BEGIN {
          n = split(map, rows, ";")
          for (i = 1; i <= n; i++) {
            if (split(rows[i], f, " ") < 2) continue
            full[f[1]] = f[2]; p = f[1]; sub(/.*:/, "", p); byport[p] = f[2]
          }
        }
        NR > 1 {
          a = $9; p = a; sub(/.*:/, "", p)
          t = (a in full) ? full[a] : ((p in byport) ? byport[p] : "")
          print (t == "" ? a : a " (" t ")")
        }' \
    | sort -u | awk '{ printf "%s%s", (NR > 1 ? ", " : ""), $0 } END { if (NR) print "" }'
}

# 先 TERM，等待最多 3 秒，仍未退出再 KILL。全部退出返回 0，否则返回 1。
kill_gracefully() {
  local pid=$1 sig i ticks=30
  for sig in TERM KILL; do
    # 查询后进程可能恰好自行退出；只有 PID 仍存在时才视为失败。
    if ! ss_owned "$pid"; then
      kill -0 "$pid" 2>/dev/null || return 0
      return 1
    fi
    if ! kill -"$sig" "$pid" 2>/dev/null; then
      kill -0 "$pid" 2>/dev/null || return 0
      return 1
    fi
    for (( i=0; i<ticks; i++ )); do
      kill -0 "$pid" 2>/dev/null || return 0
      sleep 0.1
    done
    ticks=10
  done
  return 1
}

ss_cmd_status() {
  local pid ports rc
  if pid=$(ss_find readonly); then
    ports=$(ss_ports "$pid")
    ok "rust ss client 运行中 [$pid] ✅"
    [ -n "$ports" ] && echo "  监听: $ports"
    return 0
  else
    rc=$?
    if (( rc == 1 )); then
      echo "rust ss client 未启动 ❌"
      return 1
    fi
    msg "无法确定当前 ss 实例"
    return 2
  fi
}

ss_cmd_start() {
  local pid i ports have_lsof=1
  [ -x "$SS_BIN" ] || die "找不到可执行文件: $SS_BIN"
  [ -r "$SS_CFG" ] || die "找不到配置文件: $SS_CFG"
  mkdir -p "$(dirname "$SS_PID_FILE")" || die "无法创建 PID 目录"
  command -v lsof >/dev/null 2>&1 || have_lsof=0

  if pid=$(ss_find); then
    ok "rust ss client 已在运行 [$pid] ✅"
    return 0
  elif (( $? != 1 )); then
    die "无法确定当前 ss 实例"
  fi

  rm -f "$SS_PID_FILE" || die "无法移除失效的 PID 文件"
  mkdir -p "$(dirname "$SS_LOG_FILE")" 2>/dev/null || true
  local ss_err
  # daemonize 模式下 sslocal 会自动将日志输出到 log 配置，这里额外将启动错误重定向
  ss_err=$("$SS_BIN" -c "$SS_CFG" --daemonize-pid "$SS_PID_FILE" --log "$SS_LOG_FILE" 2>&1) || die "$SS_PROC_NAME 启动失败: $ss_err"

  # 守护进程写 pid 文件有延迟，最多等 3 秒
  pid=""; i=0
  while [ $i -lt 30 ]; do
    if pid=$(ss_pid); then
      if (( have_lsof )); then
        lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN >/dev/null 2>&1 && break
      else
        # lsof 不可用，只检查进程是否存在
        kill -0 "$pid" 2>/dev/null && break
      fi
    fi
    pid=""; sleep 0.1; i=$((i+1))
  done
  if [ -z "$pid" ]; then
    if (( have_lsof )); then
      die "启动后未检测到本实例的 TCP 监听，请检查配置: $SS_CFG"
    else
      # 没有 lsof 时放宽检测，只要 PID 文件存在即可
      pid=$(<"$SS_PID_FILE" 2>/dev/null) || die "启动后未找到 PID 文件，请检查配置: $SS_CFG"
      ss_owned "$pid" || die "启动后进程不匹配，请检查配置: $SS_CFG"
    fi
  fi

  ok "rust ss client 启动成功 [$pid] ✅"
  if (( have_lsof )); then
    ports=$(ss_ports "$pid")
    [ -n "$ports" ] && echo "  监听: $ports"
  fi
  return 0
}

ss_cmd_stop() {
  local pid
  if pid=$(ss_find); then
    :
  elif (( $? == 1 )); then
    echo "rust ss client 未启动 ❌"
    return 0
  else
    msg "无法确定当前 ss 实例"; return 1
  fi
  if ! kill_gracefully "$pid"; then
    echo "${C_RED}rust ss client 未能停止 [$pid] ❌${C_RESET}" >&2
    return 1
  fi
  rm -f "$SS_PID_FILE" || return 1
  ok "rust ss client 已停止 [$pid] ✅"
}

ss_cmd_restart() { ss_cmd_stop || return $?; ss_cmd_start; }

ss_cmd_logs() {
  local lines=${1:-50}
  [[ $lines =~ ^[1-9][0-9]*$ ]] || die "行数必须是正整数"
  if [ ! -f "$SS_LOG_FILE" ]; then
    echo "日志文件不存在: $SS_LOG_FILE"
    return 1
  fi
  echo "=== 最近 $lines 行 ss 日志 ($SS_LOG_FILE) ==="
  tail -n "$lines" "$SS_LOG_FILE"
}

# 只为本地代理自动启动，显式指定远端主机时跳过。
ensure_ss_running() {
  [[ $AUTO_START_SS == 1 ]] || return 0
  local k host
  for k in ${(z)$(kinds_of "$P_KIND")}; do
    host=${P_HOST:-$(kind_host "$k")}
    is_local_proxy_host "$host" || continue
    if ss_locked start >&2; then return 0; fi
    [[ $SS_STRICT == 0 ]] || { msg "ss 启动失败，未设置代理"; return 1; }
    warn "ss 启动失败，继续设置代理"
    break
  done
  return 0
}

cmd_ss() {
  local sub=${1:-help}; [ $# -gt 0 ] && shift
  case $sub in
    start|stop|restart)
      [ $# -eq 0 ] || die "用法: nwx ss $sub"
      ss_locked "$sub"
      ;;
    status)
      [ $# -eq 0 ] || die "用法: nwx ss status"
      ss_cmd_status
      ;;
    logs|log)
      ss_cmd_logs "$@"
      ;;
    help|-h|--help)
      [ $# -eq 0 ] || die "用法: nwx ss help"
      help_ss
      ;;
    *) echo "未知子命令: ss $sub" >&2; help_ss >&2; exit 1 ;;
  esac
}

# ======================== 代理公共：类型 / 参数 ========================
# 动作 (on/off/status) 必须是最后一个 token，方便 ctrl+e 跳到行尾改最后一个词切换：
#   nwx sys-proxy socks on
#   nwx sys-proxy -i "Wi-Fi" off
cmd_proxy() {
  local scope=$1
  shift
  if [ $# -eq 0 ]; then "help_$scope"; return 0; fi
  local -a rest
  rest=("$@")
  local action=${rest[-1]}
  # (@) 必须保留：普通切片在引号里会把各参数用空格拼成一个
  if [ ${#rest[@]} -gt 1 ]; then rest=("${(@)rest[1,-2]}"); else rest=(); fi
  case $action in
    on|off|status) "${scope}_cmd_${action}" "${rest[@]}" ;;
    help|-h|--help) "help_$scope" ;;
    *) "help_$scope" >&2; return 1 ;;
  esac
}

kinds_of() { [ "$1" = all ] && echo "socks http https" || echo "$1"; }

kind_host() {
  case $1 in
    socks) echo "$SOCKS_PROXY_HOST" ;;
    http)  echo "$HTTP_PROXY_HOST" ;;
    https) echo "$HTTPS_PROXY_HOST" ;;
  esac
}

kind_port() {
  case $1 in
    socks) echo "$SOCKS_PROXY_PORT" ;;
    http)  echo "$HTTP_PROXY_PORT" ;;
    https) echo "$HTTPS_PROXY_PORT" ;;
  esac
}

# 解析 [socks|http|https|all] [-i 网卡] [-H 主机] [-P 端口] [-h]
# 结果放在全局变量 P_KIND P_IFACE P_IFACE_GIVEN P_HOST P_PORT P_HELP
parse_proxy_args() {
  P_KIND=all; P_IFACE=""; P_IFACE_GIVEN=0; P_HOST=""; P_PORT=""; P_HELP=0
  while [ $# -gt 0 ]; do
    case $1 in
      -i|--iface) [ $# -ge 2 ] || die "$1 需要指定网卡"; P_IFACE=$2; P_IFACE_GIVEN=1; shift 2 ;;
      -H|--host)  [ $# -ge 2 ] || die "$1 需要指定主机"; P_HOST=$2; shift 2 ;;
      -P|--port)  [ $# -ge 2 ] || die "$1 需要指定端口"; P_PORT=$2; shift 2 ;;
      -h|--help)  P_HELP=1; shift ;;
      socks|http|https|all) P_KIND=$1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  if [ -n "$P_HOST$P_PORT" ] && [ "$P_KIND" = all ]; then
    die "-H/-P 需要指定具体类型 (socks|http|https)"
  fi
  if [ -n "$P_HOST" ]; then valid_host "$P_HOST" || die "主机格式不正确: $P_HOST"; fi
  if [ -n "$P_PORT" ]; then valid_port "$P_PORT" || die "端口格式不正确: $P_PORT"; fi
  return 0
}

# ======================== sys：系统代理 ========================
G_GET=""; G_SET=""; G_STATE=""
gui_flags() {
  case $1 in
    socks) G_GET=-getsocksfirewallproxy; G_SET=-setsocksfirewallproxy; G_STATE=-setsocksfirewallproxystate ;;
    http)  G_GET=-getwebproxy;           G_SET=-setwebproxy;           G_STATE=-setwebproxystate ;;
    https) G_GET=-getsecurewebproxy;     G_SET=-setsecurewebproxy;     G_STATE=-setsecurewebproxystate ;;
  esac
}

require_macos() {
  command -v networksetup >/dev/null 2>&1 || die "找不到 networksetup，sys 命令仅支持 macOS"
}

resolve_iface_service() {
  local svc
  svc=$(iface_service_name "$1") || die "无法读取网络服务信息，请检查 networksetup 是否可用"
  [ -n "$svc" ] || die "找不到网卡(网络服务): $1（运行 nwx iface 查看全部网卡，用 -i 指定）"
  echo "$svc"
}

# gui_field <类型> <网卡> <字段: Enabled|Server|Port>
gui_field() {
  gui_flags "$1"
  local output
  output=$(networksetup "$G_GET" "$2" 2>/dev/null) || return 1
  printf '%s\n' "$output" | awk -F': ' -v k="$3" '$1==k{print $2; exit}'
}

gui_is_on() {
  local enabled
  enabled=$(gui_field "$1" "$2" Enabled) || return 2
  [ "$enabled" = "Yes" ]
}

gui_set_one() {
  local kind=$1 svc=$2 host=$3 port=$4
  local info en server cur_port
  gui_flags "$kind"
  info=$(networksetup "$G_GET" "$svc" 2>/dev/null) || {
    echo "读取 $kind 系统代理状态失败 [$svc] ❌" >&2
    return 1
  }
  info=$(printf '%s\n' "$info" | awk -F': ' '$1=="Enabled"{e=$2} $1=="Server"{s=$2} $1=="Port"{p=$2} END{print e "|" s "|" p}')
  IFS='|' read -r en server cur_port <<<"$info"
  if [ "$en" = "Yes" ] && [ "$server" = "$host" ] && [ "$cur_port" = "$port" ]; then
    echo "网卡 [$svc] 的 $kind 系统代理已是 [$host:$port] ✅"
    return 0
  fi
  if networksetup "$G_SET" "$svc" "$host" "$port" off; then
    ok "已设置网卡 [$svc] 的 $kind 系统代理 [$host:$port] ✅"
  else
    echo "${C_RED}设置 $kind 系统代理失败 ❌${C_RESET}" >&2; return 1
  fi
}

gui_unset_one() {
  local kind=$1 svc=$2 ok=0 enabled
  gui_flags "$kind"
  enabled=$(gui_field "$kind" "$svc" Enabled) || {
    echo "  [$svc] 无法读取系统代理 [$kind] 状态，未执行关闭 ❌" >&2
    return 1
  }
  if [ "$enabled" != Yes ]; then
    echo "  [$svc] 系统代理 [$kind] 未设置，无需关闭"
    return 0
  fi
  # Preserve the user's configured server and port. Setting Empty first can
  # re-enable the proxy and can also destroy a configuration unrelated to nwx.
  if networksetup "$G_STATE" "$svc" off >/dev/null 2>&1; then
    ok=1
  fi
  if [ "$ok" -eq 1 ]; then
    ok "  [$svc] 系统代理 [$kind] 已取消 ✅"
    return 0
  else
    echo "${C_RED}  [$svc] 系统代理 [$kind] 取消失败 ❌${C_RESET}" >&2
    return 1
  fi
}

# 单张网卡的关闭情况简要报告：逐个代理类型关闭（保留绕过域名）
gui_off_brief() {
  local svc=$1 note=$2 k rc=0
  echo "[$svc]$note"
  for k in ${(z)$(kinds_of "$P_KIND")}; do gui_unset_one "$k" "$svc" || rc=1; done
  # Bypass domains are shared service configuration and may belong to PAC or
  # other proxy settings. Keep them when turning nwx proxies off.
  return $rc
}

sys_cmd_on() {
  local k host port rc=0 set_ok=1
  parse_proxy_args "$@"
  [ "$P_HELP" = 1 ] && { help_sys; exit 0; }
  require_macos
  if [ "$P_IFACE_GIVEN" = 1 ]; then
    P_IFACE=$(resolve_iface_service "$P_IFACE") || exit 1
  else
    P_IFACE=$(default_iface) || die "无法读取网络服务列表或确定默认网卡"
  fi
  ensure_ss_running || return $?
  # 先验证所有代理参数合法，再开始设置，避免部分失败
  local -a set_hosts=() set_ports=() set_kinds=()
  for k in ${(z)$(kinds_of "$P_KIND")}; do
    host=${P_HOST:-$(kind_host "$k")}; port=${P_PORT:-$(kind_port "$k")}
    valid_host "$host" || die "主机格式不正确: $host"
    valid_port "$port" || die "端口格式不正确: $port"
    set_kinds+=("$k"); set_hosts+=("$host"); set_ports+=("$port")
  done
  # 逐个设置代理
  for ((i=1; i<=${#set_kinds[@]}; i++)); do
    gui_set_one "${set_kinds[i]}" "$P_IFACE" "${set_hosts[i]}" "${set_ports[i]}" || { rc=1; set_ok=0; }
  done
  # 所有代理都设置成功后再更新绕过域名
  if [ "$set_ok" -eq 1 ]; then
    local -a merged_bypass=()
    local existing_out d
    # 读取失败时绝不能继续写默认列表，否则可能覆盖用户已有的绕过域名。
    if ! existing_out=$(LC_ALL=C networksetup -getproxybypassdomains "$P_IFACE" 2>/dev/null); then
      msg "读取网卡 [$P_IFACE] 的现有绕过域名失败，未修改绕过域名 ❌"
      return 1
    fi
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      [[ $d == *"aren't any"* ]] && continue
      (( ${merged_bypass[(Ie)$d]} )) || merged_bypass+=("$d")
    done <<<"$existing_out"
    for d in "${BYPASS_DOMAINS[@]}"; do
      (( ${merged_bypass[(Ie)$d]} )) || merged_bypass+=("$d")
    done
    if networksetup -setproxybypassdomains "$P_IFACE" "${merged_bypass[@]}"; then
      ok "已设置绕过域名 (${#merged_bypass[@]} 条) ✅"
    else
      msg "${C_RED}设置网卡 [$P_IFACE] 的绕过域名失败 ❌${C_RESET}"
      rc=1
    fi
  elif [ "$rc" -eq 1 ]; then
    msg "部分代理设置失败，未修改绕过域名 ❌"
  fi
  return $rc
}

sys_cmd_off() {
  local svc line note def rc=0 services_out
  parse_proxy_args "$@"
  [ "$P_HELP" = 1 ] && { help_sys; exit 0; }
  [ -z "$P_HOST$P_PORT" ] || die "off 不需要 -H/-P"
  require_macos
  if [ "$P_IFACE_GIVEN" = 1 ]; then
    P_IFACE=$(resolve_iface_service "$P_IFACE") || exit 1
    gui_off_brief "$P_IFACE" "" || rc=1
  else
    # 同一次操作复用服务列表快照，避免重复查询及进程替换吞掉错误。
    services_out=$(gui_list_services) || { msg "无法读取网络服务列表，未关闭任何系统代理 ❌"; return 1; }
    def=$(default_iface_from_list "$services_out") || { msg "网络服务列表为空，未关闭任何系统代理 ❌"; return 1; }
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      svc=${line#\*}; note=""
      if [ "$svc" != "$line" ]; then note=" (已禁用)"; fi
      if [ "$svc" = "$def" ]; then note="$note (默认)"; fi
      gui_off_brief "$svc" "$note" || rc=1
    done <<<"$services_out"
  fi
  return $rc
}

# 列出所有网络服务（去掉首行说明）；被禁用的服务名称前带 *。
# 不用 networksetup | sed 直接掩盖底层错误。
gui_list_services() {
  local output
  output=$(networksetup -listallnetworkservices 2>/dev/null) || return 1
  printf '%s\n' "$output" | sed '1d'
}

# 从已读取的列表确定默认网卡：第一张未禁用的网卡；全部禁用时回退到第一项。
default_iface_from_list() {
  local list=$1 line fallback=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    [ -n "$fallback" ] || fallback=${line#\*}
    case $line in
      \**) continue ;;
    esac
    print -r -- "$line"
    return 0
  done <<<"$list"
  [ -n "$fallback" ] || return 1
  print -r -- "$fallback"
}

default_iface() {
  local services_out
  services_out=$(gui_list_services) || return 1
  default_iface_from_list "$services_out"
}

# 单张网卡的详细状态（networksetup 原始输出）
gui_status_detail() {
  local svc=$1 k en server port rc=0
  for k in ${(z)$(kinds_of "$P_KIND")}; do
    en=$(gui_field "$k" "$svc" Enabled) || { echo "[$svc] 系统代理 [$k] 状态读取失败 ❌" >&2; rc=1; continue; }
    if [ "$en" = Yes ]; then
      server=$(gui_field "$k" "$svc" Server) || { rc=1; continue; }
      port=$(gui_field "$k" "$svc" Port) || { rc=1; continue; }
      echo "[$svc] 系统代理 [$k] 已设置: $server:$port ✅"
    else
      echo "[$svc] 系统代理 [$k] 未设置 ❌"
    fi
  done
  echo "[$svc] 绕过域名:"
  networksetup -getproxybypassdomains "$svc" || rc=1
  return $rc
}

# 单张网卡的简要状态：每种代理一行 + 绕过域名条数
gui_status_brief() {
  local svc=$1 note=$2 kinds=${3:-${P_KIND:-all}} k info en server port n=0 rc=0
  local bypass_out d
  echo "[$svc]$note"
  for k in ${(z)$(kinds_of "$kinds")}; do
    gui_flags "$k"
    info=$(networksetup "$G_GET" "$svc" 2>/dev/null) || {
      printf '  [%s] 系统代理 [%s] 状态读取失败 ❌\n' "$svc" "$k" >&2
      rc=1
      continue
    }
    info=$(printf '%s\n' "$info" | awk -F': ' '$1=="Enabled"{e=$2} $1=="Server"{s=$2} $1=="Port"{p=$2} END{print e "|" s "|" p}')
    IFS='|' read -r en server port <<<"$info"
    if [ "$en" = "Yes" ]; then
      printf '  [%s] 系统代理 [%s] 已设置: %s:%s ✅\n' "$svc" "$k" "$server" "$port"
    else
      printf '  [%s] 系统代理 [%s] 未设置 ❌\n' "$svc" "$k"
    fi
  done
  if bypass_out=$(LC_ALL=C networksetup -getproxybypassdomains "$svc" 2>/dev/null); then
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      [[ $d == *"aren't any"* ]] && continue
      n=$((n+1))
    done <<<"$bypass_out"
    if [ "$n" -gt 0 ]; then
      echo "  绕过域名: $n 条"
    else
      echo "  绕过域名: 无"
    fi
  else
    echo "  [$svc] 绕过域名读取失败 ❌" >&2
    rc=1
  fi
  return $rc
}

sys_cmd_status() {
  local line svc note def rc=0 services_out
  parse_proxy_args "$@"
  [ "$P_HELP" = 1 ] && { help_sys; exit 0; }
  [ -z "$P_HOST$P_PORT" ] || die "status 不需要 -H/-P"
  require_macos
  # 指定了 -i：只看这张网卡的详情
  if [ "$P_IFACE_GIVEN" = 1 ]; then
    P_IFACE=$(resolve_iface_service "$P_IFACE") || exit 1
    gui_status_detail "$P_IFACE"
    return $?
  fi
  # 未指定 -i：列出全部网卡的简要状态
  echo "=== 全部网卡的系统代理状态（用 -i <网卡> 查看单张网卡详情）==="
  services_out=$(gui_list_services) || { msg "无法读取网络服务列表 ❌"; return 1; }
  def=$(default_iface_from_list "$services_out") || { msg "网络服务列表为空 ❌"; return 1; }
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    svc=${line#\*}; note=""
    if [ "$svc" != "$line" ]; then note=" (已禁用)"; fi
    if [ "$svc" = "$def" ]; then note="$note (默认)"; fi
    gui_status_brief "$svc" "$note" "$P_KIND" </dev/null || rc=1
  done <<<"$services_out"
  return $rc
}

cmd_iface() {
  local sub=${1:-list} service target device output services_out def
  if [ $# -gt 0 ]; then shift; fi
  case $sub in
    list|ls|help|-h|--help)
      [ $# -eq 0 ] || die "用法: nwx iface [first <网卡> | disable-unless-needed <网卡> | enable-when-needed <网卡>]"
      if [ "$sub" = help ] || [ "$sub" = -h ] || [ "$sub" = --help ]; then
        help_iface
        return 0
      fi
      require_macos
      output=$(networksetup -listallnetworkservices 2>/dev/null) || die "无法读取网络服务列表"
      services_out=$(printf '%s\n' "$output" | sed '1d') || die "无法解析网络服务列表"
      def=$(default_iface_from_list "$services_out") || die "网络服务列表为空"
      print -r -- "$output"
      echo
      echo "当前默认网卡（sys-proxy on 不带 -i 时使用，取列表中第一张未禁用的网卡）: $def"
      ;;
    first|move-first)
      [ $# -eq 1 ] || die "用法: nwx iface first <网卡>"
      require_macos
      target=$1
      service=$(iface_service_name "$target") || die "无法读取网络服务信息"
      [ -n "$service" ] || die "找不到网络服务或设备 \"$target\"；运行 nwx iface 查看网络服务名"
      output=$(networksetup -listallnetworkservices 2>/dev/null) || die "无法读取网络服务列表"
      services_out=$(printf '%s\n' "$output" | sed '1d') || die "无法解析网络服务列表"
      local -a services=()
      local svc_line
      while IFS= read -r svc_line; do
        [ -n "$svc_line" ] || continue
        services+=("${svc_line#\*}")
      done <<<"$services_out"
      local -a ordered=("$service")
      local item
      for item in "${services[@]}"; do
        [ "$item" = "$service" ] || ordered+=("$item")
      done
      if [ "${services[1]:-}" = "$service" ]; then
        echo "网络服务 [$service] 已在第一位，无需调整"
      else
        need_root
        if networksetup -ordernetworkservices "${ordered[@]}"; then
          ok "已将网络服务 [$service] 调整到第一位"
        else
          die "调整网络服务顺序失败"
        fi
      fi
      ;;
    disable-unless-needed)
      [ $# -eq 1 ] || die "用法: nwx iface disable-unless-needed <网卡>"
      require_macos
      target=$1
      service=$(iface_service_name "$target") || die "无法读取网络服务信息"
      [ -n "$service" ] || die "找不到网络服务 \"$target\"；运行 nwx iface 查看网络服务名"
      device=$(iface_device "$service") || exit 1
      command -v scutil >/dev/null 2>&1 || die "找不到 scutil，无法修改网络接口选项"
      output=$(scutil --disable-until-needed "$device" 2>&1) || die "$output"
      if [[ $output == *" is on" ]]; then
        echo "[$service] 的“需要时才启用”选项已开启，无需调整"
      elif [[ $output == *" is off" ]]; then
        need_root
        output=$(scutil --disable-until-needed "$device" on 2>&1) || die "$output"
        ok "已开启 [$service] 的“需要时才启用”选项"
      else
        die "无法确认 [$service] 的选项状态: $output"
      fi
      ;;
    enable-when-needed)
      [ $# -eq 1 ] || die "用法: nwx iface enable-when-needed <网卡>"
      require_macos
      target=$1
      service=$(iface_service_name "$target") || die "无法读取网络服务信息"
      [ -n "$service" ] || die "找不到网络服务 \"$target\"；运行 nwx iface 查看网络服务名"
      device=$(iface_device "$service") || exit 1
      command -v scutil >/dev/null 2>&1 || die "找不到 scutil，无法修改网络接口选项"
      output=$(scutil --disable-until-needed "$device" 2>&1) || die "$output"
      if [[ $output == *" is on" ]]; then
        need_root
        output=$(scutil --disable-until-needed "$device" off 2>&1) || die "$output"
        ok "已关闭 [$service] 的“需要时才启用”选项"
      elif [[ $output == *" is off" ]]; then
        echo "[$service] 的“需要时才启用”选项已关闭，无需调整"
      else
        die "无法确认 [$service] 的选项状态: $output"
      fi
      ;;
    *) die "未知子命令: iface $sub；运行 nwx help iface 查看用法" ;;
  esac
}

# ======================== term：终端环境变量代理 ========================
# 子进程无法修改父 shell 的环境变量，所以 on/off 的做法是:
#   - 向 stdout 输出 export / unset 语句，向 stderr 输出提示信息
#   - 由 shell 集成函数 (nwx shell-init) 或 eval "$(nwx term-proxy on)" 在当前 shell 中执行
T_VARS=""; T_SCHEME=""
term_vars() {
  case $1 in
    socks) T_VARS="ALL_PROXY all_proxy";     T_SCHEME=socks5 ;;
    http)  T_VARS="http_proxy HTTP_PROXY";   T_SCHEME=http ;;
    https) T_VARS="https_proxy HTTPS_PROXY"; T_SCHEME=http ;;   # https_proxy 指"访问 HTTPS 站点时用的代理"，协议仍是 http://
  esac
}

hint_shell_init() {
  local rc="$HOME/.zshrc"
  cat >&2 <<EOF
终端代理要修改当前 shell 的环境变量，需要先启用 shell 集成。在 $rc 中加入一行:

    eval "\$(nwx shell-init)"

然后重新打开终端（或执行 source ${rc}）。也可以临时使用:

    eval "\$(nwx term-proxy on)"
EOF
}

term_cmd_on() {
  local k v host port url_host_value
  parse_proxy_args "$@"
  [ "$P_HELP" = 1 ] && { help_term >&2; exit 0; }
  [ "$P_IFACE_GIVEN" = 0 ] || die "term 不支持 -i"
  if [ -t 1 ]; then hint_shell_init; exit 1; fi

  ensure_ss_running >&2 || return $?
  for k in ${(z)$(kinds_of "$P_KIND")}; do
    host=${P_HOST:-$(kind_host "$k")}; port=${P_PORT:-$(kind_port "$k")}
    term_vars "$k"
    url_host_value=$(url_host "$host")
    for v in ${(z)T_VARS}; do
      printf "export %s='%s://%s:%s'\n" "$v" "$T_SCHEME" "$url_host_value" "$port"
      ok "终端代理 [$v = $T_SCHEME://$url_host_value:$port] 已设置 ✅"
    done
  done
  # 合并 no_proxy：如果用户已有设置，将本地网段追加到末尾（去重）
  local existing_np existing_no_proxy
  existing_np="${no_proxy:-${NO_PROXY:-}}"
  if [ -n "$existing_np" ]; then
    # 检查是否已经包含所有必要的本地地址
    local need_append=0
    local -a existing_parts=( ${(s:,:)existing_np} )
    local required_part
    for required_part in ${(s:,:)TERM_NO_PROXY}; do
      (( ${existing_parts[(Ie)$required_part]} )) || { need_append=1; break; }
    done
    if (( need_append )); then
      # 追加缺少的网段
      local merged="$existing_np"
      for required_part in ${(s:,:)TERM_NO_PROXY}; do
        (( ${existing_parts[(Ie)$required_part]} )) || merged+=",$required_part"
      done
      printf "export no_proxy='%s'\n" "$merged"
      printf "export NO_PROXY='%s'\n" "$merged"
      ok "终端代理 [no_proxy/NO_PROXY] 已合并本地网段 ✅"
    fi
  else
    for v in no_proxy NO_PROXY; do
      printf "export %s='%s'\n" "$v" "$TERM_NO_PROXY"
      ok "终端代理 [$v] 已补充本地网段 ✅"
    done
  fi
}

term_cmd_off() {
  local k v other_k any_remaining=0
  parse_proxy_args "$@"
  [ "$P_HELP" = 1 ] && { help_term >&2; exit 0; }
  [ "$P_IFACE_GIVEN" = 0 ] || die "term 不支持 -i"
  [ -z "$P_HOST$P_PORT" ] || die "off 不需要 -H/-P"
  if [ -t 1 ]; then hint_shell_init; exit 1; fi

  for k in ${(z)$(kinds_of "$P_KIND")}; do
    term_vars "$k"
    for v in ${(z)T_VARS}; do
      if [ -n "$(env_value "$v")" ]; then
        echo "unset $v"
        msg "已取消终端代理 [$v] ✅"
      else
        msg "终端代理 [$v] 未设置 ❌"
      fi
    done
  done
  for other_k in socks http https; do
    [[ " $(kinds_of "$P_KIND") " == *" $other_k "* ]] && continue
    term_vars "$other_k"
    for v in ${(z)T_VARS}; do
      if [ -n "$(env_value "$v")" ]; then
        any_remaining=1
        break 2
      fi
    done
  done
  if [ "$any_remaining" -eq 0 ]; then
    for v in no_proxy NO_PROXY; do
      if [ "$(env_value "$v")" = "$TERM_NO_PROXY" ]; then
        printf '[[ "${%s:-}" == %q ]] && unset %s\n' "$v" "$TERM_NO_PROXY" "$v"
        msg "已取消 nwx 设置的 [$v] ✅"
      fi
    done
  fi
}

# status 只读取继承来的环境变量，不需要 shell 集成
term_cmd_status() {
  local k v value
  parse_proxy_args "$@"
  [ "$P_HELP" = 1 ] && { help_term; exit 0; }
  [ "$P_IFACE_GIVEN" = 0 ] || die "term 不支持 -i"
  [ -z "$P_HOST$P_PORT" ] || die "status 不需要 -H/-P"
  for k in ${(z)$(kinds_of "$P_KIND")}; do
    term_vars "$k"
    value=""
    for v in ${(z)T_VARS}; do
      if [ -n "$(env_value "$v")" ]; then
        value=$(env_value "$v")
        break
      fi
    done
    if [ -n "$value" ]; then
      echo "终端代理 [$k] 已设置: $value ✅"
    else
      echo "终端代理 [$k] 未设置 ❌"
    fi
  done
}

cmd_shell_init() {
  [ $# -eq 0 ] || die "用法: nwx shell-init"
  cat <<'EOF'
# nwx shell 集成：让 `nwx term-proxy on|off` 能修改当前 shell 的环境变量
# 在 ~/.zshrc 中加入: eval "$(nwx shell-init)"
# 动作在最后一个参数，中间可以有类型和选项。
nwx() {
  case "${1:-}" in
    term-proxy) ;;
    *) command nwx "$@"; return ;;
  esac
  case "${@[-1]:-}" in
    on|off)
      local __nwx_code
      __nwx_code="$(command nwx "$@")" || return $?
      eval "$__nwx_code"
      ;;
    *)
      command nwx "$@"
      ;;
  esac
}
EOF
}

# ======================== status / install ========================
cmd_status() {
  local k v line svc note def rc=0 ss_rc route_out services_out
  [ $# -eq 0 ] || die "用法: nwx status"
  echo "== Shadowsocks =="
  # “未启动”是正常状态；无法查询进程归属才是真正的错误。
  ss_cmd_status || {
    ss_rc=$?
    [ "$ss_rc" -eq 1 ] || rc=1
  }
  echo
  if command -v networksetup >/dev/null 2>&1; then
    echo "== 系统代理（各网卡）=="
    if services_out=$(gui_list_services); then
      if def=$(default_iface_from_list "$services_out"); then
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          svc=${line#\*}
          note=""
          if [ "$svc" != "$line" ]; then note=" (已禁用)"; fi
          if [ "$svc" = "$def" ]; then note="$note (默认)"; fi
          gui_status_brief "$svc" "$note" all </dev/null || rc=1
        done <<<"$services_out"
      else
        msg "网络服务列表为空 ❌"
        rc=1
      fi
    else
      msg "无法读取网络服务列表 ❌"
      rc=1
    fi
    echo
  fi
  echo "== 终端代理 (当前 shell) =="
  for k in socks http https; do
    term_vars "$k"
    for v in ${(z)T_VARS}; do
      if [ -n "$(env_value "$v")" ]; then echo "  终端代理 [$v] 已设置: $(env_value "$v") ✅"; else echo "  终端代理 [$v] 未设置 ❌"; fi
    done
  done
  echo
  echo "== IPv4 默认路由 =="
  if route_out=$(netstat -rn -f inet); then
    printf '%s\n' "$route_out" | awk '/^Destination/ || $1=="default"' || { msg "无法解析 IPv4 默认路由 ❌"; rc=1; }
  else
    msg "无法读取 IPv4 路由表 ❌"
    rc=1
  fi
  return $rc
}

# 解析符号链接，输出脚本的真实绝对路径。
resolve_path() {
  local p=$1 link dir i=0
  while [ -L "$p" ]; do
    i=$((i+1))
    [ "$i" -le 40 ] || { echo "错误: 符号链接层数过多，疑似存在循环: $1" >&2; return 1; }
    link=$(readlink "$p")
    case $link in
      /*) p=$link ;;
      *)  p="$(dirname "$p")/$link" ;;
    esac
  done
  dir=$(cd "$(dirname "$p")" 2>/dev/null && pwd -P) || return 1
  echo "${dir}/$(basename "$p")"
}

cmd_install() {
  local real target dir rcname
  [ $# -eq 0 ] || die "用法: nwx install"
  real=$(resolve_path "$SELF") || die "无法解析脚本路径: ${SELF}"
  target=$INSTALL_PATH
  dir=$(dirname "$target")

  [ -x "$real" ] || chmod +x "$real" || die "无法给 ${real} 添加执行权限"
  mkdir -p "$dir" || die "无法创建目录: ${dir}"

  if [ -L "$target" ]; then
    if [ "$(resolve_path "$target")" = "$real" ]; then
      echo "已安装，无需重复执行: ${target} -> ${real}"
    else
      ln -sfn "$real" "$target" || die "创建软链接失败"
      ok "已更新软链接: ${target} -> ${real}"
    fi
  elif [ -e "$target" ]; then
    die "${target} 已存在且不是软链接，请先手动删除或移走"
  else
    ln -s "$real" "$target" || die "创建软链接失败"
    ok "已创建软链接: ${target} -> ${real}"
  fi

  # ~/.local/bin 不一定在 PATH 中
  case ":${PATH}:" in
    *":${dir}:"*) ;;
    *)
      rcname="$HOME/.zshrc"
      echo
      echo "注意: ${dir} 不在 PATH 中，请在 ${rcname} 加入下面一行，然后重新打开终端:"
      echo "    export PATH=\"${dir}:\$PATH\""
      ;;
  esac

  # 旧版是复制安装到 /usr/local/bin，不会随脚本更新，还可能遮住新的软链接
  if [ "/usr/local/bin/nwx" != "$target" ] && [ -e /usr/local/bin/nwx ]; then
    echo
    echo "发现旧版安装 /usr/local/bin/nwx（复制版），建议删除，避免遮住新的软链接:"
    echo "    sudo rm /usr/local/bin/nwx"
  fi

  echo
  echo "使用终端代理 (nwx term-proxy on/off) 还需要启用 shell 集成，见: nwx help term-proxy"
}

cmd_uninstall() {
  [ $# -eq 0 ] || die "用法: nwx uninstall"
  if [ -L "$INSTALL_PATH" ]; then
    rm -f "$INSTALL_PATH" && ok "已删除软链接: ${INSTALL_PATH}（脚本源文件未动）"
  elif [ -e "$INSTALL_PATH" ]; then
    die "${INSTALL_PATH} 不是软链接，未删除"
  else
    echo "未安装: ${INSTALL_PATH}"
  fi
}

# ======================== 帮助 ========================
help_main() {
  cat <<EOF
nwx $VERSION - 网络工具统一入口

用法: nwx <命令> [子命令] [参数]

命令:
  route <子命令>     静态路由管理（add / delete / list / check / default / apply）
  ss <子命令>        Shadowsocks(rust) 客户端（start / stop / restart / status / logs）
  sys-proxy          系统代理（on / off / status）
  term-proxy         终端环境变量代理（on / off / status），开关需 shell 集成
  iface [子命令]     列出或调整网络服务（网卡）
  status             总览：ss、系统代理、终端代理、默认路由
  shell-init         输出 shell 集成代码（见 nwx help term-proxy）
  install            在 ${INSTALL_PATH} 创建指向本脚本的软链接（只需一次，无需 sudo）
  uninstall          删除软链接
  help [route|ss|sys-proxy|term-proxy|iface]   查看帮助

示例:
  nwx route add 10.104.0.0/16 -g 10.104.52.254
  nwx ss start
  nwx sys-proxy on           # 系统代理 socks + http + https 全开
  nwx sys-proxy http off     # 只关 http
  nwx term-proxy socks on    # 当前终端设置 ALL_PROXY / all_proxy
  nwx status

配置文件: $NWX_CONFIG_FILE
  可在配置文件中覆盖默认路径、端口等设置，无需修改脚本本身。
  支持的配置项见脚本顶部的默认配置说明，格式为 KEY=VALUE，# 开头为注释。
EOF
}

help_route() {
  cat <<EOF
用法: nwx route <子命令> [参数]

  add <网段>... -g <网关> [-i <网卡>]   添加/更新路由，可一次写多个网段；必须用 -g 指定网关
                                      -i/--iface 可选：多张网卡网关地址相同时，用它把路由
                                      限定到某张网卡（底层用 route -ifscope），避免走错网卡
  delete <网段>... [-i <网卡>]          删除路由（别名: del, rm），-i 同上
  list [关键字]                        查看 IPv4 路由表（别名: ls），可按关键字过滤
  check <IP>                           查看某个 IP 实际走哪个网关/网卡（别名: get）
  default [-g <网关>] [-i <网卡>]      设置全局 default 网关，默认 $DEFAULT_INET_GW（与 add/delete 一致，需用 -g 指定，可选 -i 限定网卡）
  apply -f <文件>                      批量应用路由文件
                                      每行一条: <网段> <网关>（网关不能省略），# 开头为注释

修改路由的命令会自动调用 sudo。
网段写法: 10.104.0.0/16、192.168.1.0/24；不带掩码视为单个主机 (/32)
-i/--iface 可填 networksetup 的网络服务名（nwx iface 查看，如 "iPhone USB"），
也可直接填 ifconfig 的设备名（如 en0）。

示例:
  nwx route add 10.104.0.0/16 -g 10.104.52.254
  nwx route add 10.104.0.0/16 192.168.0.0/16 -g 10.104.52.254
  nwx route add 172.20.0.0/16 -g 172.20.10.1 -i "iPhone USB"   # 网关冲突时用 -i 区分网卡
  nwx route delete 10.104.0.0/16
  nwx route delete 172.20.0.0/16 -i "iPhone USB"
  nwx route default -g 172.20.10.1
  nwx route check 10.104.1.1
EOF
}

help_ss() {
  cat <<EOF
用法: nwx ss <子命令>

  start     启动客户端（已运行则跳过；会先清理失效 PID 文件）
  stop      停止客户端（先 TERM，3 秒后仍未退出再 KILL）
  restart   重启
  status    查看运行状态和监听端口
  logs [N]  查看最近 N 行日志（默认 50 行）

可执行文件: $SS_BIN
配置文件:   $SS_CFG
PID 文件:   $SS_PID_FILE
日志文件:   $SS_LOG_FILE
以上路径在脚本顶部的默认配置中修改，也可在 $NWX_CONFIG_FILE 中覆盖。ss 命令无需 sudo。
EOF
}

help_iface() {
  cat <<'EOF'
用法: nwx iface [子命令] [网卡]

  (无参数)                              列出所有网络服务和当前顺序首位
  first <网卡>                          将指定网络服务调整到网络服务顺序第一位
  disable-unless-needed <网卡>          开启指定接口的"需要时才启用"(Disable unless needed)
  enable-when-needed <网卡>             关闭指定接口的"需要时才启用"(Disable unless needed)，即始终启用

网卡可填网络服务名（例如 "iPhone USB"）或 BSD 设备名（例如 en5）。
修改网络设置需要管理员权限；macOS 会在需要时提示授权。

示例:
  nwx iface first "iPhone USB"
  nwx iface disable-unless-needed "iPhone USB"
  nwx iface enable-when-needed "iPhone USB"
EOF
}

help_sys() {
  cat <<EOF
用法: nwx sys-proxy [socks|http|https|all] [选项] <on|off|status>

  on      设置系统代理并合并绕过域名；不带 -i 时使用 nwx iface 列表中第一张未禁用的网卡；
          本地 ss 没运行时自动启动（AUTO_START_SS=${AUTO_START_SS}，严格模式=${SS_STRICT}）
  off     关闭系统代理但保留服务器和绕过域名配置；不带 -i 时处理全部网卡
  status  查看系统代理状态和绕过域名；不带 -i 时列出全部网卡，带 -i 时查看单张网卡

类型默认 all（socks、http、https 一起处理）。

选项:
  -i, --iface <网卡>   网络服务名称或设备名（nwx iface 查看全部）；不指定时 on 用默认网卡，off 和 status 处理全部网卡
  -H, --host <主机>    代理主机，仅 on，需指定具体类型
  -P, --port <端口>    代理端口，仅 on，需指定具体类型

默认地址:
  socks  $SOCKS_PROXY_HOST:$SOCKS_PROXY_PORT
  http   $HTTP_PROXY_HOST:$HTTP_PROXY_PORT
  https  $HTTPS_PROXY_HOST:$HTTPS_PROXY_PORT

示例:
  nwx sys-proxy on
  nwx sys-proxy socks -P 1080 on
  nwx sys-proxy -i "iPhone USB" on
  nwx sys-proxy off
  nwx sys-proxy http -i "Wi-Fi" off
  nwx sys-proxy socks status
  nwx sys-proxy -i "iPhone USB" status
EOF
}

help_term() {
  cat <<EOF
用法: nwx term-proxy [socks|http|https|all] [-H 主机] [-P 端口] <on|off|status>

  on      设置环境变量；本地代理且 ss 没运行时自动启动（启动失败默认不输出代理设置）
  off     取消环境变量
  status  查看当前终端的代理环境变量

类型对应的环境变量:
  socks   ALL_PROXY / all_proxy        socks5://$SOCKS_PROXY_HOST:$SOCKS_PROXY_PORT
  http    http_proxy / HTTP_PROXY      http://$HTTP_PROXY_HOST:$HTTP_PROXY_PORT
  https   https_proxy / HTTPS_PROXY    http://$HTTPS_PROXY_HOST:$HTTPS_PROXY_PORT

注意: on / off 需要修改"当前 shell"的环境变量，而 nwx 是独立进程，做不到。
需要先启用 shell 集成（一次性设置）。在 ~/.zshrc 中加入:

    eval "\$(nwx shell-init)"

启用后，nwx term-proxy on 和 nwx term-proxy off 会在当前终端生效。也可手动执行:

    eval "\$(nwx term-proxy socks on)"

改过命令名后需要重新执行一次 eval "\$(nwx shell-init)"，或重新打开终端。

示例:
  nwx term-proxy socks on
  nwx term-proxy socks off
  nwx term-proxy status
status 只读取环境变量，不需要集成。
EOF
}

# ======================== 入口 ========================
cmd=${1:-help}; [ $# -gt 0 ] && shift
case $cmd in
  route|r)            cmd_route "$@" ;;
  ss)                 cmd_ss "$@" ;;
  sys-proxy)          cmd_proxy sys "$@" ;;
  term-proxy)         cmd_proxy term "$@" ;;
  iface|ifaces)       cmd_iface "$@" ;;
  status|st)          cmd_status "$@" ;;
  shell-init)         cmd_shell_init "$@" ;;
  install)            cmd_install "$@" ;;
  uninstall)          cmd_uninstall "$@" ;;
  help|-h|--help)
    [ $# -le 1 ] || die "用法: nwx help [route|ss|sys-proxy|term-proxy|iface]"
    case ${1:-} in
      "") help_main ;;
      route) help_route ;;
      ss)    help_ss ;;
      sys-proxy) help_sys ;;
      term-proxy) help_term ;;
      iface|ifaces) help_iface ;;
      *) echo "未知帮助主题: $1" >&2; help_main >&2; exit 1 ;;
    esac ;;
  version|-v|--version)
    [ $# -eq 0 ] || die "用法: nwx version"
    echo "nwx $VERSION"
    ;;
  *) echo "未知命令: $cmd" >&2; help_main >&2; exit 1 ;;
esac

