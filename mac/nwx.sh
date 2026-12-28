#!/bin/zsh
# nwx - 网络工具统一入口
#   route  静态路由管理
#   ss     Shadowsocks(rust) 客户端
#   sys-proxy    系统代理: socks / http / https
#   term-proxy   终端环境变量代理（需要 shell 集成，见 `nwx help term-proxy`）
# 运行 `nwx help` 查看用法

VERSION="3.1.2"
emulate -R zsh
unalias -m '*' 2>/dev/null || true
setopt nounset no_aliases

ORIG_ARGS=("$@")
SELF="${(%):-%x}"
[[ $SELF == */* ]] || SELF="$(command -v "$SELF" 2>/dev/null || echo "./$SELF")"

# ======================== 默认配置 ========================
# 直接修改下面的默认值即可（不再读取任何配置文件）；网卡可在命令中用 -i 临时指定
# 也可用环境变量覆盖：NWX_DEFAULT_INET_GW、NWX_SS_BIN、NWX_SS_CFG、NWX_SS_PID_FILE、
# NWX_AUTO_START_SS、NWX_SS_STRICT、NWX_INSTALL_PATH

# --- route ---
DEFAULT_INET_GW="${NWX_DEFAULT_INET_GW:-172.20.10.1}"     # route default 不带 -g 时使用的网关

# --- ss ---
SS_BIN="${NWX_SS_BIN:-/Users/sharp/nm/sdk/ss/ssrust/bin/sslocal}"
SS_CFG="${NWX_SS_CFG:-/Users/sharp/nm/sdk/ss/ssrust/cfg.json}"
SS_PID_FILE="${NWX_SS_PID_FILE:-/Users/sharp/Documents/caches/ss/ssrust/ss_rust_client.pid}"
AUTO_START_SS="${NWX_AUTO_START_SS:-1}"   # 开启 sys/term 代理时，ss 客户端没运行就自动启动 (1/0)
SS_STRICT="${NWX_SS_STRICT:-1}"           # 自动启动失败时中止设置代理；改为 0 则仅警告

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

INSTALL_PATH="${NWX_INSTALL_PATH:-$HOME/.local/bin/nwx}"   # install 在此创建指向本脚本的软链接
# =========================================================

# ======================== 通用函数 ========================
ok() { print -r -- "$*" >&2; }
warn() { print -r -- "警告: $*" >&2; }
die() { print -r -- "错误: $*" >&2; exit 1; }
msg() { print -r -- "$@" >&2; }

SS_PROC_NAME="$(basename "$SS_BIN")"

need_root() {
  [ "$(id -u)" -eq 0 ] && return 0
  # ss 命令永远不会走到这里（ss 不需要 root），所以不会出现 root 拥有 PID 文件的问题
  command -v sudo >/dev/null 2>&1 || die "提权失败：找不到 sudo，请检查是否安装"
  local -a env_args=()
  local var
  for var in NWX_DEFAULT_INET_GW NWX_SKIP_ROUTE_VERIFY NWX_SS_BIN NWX_SS_CFG NWX_SS_PID_FILE NWX_AUTO_START_SS NWX_SS_STRICT NWX_INSTALL_PATH; do
    (( ${(P)+var} )) && env_args+=("${var}=${(P)var}")
  done
  if (( ${#env_args[@]} > 0 )); then
    exec sudo -- env "${env_args[@]}" "$SELF" "${ORIG_ARGS[@]}"
  fi
  exec sudo -- "$SELF" "${ORIG_ARGS[@]}"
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

# Canonical IPv6: 8 lowercase hex groups joined by colon. Accepts [addr].
# zsh (s.:.) drops empty fields, so :: compression is expanded explicitly.
ipv6_canonical() {
  local host=$1
  [[ $host == \[*\] ]] && host=${host[2,-2]}
  [[ -n $host ]] || return 1

  if [[ $host == *.* ]]; then
    local ipv4=${host##*:}
    valid_ip "$ipv4" || return 1
    [[ $host == *:* ]] || return 1
    local -a v4=( ${(s:.:)ipv4} )
    local hi=$(( v4[1] * 256 + v4[2] )) lo=$(( v4[3] * 256 + v4[4] ))
    printf -v host '%s:%x:%x' "${host%:*}" "$hi" "$lo"
  fi

  [[ $host == *:::* || $host == *::*::* ]] && return 1
  [[ $host == :[^:]* || $host == *[^:]: ]] && return 1

  local -a left=() right=() groups=()
  local fill g i
  if [[ $host == *::* ]]; then
    local before=${host%%::*} after=${host##*::}
    [[ -n $before ]] && left=( ${(s.:.)before} )
    [[ -n $after ]] && right=( ${(s.:.)after} )
    fill=$(( 8 - ${#left[@]} - ${#right[@]} ))
    (( fill >= 1 )) || return 1
    groups=( "${left[@]}" )
    for (( i=0; i<fill; i++ )); do groups+=( 0 ); done
    groups+=( "${right[@]}" )
  else
    groups=( ${(s.:.)host} )
  fi
  (( ${#groups[@]} == 8 )) || return 1
  local out=
  for g in "${groups[@]}"; do
    [[ $g =~ ^[a-fA-F0-9]{1,4}$ ]] || return 1
    printf -v g '%x' $(( 0x$g ))
    out=${out:+$out:}$g
  done
  print -r -- "$out"
}

valid_host() {
  local host=$1 part
  if [[ $host != *:* ]]; then
    if [[ $host =~ ^[0-9.]+$ ]]; then valid_ip "$host" && [[ $host != 0.0.0.0 ]]; return; fi
    # 主机名按 RFC 1123：字母/数字/连字符，且每段不能以连字符开头或结尾（不允许下划线）
    [[ $host =~ ^[A-Za-z0-9][A-Za-z0-9-]*([.][A-Za-z0-9][A-Za-z0-9-]*)*$ ]] || return 1
    (( ${#host} <= 253 )) || return 1
    local -a labels=( ${(s:.:)host} )
    for part in "${labels[@]}"; do
      (( ${#part} <= 63 )) && [[ $part != *- && $part != -* ]] || return 1
    done
    return 0
  fi
  local canon
  canon=$(ipv6_canonical "$host") || return 1
  # Unspecified address is not a usable proxy host.
  [[ $canon != 0:0:0:0:0:0:0:0 ]]
}
valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]; }

plain_host() {
  local h=$1
  [[ $h == \[*\] ]] && h=${h[2,-2]}
  print -r -- "$h"
}

url_host() {
  [[ $1 == *:* && $1 != \[*\] ]] && printf '[%s]' "$1" || printf '%s' "$1"
}

# 判断代理地址是否指向本机。先验证 IPv4，避免 127.* 误匹配域名。
is_local_proxy_host() {
  local host=${1:l}
  [[ $host == \[*\] ]] && host=${host[2,-2]}
  [[ $host == localhost ]] && return 0
  if [[ $host == *:* ]]; then
    local canon
    canon=$(ipv6_canonical "$host") || return 1
    [[ $canon == 0:0:0:0:0:0:0:1 ]] && return 0
    [[ $canon == 0:0:0:0:0:ffff:* ]] || return 1
    local -a parts=( ${(s.:.)canon} )
    local hi=$(( 0x${parts[7]} )) lo=$(( 0x${parts[8]} ))
    local mapped_v4="$(( (hi >> 8) & 255 )).$(( hi & 255 )).$(( (lo >> 8) & 255 )).$(( lo & 255 ))"
    valid_ip "$mapped_v4" || return 1
    [[ $mapped_v4 == 127.* ]]
    return
  fi
  valid_ip "$host" || return 1
  [[ $host == 127.* ]]
}

# macOS route 写入失败也可能返回 0。先检查诊断，再核对实际路由表。
# route_verify 依赖 netstat -rnW 的 Flags 列里的 I 标志来区分全局路由和
# 限定接口的路由，这是 BSD/macOS 的经验性推断，不同 macOS 版本（尤其是和
# VPN/包过滤扩展共存时）不一定稳定。如遇到“明明成功却报校验失败”，可以用
# NWX_SKIP_ROUTE_VERIFY=1 跳过这一步校验，只信任 route 命令自身的返回码。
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
  # 逃生舱口：部分 macOS 版本的 netstat Flags 列是否稳定带 I 没有保证，
  # 一旦误判导致 add/delete 的校验步骤出现误报，可设 NWX_SKIP_ROUTE_VERIFY=1 跳过校验。
  [ "${NWX_SKIP_ROUTE_VERIFY:-0}" = 1 ] && return 0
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
# 缓存网络服务顺序查询结果，避免重复调用 networksetup。
# 注意：必须在当前 shell 中调用 nwx_load_service_order（不要放在 $(...) 或管道中），
# 才能在父 shell 中保留缓存并被后续子 shell 继承。
typeset -g NWX_SERVICE_ORDER_CACHE=""
nwx_load_service_order() {
  if [ -z "$NWX_SERVICE_ORDER_CACHE" ]; then
    NWX_SERVICE_ORDER_CACHE=$(LC_ALL=C networksetup -listnetworkserviceorder 2>/dev/null) || return 1
  fi
  return 0
}

# 把 listnetworkserviceorder 的原始输出（stdin）解析成每行 "服务名<TAB>设备名"。
# 这是服务名/设备名互转的统一实现，避免在多个函数里重复同一段 awk。
service_order_pairs() {
  awk '
    /^\(([0-9]+|\*)\) / {
      svc=$0
      sub(/^\(([0-9]+|\*)\) /, "", svc)
      sub(/^\*/, "", svc)
      next
    }
    /^\(Hardware Port: / {
      d=$0
      sub(/^.*Device: /, "", d)
      sub(/\).*$/, "", d)
      if (svc != "") {
        print svc "\t" d
        svc=""
      }
    }'
}

# 从 service_order_pairs 输出（stdin）按设备名取服务名
svc_of_device() { awk -F'\t' -v d="$1" '$2==d{print $1; exit}'; }
# 从 service_order_pairs 输出（stdin）按服务名取设备名
dev_of_service() { awk -F'\t' -v s="$1" '$1==s{print $2; exit}'; }

# 把硬件端口名解析成设备名（如 "Thunderbolt Bridge"）
device_of_hardware_port() {
  LC_ALL=C networksetup -listallhardwareports 2>/dev/null | awk -v rp="$1" '
    $0 == "Hardware Port: " rp { found=1; next }
    found && /^Device: / { print $2; exit }
    /^Hardware Port: / { found=0 }'
}

# 把网卡标识解析成 ifconfig 的设备名（如 en0），供 route -ifscope / scutil 使用：
# 支持直接传设备名、networksetup 网络服务名（如 "iPhone USB"）或硬件端口名。
iface_device() {
  local name=$1 pairs dev
  if [[ $name != -* ]] && ifconfig -- "$name" >/dev/null 2>&1; then
    print -r -- "$name"
    return 0
  fi
  nwx_load_service_order || die "无法读取网络服务信息，请检查 networksetup 是否可用"
  pairs=$(printf '%s\n' "$NWX_SERVICE_ORDER_CACHE" | service_order_pairs)
  dev=$(printf '%s\n' "$pairs" | dev_of_service "$name")
  [ -n "$dev" ] || dev=$(device_of_hardware_port "$name")
  [ -n "$dev" ] || die "找不到网卡 \"$name\" 对应的系统设备名；用 nwx iface 查看网络服务名，或用 ifconfig 查看的设备名（如 en0）"
  print -r -- "$dev"
}

# 把网卡标识解析成 networksetup 网络服务名。
# 返回码约定：无法读取网络服务列表返回 1；查询正常但无匹配时输出空并返回 0。
iface_service_name() {
  local name=$1 pairs svc dev
  nwx_load_service_order || return 1
  pairs=$(printf '%s\n' "$NWX_SERVICE_ORDER_CACHE" | service_order_pairs)
  # 直接是网络服务名？
  svc=$(printf '%s\n' "$pairs" | awk -F'\t' -v w="$name" '$1==w{print $1; exit}')
  [ -n "$svc" ] && { print -r -- "$svc"; return 0; }
  # 是设备名？
  svc=$(printf '%s\n' "$pairs" | svc_of_device "$name")
  [ -n "$svc" ] && { print -r -- "$svc"; return 0; }
  # 是硬件端口名？先转设备名，再取服务名
  dev=$(device_of_hardware_port "$name")
  [ -n "$dev" ] || return 0
  svc=$(printf '%s\n' "$pairs" | svc_of_device "$dev")
  [ -n "$svc" ] && print -r -- "$svc"
  return 0
}

# skip_validate=1 时跳过 valid_cidr/normalize_net：供 route_cmd_apply 使用，
# 它在解析文件时已经做过一次校验和归一化，避免对同一行数据再校验一遍。
do_route_add() {
  local net gw dev=${3:-} skip_validate=${4:-0} out action=添加
  if [ "$skip_validate" = 1 ]; then
    net=$1
  else
    valid_cidr "$1" || { echo "网段格式不正确: $1" >&2; return 1; }
    net=$(normalize_net "$1")
  fi
  gw=$2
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
  elif [[ $out == *"not in table"* ]]; then
    ok "不存在，无需删除: $net${dev:+ (限定网卡 $dev)}"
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
  output=$(LC_ALL=C netstat -rn -f inet) || { msg "无法读取 IPv4 路由表"; return 1; }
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
  output=$(route_run get "$1") || { msg "查询路由失败: $output"; return 1; }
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
  done <"$f"   # 文件的普通/可读性已在上面校验，这里不再用循环退出码判断读入错误
  [ "$bad" -eq 0 ] || die "路由文件 ${f} 有 ${bad} 行格式不正确，未做任何修改（每行格式: <网段> <网关>）"
  [ "${#nets[@]}" -gt 0 ] || die "路由文件 ${f} 没有可应用的路由"

  need_root
  local i
  for (( i=1; i <= ${#nets[@]}; i++ )); do
    do_route_add "${nets[i]}" "${gateways[i]}" "" 1 || rc=1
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
# True if $1 contains $2 as a full token (not a prefix of a longer path).
ss_args_has() {
  local args=$1 token=$2
  [[ $args == "$token" || $args == "$token "* || $args == *" $token" || $args == *" $token "* ]]
}

# 只认当前用户、进程名匹配且启动参数包含正确配置和 PID 文件的实例；状态查询不改动 PID 文件。
ss_owned() {
  local pid=$1 info owner name args
  [[ $pid =~ ^[1-9][0-9]{0,8}$ && $pid != 1 ]] || return 1
  info=$(ps -ww -p "$pid" -o uid=,ucomm=,command= 2>/dev/null) || return 1
  read -r owner name args <<<"$info"
  [[ $owner == "$EUID" && $name == "${SS_PROC_NAME[1,15]}" ]] || return 1
  if (( ${#SS_PROC_NAME} > 15 )); then
    [[ $args == "$SS_BIN "* || $args == "$SS_PROC_NAME "* || ${args%% *} == */"$SS_PROC_NAME" ]] || return 1
  fi
  ss_args_has "$args" "-c $SS_CFG" || ss_args_has "$args" "-c$SS_CFG" || return 1
  ss_args_has "$args" "--daemonize-pid $SS_PID_FILE"
}

ss_pid() {
  local pid
  [[ -f $SS_PID_FILE && ! -L $SS_PID_FILE ]] || return 1
  pid=$(<"$SS_PID_FILE") || return 1
  ss_owned "$pid" || return 1
  print -r -- "$pid"
}

# 一次加锁覆盖 restart 的两个步骤。子 shell 退出自动释放锁，不删除锁文件。
# 失败用 return 1（不要 die）：此函数本身是子 shell，die 只会结束子 shell。
ss_locked() (
  local lock="${SS_PID_FILE}.lock" fd
  ( umask 077; mkdir -p "$(dirname "$SS_PID_FILE")" ) || { echo "错误: 无法创建 PID 目录" >&2; return 1; }
  zmodload zsh/system || { echo "错误: 无法加载 zsh/system" >&2; return 1; }
  ( umask 077; : >>"$lock" ) || { echo "错误: 无法打开锁文件: $lock" >&2; return 1; }
  zsystem flock -t 10 -f fd "$lock" || { echo "错误: 无法获取 ss 操作锁，请稍后重试" >&2; return 1; }
  [[ ! -L $SS_PID_FILE ]] || { echo "错误: PID 文件不能是符号链接" >&2; return 1; }
  "ss_cmd_$1"
)

# PID 文件丢失时，只重新关联完全匹配的实例。同名的其他客户端保持原样。
# 传入 readonly 时仅查询不回写 PID 文件（供 status 使用）。
ss_find() {
  local mode=${1:-} pid candidate candidates rc
  if pid=$(ss_pid); then print -r -- "$pid"; return 0; fi
  candidates=$(pgrep -x "${SS_PROC_NAME[1,15]}")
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
# 优先一次 python3 解析；否则用 plutil。读不出来时不输出（端口照常显示，只是不带类型）
# 注意：仅支持标准 JSON，JSON 注释会导致解析失败，不影响代理功能，仅无法显示端口类型
ss_local_protos() {
  local n i proto addr port
  [ -r "$SS_CFG" ] || return 0
  if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(2)

def emit(addr, port, proto):
    if port is None or port == "":
        return
    proto = proto or "socks"
    addr = "" if addr is None else addr
    print("%s:%s %s" % (addr, port, proto))

locs = d.get("locals")
if isinstance(locs, list):
    for item in locs:
        if isinstance(item, dict):
            emit(item.get("local_address", ""), item.get("local_port"), item.get("protocol"))
elif "local_port" in d:
    emit(d.get("local_address", ""), d.get("local_port"), d.get("protocol"))
' "$SS_CFG" && return 0
  fi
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
  lsof -nP -Fpn -a -p "$1" -iTCP -sTCP:LISTEN 2>/dev/null \
    | awk -v map="$map" '
        BEGIN {
          n = split(map, rows, ";")
          for (i = 1; i <= n; i++) {
            if (split(rows[i], f, " ") < 2) continue
            full[f[1]] = f[2]; p = f[1]; sub(/.*:/, "", p); byport[p] = f[2]
          }
        }
        /^n/ {
          a = substr($0, 2); p = a; sub(/.*:/, "", p); sub(/[^0-9].*$/, "", p)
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
    # TERM/KILL 两阶段都等待满 ticks（3 秒），与帮助文档描述的等待时长保持一致，
    # 避免 KILL 阶段实际只等 1 秒就被判定为失败。
    for (( i=0; i<ticks; i++ )); do
      kill -0 "$pid" 2>/dev/null || return 0
      sleep 0.1
    done
  done
  return 1
}

ss_cmd_status() {
  local pid ports rc
  if pid=$(ss_find readonly); then
    ports=$(ss_ports "$pid")
    # status 是只读报告，正常输出统一走 stdout；错误信息才走 stderr
    echo "rust ss client 运行中 [$pid] ✅"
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
  local pid i ports have_lsof=1 seen="" leftover=""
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
  local ss_err_file ss_err=""
  ss_err_file=$(mktemp "${TMPDIR:-/tmp}/nwx_ss_start.XXXXXX") || die "无法创建临时文件"
  # 日志由 sslocal 自身的配置(按日期命名)决定，nwx 不再额外指定或创建日志文件；
  # 重定向到临时文件而非 $(...)，避免守护进程未关闭继承的管道 FD 导致永久阻塞。
  if ! "$SS_BIN" -c "$SS_CFG" --daemonize-pid "$SS_PID_FILE" >"$ss_err_file" 2>&1; then
    ss_err=$(<"$ss_err_file")
    rm -f "$ss_err_file"
    die "$SS_PROC_NAME 启动失败: $ss_err"
  fi
  rm -f "$ss_err_file"

  # 守护进程写 pid 文件和监听端口有延迟，最多等 10 秒
  pid=""; i=0
  while [ $i -lt 100 ]; do
    if pid=$(ss_pid); then
      seen=$pid
      if (( have_lsof )); then
        lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN >/dev/null 2>&1 && break
      else
        kill -0 "$pid" 2>/dev/null && break
      fi
    elif [[ -n $seen ]] && ! kill -0 "$seen" 2>/dev/null; then
      break
    fi
    pid=""; sleep 0.1; i=$((i+1))
  done
  if [ -z "$pid" ]; then
    leftover=$seen
    if [ -z "$leftover" ] && [[ -f $SS_PID_FILE && ! -L $SS_PID_FILE ]]; then
      leftover=$(<"$SS_PID_FILE") || leftover=""
    fi
    if [[ -n $leftover ]]; then
      kill_gracefully "$leftover" || true
    fi
    rm -f "$SS_PID_FILE" 2>/dev/null || true
    if (( have_lsof )); then
      die "启动后未检测到本实例的 TCP 监听，请检查配置: $SS_CFG"
    else
      die "启动后未找到匹配进程，请检查配置: $SS_CFG"
    fi
  fi

  # start 是“改写状态”的命令，确认信息统一走 stderr，stdout 保持干净
  ok "rust ss client 启动成功 [$pid] ✅"
  if (( have_lsof )); then
    ports=$(ss_ports "$pid")
    [ -n "$ports" ] && echo "  监听: $ports" >&2
  fi
  return 0
}

ss_cmd_stop() {
  local pid
  if pid=$(ss_find); then
    :
  elif (( $? == 1 )); then
    msg "rust ss client 未启动 ❌"
    return 0
  else
    msg "无法确定当前 ss 实例"; return 1
  fi
  if ! kill_gracefully "$pid"; then
    echo "rust ss client 未能停止 [$pid] ❌" >&2
    return 1
  fi
  rm -f "$SS_PID_FILE" || return 1
  ok "rust ss client 已停止 [$pid] ✅"
}

ss_cmd_restart() { ss_cmd_stop || return $?; ss_cmd_start; }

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
  local kind_given=0
  P_KIND=all; P_IFACE=""; P_IFACE_GIVEN=0; P_HOST=""; P_PORT=""; P_HELP=0
  while [ $# -gt 0 ]; do
    case $1 in
      -i|--iface) [ $# -ge 2 ] || die "$1 需要指定网卡"; P_IFACE=$2; P_IFACE_GIVEN=1; shift 2 ;;
      -H|--host)  [ $# -ge 2 ] || die "$1 需要指定主机"; P_HOST=$2; shift 2 ;;
      -P|--port)  [ $# -ge 2 ] || die "$1 需要指定端口"; P_PORT=$2; shift 2 ;;
      -h|--help)  P_HELP=1; shift ;;
      socks|http|https|all)
        (( kind_given )) && die "代理类型只能指定一次（已指定 $P_KIND，又指定了 $1）"
        P_KIND=$1; kind_given=1; shift ;;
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
  nwx_load_service_order || die "无法读取网络服务信息，请检查 networksetup 是否可用"
  svc=$(iface_service_name "$1") || die "无法读取网络服务信息，请检查 networksetup 是否可用"
  [ -n "$svc" ] || die "找不到网卡(网络服务): $1（运行 nwx iface 查看全部网卡，用 -i 指定）"
  print -r -- "$svc"
}

# One networksetup GET; prints Enabled|Server|Port
gui_proxy_tuple() {
  local output
  gui_flags "$1"
  output=$(LC_ALL=C networksetup "$G_GET" "$2" 2>/dev/null) || return 1
  printf '%s\n' "$output" | awk -F': ' '$1=="Enabled"{e=$2} $1=="Server"{s=$2} $1=="Port"{p=$2} END{print e "|" s "|" p}'
}

gui_set_one() {
  local kind=$1 svc=$2 host port=$4 en=${5:-} server=${6:-} cur_port=${7:-} info
  host=$(plain_host "$3")
  if [ -z "$en" ]; then
    info=$(gui_proxy_tuple "$kind" "$svc") || {
      echo "读取 $kind 系统代理状态失败 [$svc] ❌" >&2
      return 1
    }
    IFS='|' read -r en server cur_port <<<"$info"
  fi
  if [ "$en" = "Yes" ] && [ "$server" = "$host" ] && [ "$cur_port" = "$port" ]; then
    msg "网卡 [$svc] 的 $kind 系统代理已是 [$host:$port] ✅"
    return 0
  fi
  gui_flags "$kind"
  # 第四个参数是 authenticated，不是开关；此命令会打开代理。
  if networksetup "$G_SET" "$svc" "$host" "$port" off; then
    ok "已设置网卡 [$svc] 的 $kind 系统代理 [$host:$port] ✅"
  else
    echo "设置 $kind 系统代理失败 ❌" >&2; return 1
  fi
}

gui_restore_one() {
  local kind=$1 svc=$2 enabled=$3 host=$4 port=$5
  gui_flags "$kind"
  # G_SET 总会打开代理，第四个参数是 authenticated。
  # 原配置有非空 host 时先写回 host/port（关认证），原来若是关的再 G_STATE off；
  # 原配置从未设置过（host 为空）时直接关闭代理状态，避免把空 host 传给 G_SET。
  if [ -n "$host" ]; then
    networksetup "$G_SET" "$svc" "$host" "$port" off || return 1
  fi
  if [ "$enabled" != Yes ]; then
    networksetup "$G_STATE" "$svc" off || return 1
  fi
  return 0
}

gui_unset_one() {
  local kind=$1 svc=$2 ok=0 enabled info
  info=$(gui_proxy_tuple "$kind" "$svc") || {
    echo "  [$svc] 无法读取系统代理 [$kind] 状态，未执行关闭 ❌" >&2
    return 1
  }
  IFS='|' read -r enabled _ _ <<<"$info"
  if [ "$enabled" != Yes ]; then
    msg "  [$svc] 系统代理 [$kind] 未设置，无需关闭"
    return 0
  fi
  # Preserve the user's configured server and port. Setting Empty first can
  # re-enable the proxy and can also destroy a configuration unrelated to nwx.
  gui_flags "$kind"
  if networksetup "$G_STATE" "$svc" off >/dev/null 2>&1; then
    ok=1
  fi
  if [ "$ok" -eq 1 ]; then
    ok "  [$svc] 系统代理 [$kind] 已取消 ✅"
    return 0
  else
    echo "  [$svc] 系统代理 [$kind] 取消失败 ❌" >&2
    return 1
  fi
}

# 单张网卡的关闭情况简要报告：逐个代理类型关闭（保留绕过域名）
gui_off_brief() {
  local svc=$1 note=$2 k rc=0
  msg "[$svc]$note"
  for k in ${(z)$(kinds_of "$P_KIND")}; do gui_unset_one "$k" "$svc" || rc=1; done
  # Bypass domains are shared service configuration and may belong to PAC or
  # other proxy settings. Keep them when turning nwx proxies off.
  return $rc
}

sys_cmd_on() {
  local k host port rc=0 set_ok=1 touched=0 info enabled server current_port i existing_out
  parse_proxy_args "$@"
  [ "$P_HELP" = 1 ] && { help_sys; exit 0; }
  require_macos
  nwx_load_service_order || die "无法读取网络服务信息，请检查 networksetup 是否可用"
  if [ "$P_IFACE_GIVEN" = 1 ]; then
    P_IFACE=$(resolve_iface_service "$P_IFACE") || exit 1
  else
    gui_load_all_services || die "无法读取网络服务列表或确定默认网卡"
    P_IFACE=$(default_iface) || die "无法读取网络服务列表或确定默认网卡"
  fi
  ensure_ss_running || return $?
  # 先验证所有代理参数合法并读取当前代理状态与绕过域名，再开始修改，避免无谓回滚
  local -a set_hosts=() set_ports=() set_kinds=()
  local -a old_enabled=() old_servers=() old_ports=()
  for k in ${(z)$(kinds_of "$P_KIND")}; do
    host=$(plain_host "${P_HOST:-$(kind_host "$k")}"); port=${P_PORT:-$(kind_port "$k")}
    valid_host "$host" || die "主机格式不正确: $host"
    valid_port "$port" || die "端口格式不正确: $port"
    info=$(gui_proxy_tuple "$k" "$P_IFACE") || die "读取 $k 系统代理状态失败 [$P_IFACE]，未修改任何代理"
    IFS='|' read -r enabled server current_port <<<"$info"
    [[ $enabled == Yes || $enabled == No ]] && [[ $current_port =~ ^[0-9]+$ ]] || die "无法解析 $k 系统代理状态 [$P_IFACE]，未修改任何代理"
    set_kinds+=("$k"); set_hosts+=("$host"); set_ports+=("$port")
    old_enabled+=("$enabled"); old_servers+=("$server"); old_ports+=("$current_port")
  done
  # 读取失败时绝不能继续写默认列表，否则可能覆盖用户已有的绕过域名。
  existing_out=$(LC_ALL=C networksetup -getproxybypassdomains "$P_IFACE" 2>/dev/null) || \
    die "读取网卡 [$P_IFACE] 的现有绕过域名失败，未修改任何代理 ❌"
  # 逐个设置代理；任一项失败立即停止并仅回滚已触及的项
  for ((i=1; i<=${#set_kinds[@]}; i++)); do
    touched=$i
    if ! gui_set_one "${set_kinds[i]}" "$P_IFACE" "${set_hosts[i]}" "${set_ports[i]}" \
        "${old_enabled[i]}" "${old_servers[i]}" "${old_ports[i]}"; then
      rc=1; set_ok=0; break
    fi
  done
  if [ "$set_ok" -eq 0 ]; then
    for ((i=1; i<=touched; i++)); do
      gui_restore_one "${set_kinds[i]}" "$P_IFACE" "${old_enabled[i]}" "${old_servers[i]}" "${old_ports[i]}" || msg "回滚 ${set_kinds[i]} 系统代理失败 [$P_IFACE]"
    done
    msg "系统代理设置失败，已尝试恢复操作前状态 ❌"
    return 1
  fi
  # 所有代理都设置成功后再更新绕过域名
  local -a merged_bypass=()
  local d
  # 用小写键做去重判断（大小写不敏感），但保留原始大小写写回列表，
  # 避免 *.Local 和 *.local 这类只有大小写不同的域名被当成两条不同记录各自保留。
  local -A seen_bypass=()
  local dl
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    [[ $d == *"aren't any"* ]] && continue
    dl=${d:l}
    [[ -n ${seen_bypass[$dl]:-} ]] && continue
    seen_bypass[$dl]=1
    merged_bypass+=("$d")
  done <<<"$existing_out"
  for d in "${BYPASS_DOMAINS[@]}"; do
    dl=${d:l}
    [[ -n ${seen_bypass[$dl]:-} ]] && continue
    seen_bypass[$dl]=1
    merged_bypass+=("$d")
  done
  if networksetup -setproxybypassdomains "$P_IFACE" "${merged_bypass[@]}"; then
    ok "已设置绕过域名 (${#merged_bypass[@]} 条) ✅"
  else
    msg "设置网卡 [$P_IFACE] 的绕过域名失败 ❌"
    rc=1
    for ((i=1; i<=${#set_kinds[@]}; i++)); do
      gui_restore_one "${set_kinds[i]}" "$P_IFACE" "${old_enabled[i]}" "${old_servers[i]}" "${old_ports[i]}" || msg "回滚 ${set_kinds[i]} 系统代理失败 [$P_IFACE]"
    done
  fi
  return $rc
}

sys_cmd_off() {
  local rc=0
  parse_proxy_args "$@"
  [ "$P_HELP" = 1 ] && { help_sys; exit 0; }
  [ -z "$P_HOST$P_PORT" ] || die "off 不需要 -H/-P"
  require_macos
  if [ "$P_IFACE_GIVEN" = 1 ]; then
    P_IFACE=$(resolve_iface_service "$P_IFACE") || exit 1
    gui_off_brief "$P_IFACE" "" </dev/null || rc=1
  else
    gui_for_each_service "未关闭任何系统代理" gui_off_brief || rc=1
  fi
  return $rc
}

# 遍历全部网络服务（顺序与 nwx iface 一致：默认网卡排第一，其余保持系统顺序）
# 并附带 " (已禁用)" / " (默认)" 标签，逐个调用 callback "$svc" "$note" [extra_args...]
gui_for_each_service() {
  local err_suffix=$1 fn=$2
  shift 2
  local ordered line svc note is_first=1 rc=0
  gui_load_all_services || { msg "无法读取网络服务列表${err_suffix:+，${err_suffix}} ❌"; return 1; }
  nwx_load_service_order || { msg "无法读取网络服务顺序${err_suffix:+，${err_suffix}} ❌"; return 1; }
  ordered=$(default_iface_from_list "$NWX_ALL_SERVICES_CACHE" order) || { msg "网络服务列表为空${err_suffix:+，${err_suffix}} ❌"; return 1; }
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    svc=${line#\*}; note=""
    if [ "$svc" != "$line" ]; then note=" (已禁用)"; fi
    if [ "$is_first" = 1 ]; then
      note="$note (默认)"
      is_first=0
    fi
    "$fn" "$svc" "$note" "$@" </dev/null || rc=1
  done <<<"$ordered"
  return $rc
}

# 加载所有网络服务到缓存变量（去掉首行说明）；被禁用的服务名称前带 *。
# 必须在当前 shell 中调用（不要放在 $(...) 中）才能保留缓存。
typeset -g NWX_ALL_SERVICES_CACHE=""
gui_load_all_services() {
  if [ -z "$NWX_ALL_SERVICES_CACHE" ]; then
    local output
    output=$(LC_ALL=C networksetup -listallnetworkservices 2>/dev/null) || return 1
    NWX_ALL_SERVICES_CACHE=$(printf '%s\n' "$output" | sed '1d')
  fi
  return 0
}

# 默认只返回服务名；order 模式按与 list 相同的顺序输出原始服务行；list 模式用同一次检测结果展示所有服务，不改变系统服务顺序。
default_iface_from_list() {
  local list=$1 mode=${2:-name} pairs routes active links
  nwx_load_service_order || return 1
  pairs=$(printf '%s\n' "$NWX_SERVICE_ORDER_CACHE" | service_order_pairs)
  routes=$({
    LC_ALL=C route -n get default 2>/dev/null
    LC_ALL=C route -n get -inet6 default 2>/dev/null
  } | awk '$1 == "interface:" {print $2}')
  # VPN 的默认路由可能指向 utun；按系统给出的活动接口顺序寻找可配置的底层服务。
  active=$(LC_ALL=C scutil --nwi 2>/dev/null | awk '/^Network interfaces:/ {for (i=3;i<=NF;i++) print $i}')
  links=$(LC_ALL=C ifconfig -a 2>/dev/null | awk '
    /^[^[:space:]]+:/ {dev=$1; sub(/:$/, "", dev)}
    $1=="status:" && $2=="active" {print dev}')

  # 同级按原服务顺序选择；无连接时取第一项未禁用的服务，全部禁用时沿用原回退行为。
  NWX_PAIRS="$pairs" NWX_ROUTES="$routes" NWX_ACTIVE="$active" NWX_LINKS="$links" awk -v mode="$mode" '
    BEGIN {
      n=split(ENVIRON["NWX_PAIRS"], rows, "\n")
      for (i=1;i<=n;i++) {
        split(rows[i], pair, "\t")
        device[pair[1]]=pair[2]
      }
      n=split(ENVIRON["NWX_ROUTES"] "\n" ENVIRON["NWX_ACTIVE"], candidates, "\n")
      for (i=1;i<=n;i++) {
        d=candidates[i]
        if (d!="" && d !~ /^utun[0-9]+$/ && !(d in rank)) rank[d]=i
      }
      count=split(ENVIRON["NWX_LINKS"], candidates, "\n")
      for (i=1;i<=count;i++) if (candidates[i]!="") linked[candidates[i]]=1
    }
    NF {
      total++
      raw[total]=$0
      disabled[total]=sub(/^\*/, "")
      name[total]=$0
      d=device[$0]
      score=(d in rank) ? rank[d] : (d in linked) ? n+1 : n+2
      state[total]=disabled[total] ? "已禁用" : score<=n+1 ? "已连接" : "未连接"
      if (disabled[total]) score=n+3
      if (!best || score<lowest) {best=total; lowest=score}
    }
    function show(i, d) {
      d=device[name[i]]
      printf "  %-24s %-10s %s%s\n", name[i], (d ? d : "-"), state[i], (i==best ? "（默认）" : "")
    }
    END {
      if (!best) exit 1
      if (mode=="name") {print name[best]; exit}
      if (mode=="order") {
        print raw[best]
        for (i=1;i<=total;i++) if (i!=best) print raw[i]
        exit
      }
      print "  网络服务                 设备名     状态"
      show(best)
      for (i=1;i<=total;i++) if (i!=best) show(i)
      print "\n当前默认网卡（sys-proxy on 不带 -i 时使用）: " name[best]
    }' <<<"$list"
}

default_iface() {
  gui_load_all_services || return 1
  nwx_load_service_order || return 1
  default_iface_from_list "$NWX_ALL_SERVICES_CACHE"
}

# 单张网卡的详细状态
gui_status_detail() {
  local svc=$1 k info en server port rc=0
  for k in ${(z)$(kinds_of "$P_KIND")}; do
    info=$(gui_proxy_tuple "$k" "$svc") || { echo "[$svc] 系统代理 [$k] 状态读取失败 ❌" >&2; rc=1; continue; }
    IFS='|' read -r en server port <<<"$info"
    if [ "$en" = Yes ]; then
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
    info=$(gui_proxy_tuple "$k" "$svc") || {
      printf '  [%s] 系统代理 [%s] 状态读取失败 ❌\n' "$svc" "$k" >&2
      rc=1
      continue
    }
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
  gui_for_each_service "" gui_status_brief "$P_KIND"
}

iface_set_disable_until_needed() {
  local target=$1 want=$2 service device output
  local want_zh="开启"
  [ "$want" = off ] && want_zh="关闭"
  require_macos
  nwx_load_service_order || die "无法读取网络服务信息"
  service=$(iface_service_name "$target") || die "无法读取网络服务信息"
  [ -n "$service" ] || die "找不到网络服务 \"$target\"；运行 nwx iface 查看网络服务名"
  device=$(iface_device "$service") || exit 1
  command -v scutil >/dev/null 2>&1 || die "找不到 scutil，无法修改网络接口选项"
  output=$(LC_ALL=C scutil --disable-until-needed "$device" 2>&1) || die "$output"
  if [[ $output == *" is $want" ]]; then
    msg "[$service] 的“需要时才启用”选项已${want_zh}，无需调整"
  elif [[ $output == *" is on" || $output == *" is off" ]]; then
    need_root
    output=$(LC_ALL=C scutil --disable-until-needed "$device" "$want" 2>&1) || die "$output"
    ok "已${want_zh} [$service] 的“需要时才启用”选项"
  else
    die "无法确认 [$service] 的选项状态: $output"
  fi
}

cmd_iface() {
  local sub=${1:-list} service target
  if [ $# -gt 0 ]; then shift; fi
  case $sub in
    list|ls|help|-h|--help)
      [ $# -eq 0 ] || die "用法: nwx iface [first <网卡> | disable-unless-needed <网卡> | enable-when-needed <网卡>]"
      if [ "$sub" = help ] || [ "$sub" = -h ] || [ "$sub" = --help ]; then
        help_iface
        return 0
      fi
      require_macos
      gui_load_all_services || die "无法读取网络服务列表"
      nwx_load_service_order || die "无法读取网络服务信息"
      default_iface_from_list "$NWX_ALL_SERVICES_CACHE" list || die "无法确定默认网卡"
      ;;
    first|move-first)
      [ $# -eq 1 ] || die "用法: nwx iface first <网卡>"
      require_macos
      target=$1
      nwx_load_service_order || die "无法读取网络服务信息"
      service=$(iface_service_name "$target") || die "无法读取网络服务信息"
      [ -n "$service" ] || die "找不到网络服务或设备 \"$target\"；运行 nwx iface 查看网络服务名"
      gui_load_all_services || die "无法读取网络服务列表"
      local -a services=()
      local svc_line
      while IFS= read -r svc_line; do
        [ -n "$svc_line" ] || continue
        services+=("${svc_line#\*}")
      done <<<"$NWX_ALL_SERVICES_CACHE"
      local -a ordered=("$service")
      local item
      for item in "${services[@]}"; do
        [ "$item" = "$service" ] || ordered+=("$item")
      done
      if [ "${services[1]:-}" = "$service" ]; then
        msg "网络服务 [$service] 已在第一位，无需调整"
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
      iface_set_disable_until_needed "$1" on
      ;;
    enable-when-needed)
      [ $# -eq 1 ] || die "用法: nwx iface enable-when-needed <网卡>"
      iface_set_disable_until_needed "$1" off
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
  local k v host port url_host_value merged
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
  # 合并 no_proxy / NO_PROXY：分别保留各自原有条目并追加缺失的本地网段（去重）。
  # Keep independent snapshots so off can restore unset, empty, and distinct values.
  if [ "$(env_value __NWX_NO_PROXY_ACTIVE)" != 1 ]; then
    printf 'export __NWX_NO_PROXY_LOWER_SET=%q\n' "${no_proxy+x}"
    printf 'export __NWX_NO_PROXY_LOWER=%q\n' "${no_proxy-}"
    printf 'export __NWX_NO_PROXY_UPPER_SET=%q\n' "${NO_PROXY+x}"
    printf 'export __NWX_NO_PROXY_UPPER=%q\n' "${NO_PROXY-}"
    printf 'export __NWX_NO_PROXY_ACTIVE=1\n'
  fi
  local np_var cur_np need_append required_part p
  local -a cur_parts=() norm_parts=()
  for np_var in no_proxy NO_PROXY; do
    cur_np=$(env_value "$np_var")
    if [ -n "$cur_np" ]; then
      need_append=0
      cur_parts=( ${(s:,:)cur_np} )
      norm_parts=()
      for p in "${cur_parts[@]}"; do
        while [[ $p == [[:space:]]* ]]; do p=${p#?}; done
        while [[ $p == *[[:space:]] ]]; do p=${p%?}; done
        [ -n "$p" ] && norm_parts+=("$p")
      done
      merged="$cur_np"
      while [[ $merged == *[,[:space:]] ]]; do merged=${merged%?}; done
      for required_part in ${(s:,:)TERM_NO_PROXY}; do
        if ! (( ${norm_parts[(Ie)$required_part]} )); then
          need_append=1
          merged="${merged:+$merged,}$required_part"
        fi
      done
      if (( need_append )); then
        printf 'export %s=%q\n' "$np_var" "$merged"
        ok "终端代理 [$np_var] 已合并本地网段 ✅"
      fi
    else
      printf 'export %s=%q\n' "$np_var" "$TERM_NO_PROXY"
      ok "终端代理 [$np_var] 已补充本地网段 ✅"
    fi
  done
}

term_cmd_off() {
  local k v other_k any_remaining=0 snapshot was_set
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
    if [ "$(env_value __NWX_NO_PROXY_ACTIVE)" = 1 ]; then
      for v in no_proxy NO_PROXY; do
        if [ "$v" = no_proxy ]; then
          was_set=$(env_value __NWX_NO_PROXY_LOWER_SET)
          snapshot=$(env_value __NWX_NO_PROXY_LOWER)
        else
          was_set=$(env_value __NWX_NO_PROXY_UPPER_SET)
          snapshot=$(env_value __NWX_NO_PROXY_UPPER)
        fi
        if [ "$was_set" = x ]; then
          printf 'export %s=%q\n' "$v" "$snapshot"
        else
          printf 'unset %s\n' "$v"
        fi
      done
      printf 'unset __NWX_NO_PROXY_ACTIVE __NWX_NO_PROXY_LOWER_SET __NWX_NO_PROXY_LOWER __NWX_NO_PROXY_UPPER_SET __NWX_NO_PROXY_UPPER\n'
      msg "已取消 nwx 合并的本地网段，no_proxy/NO_PROXY 已恢复原值 ✅"
    else
      for v in no_proxy NO_PROXY; do
        if [ "$(env_value "$v")" = "$TERM_NO_PROXY" ]; then
          printf '[[ "${%s:-}" == %q ]] && unset %s\n' "$v" "$TERM_NO_PROXY" "$v"
          msg "已取消 nwx 设置的 [$v] ✅"
        fi
      done
    fi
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
    for v in ${(z)T_VARS}; do
      value=$(env_value "$v")
      if [ -n "$value" ]; then
        print -r -- "终端代理 [$v] 已设置: $value ✅"
      else
        print -r -- "终端代理 [$v] 未设置 ❌"
      fi
    done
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
  local k v rc=0 ss_rc route_out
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
    gui_for_each_service "" gui_status_brief all || rc=1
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
  if route_out=$(LC_ALL=C netstat -rn -f inet); then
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
  print -r -- "${dir}/$(basename "$p")"
}

cmd_install() {
  local real target dir rcname
  [ $# -eq 0 ] || die "用法: nwx install"
  real=$(resolve_path "$SELF") || die "无法解析脚本路径: ${SELF}"
  target=$INSTALL_PATH
  dir=$(dirname "$target")

  [ -x "$real" ] || chmod +x "$real" || die "无法给 ${real} 添加执行权限"
  mkdir -p "$dir" || die "无法创建目录: ${dir}"

  # install 属于“改写状态”的命令，确认与提示统一走 stderr，stdout 保持干净
  if [ -L "$target" ]; then
    if [ "$(resolve_path "$target")" = "$real" ]; then
      msg "已安装，无需重复执行: ${target} -> ${real}"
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
      msg
      msg "注意: ${dir} 不在 PATH 中，请在 ${rcname} 加入下面一行，然后重新打开终端:"
      msg "    export PATH=\"${dir}:\$PATH\""
      ;;
  esac

  # 旧版是复制安装到 /usr/local/bin，不会随脚本更新，还可能遮住新的软链接
  if [ "/usr/local/bin/nwx" != "$target" ] && [ -e /usr/local/bin/nwx ]; then
    msg
    msg "发现旧版安装 /usr/local/bin/nwx（复制版），建议删除，避免遮住新的软链接:"
    msg "    sudo rm /usr/local/bin/nwx"
  fi

  msg
  msg "使用终端代理 (nwx term-proxy on/off) 还需要启用 shell 集成，见: nwx help term-proxy"
}

cmd_uninstall() {
  [ $# -eq 0 ] || die "用法: nwx uninstall"
  if [ -L "$INSTALL_PATH" ]; then
    rm -f "$INSTALL_PATH" && ok "已删除软链接: ${INSTALL_PATH}（脚本源文件未动）"
  elif [ -e "$INSTALL_PATH" ]; then
    die "${INSTALL_PATH} 不是软链接，未删除"
  else
    msg "未安装: ${INSTALL_PATH}"
  fi
}

# ======================== 帮助 ========================
help_main() {
  cat <<EOF
nwx $VERSION - 网络工具统一入口

用法: nwx <命令> [子命令] [参数]

命令:
  route <子命令>     静态路由管理（add / delete / list / check / default / apply）
  ss <子命令>        Shadowsocks(rust) 客户端（start / stop / restart / status）
  sys-proxy          系统代理（on / off / status）
  term-proxy         终端环境变量代理（on / off / status），开关需 shell 集成
  iface [子命令]     列出或调整网络服务（网卡）
  status             总览：ss、系统代理、终端代理、默认路由
  shell-init         输出 shell 集成代码（见 nwx help term-proxy）
  install            在 ${INSTALL_PATH} 创建指向本脚本的软链接（只需一次，无需 sudo）
  uninstall          删除软链接
  version            查看版本号
  help [route|ss|sys-proxy|term-proxy|iface]   查看帮助

示例:
  nwx route add 10.104.0.0/16 -g 10.104.52.254
  nwx ss start
  nwx sys-proxy on           # 系统代理 socks + http + https 全开
  nwx sys-proxy http off     # 只关 http
  nwx term-proxy socks on    # 当前终端设置 ALL_PROXY / all_proxy
  nwx status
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
  default [-g <网关>] [-i <网卡>]      设置 default 网关；省略 -g 时使用 $DEFAULT_INET_GW；可选 -i 限定网卡
  apply -f <文件>                      批量应用路由文件
                                      每行一条: <网段> <网关>（网关不能省略），# 开头为注释

修改路由的命令会自动调用 sudo。
网段写法: 10.104.0.0/16、192.168.1.0/24；不带掩码视为单个主机 (/32)
校验路由是否生效依赖 netstat 的 Flags 列，极少数系统上可能误判；
可用 NWX_SKIP_ROUTE_VERIFY=1 跳过校验，只信任 route 命令自身的返回码。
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

可执行文件: $SS_BIN
配置文件:   $SS_CFG
PID 文件:   $SS_PID_FILE
以上路径在脚本顶部的默认配置中修改，也可用环境变量覆盖：
  NWX_SS_BIN、NWX_SS_CFG、NWX_SS_PID_FILE、NWX_AUTO_START_SS、NWX_SS_STRICT
ss 命令无需 sudo。
EOF
}

help_iface() {
  cat <<'EOF'
用法: nwx iface [子命令] [网卡]

  (无参数)                              列出网络服务、设备名和连接状态，默认网卡置顶显示
  first <网卡>                          将指定网络服务调整到网络服务顺序第一位
  disable-unless-needed <网卡>          开启指定接口的"需要时才启用"(Disable unless needed)
  enable-when-needed <网卡>             关闭指定接口的"需要时才启用"(Disable unless needed)，即始终启用

默认优先选择默认路由对应的网卡，其次选择活动网卡，离线时按网络服务顺序回退。
置顶显示不会更改系统服务顺序。网卡可填网络服务名（例如 "iPhone USB"）或 BSD 设备名（例如 en5）。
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

  on      设置系统代理并合并绕过域名；不带 -i 时使用 nwx iface 显示的默认网卡；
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

