#!/bin/bash
# nginx 生产级部署与运维脚本（Debian 12/13 · Ubuntu 20.04+）
#
#   直接执行，终端里选菜单：   bash install_nginx.sh
#   命令行直连（脚本/自动化）：  bash install_nginx.sh install|repair|doctor|status|uninstall
#
# 只支持 Debian 系（Debian / Ubuntu）。其他发行版会在第 00 步说明原因后退出，
# 不会装到一半再炸。确实要在别的系统上试：FORCE_OS=1 bash install_nginx.sh ...
#
# 运行时统一用 bash install_nginx.sh。用 ./install_nginx.sh 时，若文件被 Windows
# 存成 CRLF，内核会因为 shebang 末尾的 \r 直接报 bad interpreter，脚本自身无法补救。
#
if [ -z "${NGX_LF_OK:-}" ] && [ -f "$0" ] && head -c 8192 "$0" 2>/dev/null | od -An -c | grep -qF '\r'; then printf '\033[33m[提示]\033[0m 检测到 Windows 换行符（CRLF），自动转成 Unix 格式后重新执行\n'; sed -i 's/\r$//' "$0" 2>/dev/null || true; NGX_LF_OK=1 exec bash "$0" "$@" ; fi  # 必须单行，行尾注释用于吞掉 CRLF 的 \r

set -euo pipefail

INTERRUPTED=0
trap 'rc=$?; [ "$INTERRUPTED" = "1" ] && exit 130; printf "\n  \033[31m✗\033[0m \033[31m第 %s 行出错，退出码 %s\033[0m\n" "$LINENO" "$rc" >&2' ERR

# ============================================================
# 可调参数（只改这一段，下面逻辑不用动）
# ============================================================
# 版本通道：stable 跟随官方稳定版 / mainline 跟随主线版 / 直接写版本号锁定
# stable、mainline 会在每次 install 时联网查最新版，官方发了补丁版直接跑到新版
# 环境变量优先于 $BASE/tool.conf，tool.conf 优先于这里的默认值
NGINX_CHANNEL_ENV=${NGINX_CHANNEL:-}
NGINX_MIRROR_ENV=${NGINX_MIRROR:-}
NGINX_CHANNEL=${NGINX_CHANNEL:-stable}
NGINX_MIRROR=${NGINX_MIRROR:-auto}      # auto=测速择优，也可写具体镜像地址
NGINX_FALLBACK_VERSION=1.30.7           # 联网查不到时用这个，保证断网也能装
NGINX_VERSION=$NGINX_FALLBACK_VERSION    # 实际编译目标，由 resolve_nginx_version 覆盖

OPENSSL_VERSION=1.1.1w
ZLIB_VERSION=1.2.13

BUNDLED_OPENSSL=${BUNDLED_OPENSSL:-0}   # 0=系统 OpenSSL 3.x/zlib  1=源码编译 1.1.1w
FORCE_REBUILD=${FORCE_REBUILD:-0}       # 1=install 时强制重新编译
FORCE_CONF=${FORCE_CONF:-0}             # 1=install/repair 时覆盖已有配置

# ------------------------------------------------------------
# 安装路径
# ------------------------------------------------------------
# 默认 /home/nginx，首次安装时会问一次，直接回车就用它。
# 装好之后路径记进 /etc/nginx-tool.conf，systemd 单元的 ExecStart 里也有绝对路径。
# 更新 / 修复 / 卸载靠这两处自动找回安装位置 —— 换过非默认路径也不用记，
# 带上脚本在任何目录跑都能找到。
DEFAULT_BASE=/home/nginx
PATH_CONF=/etc/nginx-tool.conf

# 下面这些都由 resolve_base() → set_dirs() 在运行时填，不要在这里写死：
# 写死的话，非默认路径安装时所有工具类函数都会指向错的地方。
BASE=""
INSTALL_DIR=""
BUILD_DIR=""
LOGS_DIR=""
CONF_DIR=""
CERT_DIR=""
RUN_DIR=""
CACHE_DIR=""
BACKUP_DIR=""
ACME_HOME=""
ACME_SH=""
VHOST_DIR=""
NGINX_BIN=""
TOOL_CONF=""

BASE_INSTALLED=0                        # 1=本机已有安装（resolve_base 判定）
BASE_ORPHAN=0                           # 1=目录里有二进制但没服务/记录，来源不明

NGINX_USER=nginx
SERVICE_FILE=/etc/systemd/system/nginx.service
LOGROTATE_FILE=/etc/logrotate.d/nginx-custom
SYSCTL_FILE=/etc/sysctl.d/99-nginx.conf
LIMITS_FILE=/etc/security/limits.d/nginx.conf
MARKER="managed-by: install_nginx.sh"
CONF_VERSION=3                          # 配置模板版本，升级模板时 +1，安装时自动覆盖旧版

FORCE_OS=${FORCE_OS:-0}                 # 1=跳过发行版检查（未支持的发行版强上，后果自负）

# 发行版探测结果，由 detect_os 填
OS_ID=""; OS_VER=""; OS_NAME=""; OS_LIKE=""; OS_FAMILY=""

# 编译依赖。Debian 与 Ubuntu 的包名完全一致，共用这一份
BUILD_DEPS=(build-essential libpcre2-dev zlib1g-dev libssl-dev libaio-dev
            openssl wget curl aria2 ca-certificates logrotate git cron)

# 用户自己配过的镜像源，认出来就别抢方向盘（换源只针对官方源）
MIRROR_KNOWN='mirrors\.(huaweicloud|aliyun|tencentyun|tencent|ustc|tuna|nju|bfsu|zju|163|sjtug)'
APT_SRC_FILE=""                          # 实际使用的 apt 源文件，由 apt_mirror_rewrite 填
MIRROR_BAK=""                            # 换源前的备份路径，失败时用来回退

# 源码下载源，按顺序尝试。任何一源挂掉都会自动跳下一个，最后一个走官方
# 实测 2026-11 可用：华为云、搜狐、nginx.org；腾讯云/阿里云/清华/中科大没有 nginx 目录
MIRROR_NGINX=(
  "https://mirrors.huaweicloud.com/nginx"
  "https://mirrors.sohu.com/nginx"
  "https://nginx.org/download"
)
# 与 MIRROR_NGINX 一一对应，只用于界面显示
MIRROR_NAMES=("华为云" "搜狐" "官方")
MIRRORS_ORDERED=()                      # 运行时按测速结果排好序，download_sources 用它
MIRROR_OPENSSL=(
  "https://mirrors.huaweicloud.com/openssl/source/old/1.1.1"
  "https://www.openssl.org/source/old/1.1.1"
)
MIRROR_ZLIB=(
  "https://mirrors.huaweicloud.com/zlib"
  "https://zlib.net/fossils"
)
MIRROR_APT=mirrors.huaweicloud.com

# 只有官方页面能区分 stable / mainline，镜像站不提供
VERSION_INDEX_URL=https://nginx.org/en/download.html

N_FAIL=0
N_WARN=0
N_OK=0
REBUILT=0                               # 本次是否重新编译了二进制，决定重启还是重载
PREV_VERSION=""                         # 升级前的旧版本号，重启失败时用于提示回滚

# ============================================================
# 输出与终端
# ============================================================
C_RST=$'\033[0m'
C_BOLD=$'\033[1m'
C_DIM=$'\033[2m'
C_RED=$'\033[31m'
C_GRN=$'\033[32m'
C_YEL=$'\033[33m'
C_CYN=$'\033[36m'
C_GRY=$'\033[90m'
C_WHT=$'\033[0;37m'
C_SEL=$'\033[1;30;46m'       # 选中行：黑字 + 青底
C_TTL=$'\033[1;97m'          # 标题用亮白

# 可见宽度：按 UTF-8 字节流判断。
# 中日韩文字与全角标点（E3..E9、EF 开头）记 2 列，箭头 / 制表符 / 几何图形（E2 开头）
# 和 2 字节字符记 1 列。画框对齐全靠它。
dw() {
  local s i=0 w=0 c1
  s=$(printf '%s' "${1-}" | sed 's/\x1b\[[0-9;]*m//g')
  local -a by=()
  read -r -a by <<< "$(printf '%s' "$s" | od -An -tu1 -v | tr '\n' ' ')"
  local n=${#by[@]}
  while [ "$i" -lt "$n" ]; do
    c1=${by[i]}
    if [ "$c1" -lt 128 ]; then
      w=$((w + 1)); i=$((i + 1))
    elif [ "$c1" -lt 224 ]; then
      w=$((w + 1)); i=$((i + 2))
    elif [ "$c1" -lt 240 ]; then
      if { [ "$c1" -ge 227 ] && [ "$c1" -le 233 ]; } || [ "$c1" -eq 239 ]; then
        w=$((w + 2))
      else
        w=$((w + 1))
      fi
      i=$((i + 3))
    else
      w=$((w + 2)); i=$((i + 4))
    fi
  done
  printf '%s' "$w"
}

# 画横线，$1=宽度
rule() { local i out=""; for ((i = 0; i < ${1:-60}; i++)); do out+="─"; done; printf '%s' "$out"; }

# 方块面板：顶边、内容行、底边，宽度自定，右侧带竖线
panel_top() {
  local w=${1:-62} title=${2:-}
  if [ -n "$title" ]; then
    local tw
    tw=$(dw "$title")
    printf '  %s╭─%s %s%s%s %s%s╮%s\n' "$C_GRY" "$C_RST" "$C_TTL" "$title" "$C_RST" \
      "$C_GRY" "$(rule $((w - tw - 3)))" "$C_RST"
  else
    printf '  %s╭%s╮%s\n' "$C_GRY" "$(rule "$w")" "$C_RST"
  fi
}
panel_line() {
  local plain=${1-} colored=${2-} w=${3:-62} need
  [ -n "$colored" ] || colored=$plain
  need=$(( w - 2 - $(dw "$plain") ))
  [ "$need" -lt 0 ] && need=0
  printf '  %s│%s %s%*s %s│%s\n' "$C_GRY" "$C_RST" "$colored" "$need" "" "$C_GRY" "$C_RST"
}
panel_bot() {
  printf '  %s╰%s╯%s\n' "$C_GRY" "$(rule "${1:-62}")" "$C_RST"
}

# 面板里的一行键值：暗色键补齐到 KVW 列，值竖排对齐
KVW=10
kv() {
  local k=${1-} v=${2-} need
  need=$(( KVW - $(dw "$k") ))
  [ "$need" -lt 2 ] && need=2
  printf '%s%s%s%*s%s' "$C_DIM" "$k" "$C_RST" "$need" "" "$v"
}

# 一次画完整个面板，宽度按最长一行自适应
panel_box() {
  local title=${1-}; shift
  local -a lines=("$@")
  local w=0 l lw tw
  for l in "${lines[@]}"; do
    lw=$(dw "$l")
    [ "$lw" -gt "$w" ] && w=$lw
  done
  tw=$(dw "$title")
  [ "$tw" -gt "$w" ] && w=$tw
  w=$(( w + 3 ))
  panel_top "$w" "$title"
  for l in "${lines[@]}"; do panel_line "$l" "" "$w"; done
  panel_bot "$w"
}

# 流水线步骤标题，自动编号：▎ 01  配置 apt 源
STEP_NO=0
log() {
  STEP_NO=$((STEP_NO + 1))
  printf '\n  %s▎%s %s%02d%s  %s%s%s\n' "$C_CYN" "$C_RST" "$C_DIM" "$STEP_NO" "$C_RST" \
    "$C_BOLD" "$*" "$C_RST"
}

# 页面标题条：左侧色块 + 标题，右侧可选说明，下面一条细线
page_head() {
  local t=${1-} s=${2-} w=58 need
  printf '\n  %s▎%s %s%s%s' "$C_CYN" "$C_RST" "$C_TTL" "$t" "$C_RST"
  if [ -n "$s" ]; then
    need=$(( w - 2 - $(dw "$t") - $(dw "$s") ))
    [ "$need" -lt 1 ] && need=1
    printf '%*s%s%s%s' "$need" "" "$C_DIM" "$s" "$C_RST"
  fi
  printf '\n  %s%s%s\n' "$C_GRY" "$(rule "$w")" "$C_RST"
}

sec() { printf '\n  %s▎%s %s%s%s\n' "$C_CYN" "$C_RST" "$C_BOLD" "$*" "$C_RST"; }

# 收尾的绿色结果行，不占步骤编号
done_msg() { printf '\n  %s✓%s  %s%s%s%s\n' "$C_GRN" "$C_RST" "$C_GRN" "$C_BOLD" "$*" "$C_RST"; }

info() { printf '    %s%s%s\n' "$C_DIM" "$*" "$C_RST"; }

# 选项行 + 说明行：编号亮色、说明暗色，交互流程里统一用这两个
opt() { printf '    %s%s)%s %s\n' "$C_CYN" "${1-}" "$C_RST" "${2-}"; }
dsc() { printf '       %s%s%s\n' "$C_DIM" "$*" "$C_RST"; }
ok()   { printf '  %s✓%s  %s\n' "$C_GRN" "$C_RST" "$*"; N_OK=$((N_OK + 1)); }
warn() { printf '  %s!%s  %s%s%s\n' "$C_YEL" "$C_RST" "$C_YEL" "$*" "$C_RST"; N_WARN=$((N_WARN + 1)); }
fail() { printf '  %s✗%s  %s%s%s\n' "$C_RED" "$C_RST" "$C_RED" "$*" "$C_RST"; N_FAIL=$((N_FAIL + 1)); }
die()  { printf '\n  %s✗ %s%s\n' "$C_RED" "$*" "$C_RST" >&2; exit 1; }

# 长任务转圈：命令输出收进临时文件，失败时回放尾部
spin() {
  local label=$1; shift
  if [ ! -t 1 ]; then
    "$@"
    return $?
  fi
  local logf pid rc=0 i=0 start
  local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
  logf=$(mktemp)
  "$@" >"$logf" 2>&1 </dev/null &
  pid=$!
  start=$SECONDS
  printf '\033[?25l'
  while kill -0 "$pid" 2>/dev/null; do
    printf '\r  %s%s%s  %s%s%s  %s%ss%s\033[K' \
      "$C_CYN" "${frames[i%10]}" "$C_RST" \
      "$C_BOLD" "$label" "$C_RST" \
      "$C_DIM" "$((SECONDS - start))" "$C_RST"
    i=$((i + 1))
    sleep 0.12
  done
  wait "$pid" || rc=$?
  printf '\r\033[K\033[?25h'
  if [ "$rc" -ne 0 ]; then
    printf '  %s✗%s  %s\n' "$C_RED" "$C_RST" "$label"
    tail -n 15 "$logf" | sed 's/^/      /'
    rm -f "$logf"
    return "$rc"
  fi
  printf '  %s✓%s  %s  %s%ss%s\n' "$C_GRN" "$C_RST" "$label" "$C_DIM" "$((SECONDS - start))" "$C_RST"
  rm -f "$logf"
}

# 去掉粘贴/复制带进来的 \r 与首尾空白，避免 Windows 剪贴板污染后续逻辑
trim() { local s=${1-}; s=${s%$'\r'}; printf '%s' "$s" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }

# 中文输入法开着「全角标点」时，/ 打出来是 ／（U+FF0F）。
# 两者在等宽终端里几乎一模一样，用户完全看不出区别，但 shell 的 case /* 不认 ——
# 表现就是「明明打了 /data/nginx，脚本却让我写绝对路径」。
# 2026-12-14 用户在服务器上连输三次都被拒，只能怀疑脚本坏了。
# 所以：路径输入一律先转半角，别让人因为输入法去排查脚本。
# 注意 ~ 的替换要写成 \~，否则赋值语句会把它当成家目录展开。
base_norm_wide() {
  local p=${1-}
  p=${p//／//}      # ／ → /
  p=${p//＼/\\}     # ＼ → \
  p=${p//～/\~}     # ～ → ~
  p=${p//．/.}      # ． → .
  p=${p//　/ }      # 全角空格 → 半角空格（交给 trim 去掉）
  printf '%s' "$p"
}

# ============================================================
# 安装路径解析
# ============================================================
# BASE 以前是写死的常量，现在首次安装可以自己选。既然能改，每次运行就得
# 重新「找回」这次该操作哪一份安装 —— 用户不可能记得装在哪。
#
# 判定顺序（先到先用）：
#   1. 环境变量 NGINX_BASE
#   2. /etc/nginx-tool.conf         —— 安装时写入的固定位置，和 BASE 无关
#   3. systemd 单元的 ExecStart      —— 指向正在运行的二进制，最能反映实情
#   4. 都没有 → 视为未安装，交给首次安装流程去问
#
# 其中 2 和 3 同时存在但不一致时**直接报错退出**，不猜。
# 猜错的后果很严重：漏装一套会和现有的一套抢 80 端口，第二个永远起不来，
# 而且报错要等很久才暴露；卸错一套则是不可逆的。

# 一级目录不允许作为 BASE。卸载里会 rm -rf "$BASE"，
# 路径万一被解析成 /home 这种，一条命令就能删掉整台机器上所有人的家目录。
# 真装在一级目录下（如 /nginx）的可能性为零，直接拒绝不误伤。
base_is_too_shallow() {
  local p=${1-} rest
  p=${p%/}
  rest=${p#/}
  # 返回 0 = 太浅（拒绝），返回 1 = 可以（至少二级）
  # 注意这里的方向很容易写反：/home 是「一级」要拒绝，/home/nginx 是「二级」要放行。
  # 2026-12-11 首次实现时正好写反了，靠单元测试发现
  case "$rest" in
    '')   return 0 ;;   # /            → 根目录，拒绝
    */*)  return 1 ;;   # /home/nginx  → 至少二级，可以
    *)    return 0 ;;   # /home        → 一级目录，拒绝
  esac
}

# 路径合法性：后续有 sed 用 | 作分隔符、大量未加引号的位置，
# 这些字符会直接破坏脚本行为（& 在 sed 里表示「整个匹配内容」，
# 路径里带 & 会被静默替换成别的东西，比报错更难查）
# 刻意写成一条条 if + grep -F：只用 POSIX case 的话要在引号里套转义，
# 可读性和可维护性都很差，反而不如逐类检查清楚
base_chars_ok() {
  local p=${1-}
  case "$p" in *[[:space:]]*) return 1 ;; esac
  case "$p" in *'|'*) return 1 ;; esac
  case "$p" in *'&'*) return 1 ;; esac
  case "$p" in *'$'*) return 1 ;; esac
  case "$p" in *';'*) return 1 ;; esac
  case "$p" in *'"'*) return 1 ;; esac
  case "$p" in *"'"*) return 1 ;; esac
  case "$p" in *'\'*) return 1 ;; esac
  case "$p" in *'`'*) return 1 ;; esac
  return 0
}

# 路径在磁盘上能不能用：父目录存在且可写，或者能 mkdir
base_writable() {
  local p=${1-} probe
  if [ -d "$p" ]; then
    [ -w "$p" ] && return 0
    return 1
  fi
  # 不存在就看最近的已存在祖先是否可写
  probe=$p
  while [ -n "$probe" ] && [ "$probe" != "/" ]; do
    probe=$(dirname -- "$probe")
    if [ -d "$probe" ]; then
      [ -w "$probe" ] && return 0
      return 1
    fi
  done
  return 1
}

# 从 systemd 单元反查安装路径。
# ExecStartPre / ExecStart / ExecReload 都是 $NGINX_BIN，
# 层级是 $BASE/install/sbin/nginx，退三级得到 $BASE。
base_from_service() {
  local bin=""
  [ -f "$SERVICE_FILE" ] || return 1

  bin=$(sed -n 's/^ExecStart=//p' "$SERVICE_FILE" 2>/dev/null | head -1)
  # unit 里可能写成 "..." 或带前缀 ; 去掉
  bin=${bin#\"}; bin=${bin%\"}
  bin=${bin%% *}

  case "$bin" in
    */install/sbin/nginx) ;;
    *) return 1 ;;
  esac
  printf '%s' "${bin%/install/sbin/nginx}"
}

# 读 /etc/nginx-tool.conf 里记录的路径
base_from_path_conf() {
  local v=""
  [ -f "$PATH_CONF" ] || return 1
  v=$(sed -n 's/^BASE=//p' "$PATH_CONF" 2>/dev/null | head -1)
  v=$(trim "$v")
  v=${v#\"}; v=${v%\"}
  v=${v#\'}; v=${v%\'}
  [ -n "$v" ] || return 1
  printf '%s' "$v"
}

# 把 BASE 派生出的一堆路径统一算出来。所有引用 BASE 的地方都依赖它，
# 所以只允许在 resolve_base 之后调用 —— 提前调会拿到空串，行为全错。
set_dirs() {
  INSTALL_DIR=$BASE/install
  BUILD_DIR=$BASE/build
  LOGS_DIR=$BASE/logs
  CONF_DIR=$BASE/conf
  CERT_DIR=$BASE/cert
  RUN_DIR=$BASE/run
  CACHE_DIR=$BASE/cache
  BACKUP_DIR=$BASE/backup
  ACME_HOME=$BASE/acme
  ACME_SH=$ACME_HOME/acme.sh
  VHOST_DIR=$CONF_DIR/conf.d
  NGINX_BIN=$INSTALL_DIR/sbin/nginx
  TOOL_CONF=$BASE/tool.conf
}

# 输出一条致命的不一致说明后退出。
# 这里不复用 die，是因为要把两处路径和解决办法一起显示出来。
base_conflict() {
  local a_label=$1 a_val=$2 b_label=$3 b_val=$4
  printf '\n  %s✗ 安装路径不一致，已停止%s\n' "$C_RED" "$C_RST" >&2
  printf '\n' >&2
  printf '    %s%s%s  %s\n' "$C_DIM" "$a_label" "$C_RST" "$a_val" >&2
  printf '    %s%s%s  %s\n' "$C_DIM" "$b_label" "$C_RST" "$b_val" >&2
  printf '\n' >&2
  printf '    %s本机只能有一个 nginx 安装。两套同时存在会抢 80 端口，%s\n' "$C_DIM" "$C_RST" >&2
  printf '    %s后装的永远起不来，而且报错很久以后才暴露。%s\n' "$C_DIM" "$C_RST" >&2
  printf '\n' >&2
  printf '    %s想装到新路径：先 bash %s uninstall 卸掉现有的一套%s\n' "$C_DIM" "$0" "$C_RST" >&2
  printf '    %s想继续用现有的：去掉 NGINX_BASE，或把它改成 %s%s\n' "$C_DIM" "$a_val" "$C_RST" >&2
  printf '\n' >&2
  exit 1
}

# 判定本次操作的路径，结果写进 BASE。
# 只做判定，不建目录、不写文件 —— 调用方（首次安装）还要先问用户。
resolve_base() {
  local env_base path_base svc_base chosen="" src=""

  # 每次判定前先清零，否则连续调用时上一次的结论会残留
  # （2026-12-11 模拟测试发现：第二次判定会沿用上一次的 ORPHAN 标记）
  BASE_INSTALLED=0
  BASE_ORPHAN=0

  env_base=$(trim "$(base_norm_wide "${NGINX_BASE:-}")")
  path_base=$(base_from_path_conf || true)
  svc_base=$(base_from_service || true)

  # 环境变量最优先，但必须和已有安装对齐
  if [ -n "$env_base" ]; then
    if [ -n "$svc_base" ] && [ "$env_base" != "$svc_base" ]; then
      base_conflict "已安装（systemd）" "$svc_base" "指定（NGINX_BASE）" "$env_base"
    fi
    if [ -n "$path_base" ] && [ "$env_base" != "$path_base" ]; then
      base_conflict "已记录（$PATH_CONF）" "$path_base" "指定（NGINX_BASE）" "$env_base"
    fi
    chosen=$env_base
    src="NGINX_BASE"
  fi

  # 没指定就看记录；记录和 systemd 都要有，且必须一致
  if [ -z "$chosen" ]; then
    if [ -n "$path_base" ] && [ -n "$svc_base" ]; then
      [ "$path_base" = "$svc_base" ] || \
        base_conflict "已记录（$PATH_CONF）" "$path_base" "systemd 单元" "$svc_base"
      chosen=$path_base
      src="记录"
    elif [ -n "$svc_base" ]; then
      # 记录丢了但服务还在跑 —— 以服务为准，稍后补写记录
      chosen=$svc_base
      src="systemd"
    elif [ -n "$path_base" ]; then
      # 有记录但没服务：目录可能还在，也可能用户手动删过 unit
      chosen=$path_base
      src="记录（无服务）"
    fi
  fi

  # 什么都没找到 —— 全新机器，用默认值，等首次安装去问用户
  if [ -z "$chosen" ]; then
    chosen=$DEFAULT_BASE
    src="默认"
    BASE_INSTALLED=0
  elif [ -x "$chosen/install/sbin/nginx" ]; then
    BASE_INSTALLED=1
  else
    BASE_INSTALLED=0
    # 目录有东西但没二进制：可能是别的程序，也可能装坏了。
    # 交给 do_install / do_repair 判断，这里只记一笔
    [ -d "$chosen" ] && BASE_ORPHAN=1 || true
  fi

  BASE=$chosen

  # 合法性校验放在最后，报错时能带上已经判定出的值
  base_chars_ok "$BASE" || die "安装路径含非法字符（ | & \\ 空格 引号 \$ \` ; ）：$BASE"
  case "$BASE" in
    /*) ;;
    *) die "安装路径必须是绝对路径：$BASE" ;;
  esac
  base_is_too_shallow "$BASE" && die "不能装在一级目录下（$BASE），请用 /data/nginx 这类二级路径"
  BASE=${BASE%/}
  [ -n "$BASE" ] || die "安装路径不能为空"

  PATH_SOURCE=$src
  set_dirs
}

# 把路径记下来给下次用。固定写在 /etc 下，与 BASE 无关 ——
# 放 BASE 里就变成「要知道路径才能读路径」，循环了。
write_path_conf() {
  mkdir -p "$(dirname "$PATH_CONF")" 2>/dev/null || true
  cat > "$PATH_CONF" <<EOF
# managed-by: install_nginx.sh
# 本文件记录安装路径，供下次 install / repair / doctor / uninstall 找回。
# 手动改这里之前先确认 systemd 单元的 ExecStart 也一致，否则脚本会拒绝运行。
BASE="$BASE"
EOF
  chmod 644 "$PATH_CONF" 2>/dev/null || true
}

# 首次安装时问一次路径。直接回车就用默认值。
# 非交互环境（管道 / CI）跳过提问，返回值交给调用方判断。
# 设计上的取舍：这里只做「问 + 校验」，不建目录，
# 用户改主意重跑时不会留下半成品。
ask_install_path() {
  local ans path

  if [ ! -t 0 ]; then
    info "非交互环境，安装路径用 $BASE"
    return 0
  fi

  printf '\n'
  sec "安装路径"
  info "nginx 会装在这个目录下（二进制、配置、日志、证书都在里面）"
  info "以后更新/卸载会自动找回这个位置，不用记住"
  echo
  printf '  %s直接回车使用默认值%s\n' "$C_DIM" "$C_RST"
  echo

  while true; do
    printf '    安装路径 [%s%s%s]: ' "$C_CYN" "$DEFAULT_BASE" "$C_RST"
    read -r ans || return 0
    # 先转全角标点再 trim：转完可能多出半角空格，正好一起清掉
    ans=$(trim "$(base_norm_wide "${ans-}")")
    [ -n "$ans" ] || ans=$DEFAULT_BASE

    # 允许结尾带斜杠，统一去掉
    ans=${ans%/}
    path=${ans/#\~/$HOME}

    if ! base_chars_ok "$path"; then
      printf '    %s✗ 路径里不能有空格、引号、反引号、美元符、分号、竖线、与号、反斜杠%s\n' \
        "$C_RED" "$C_RST"
      continue
    fi
    case "$path" in
      /*) ;;
      *)
        # 报错必须把「收到的原文」打出来。只写「请写绝对路径」而用户明明打的是
        # /data/nginx，等于逼人怀疑脚本坏了 —— 2026-12-14 真实踩过这个坑。
        printf '    %s✗ 请写绝对路径，收到的是「%s」%s\n' "$C_RED" "$path" "$C_RST"
        printf '      %s首字符不是半角 /，检查输入法是否开着全角标点%s\n' "$C_DIM" "$C_RST"
        continue ;;
    esac
    if base_is_too_shallow "$path"; then
      printf '    %s✗ 不能直接用一级目录（%s），请换成 /data/nginx 这类%s\n' \
        "$C_RED" "$path" "$C_RST"
      continue
    fi
    if ! base_writable "$path"; then
      printf '    %s✗ 没有写权限：%s%s\n' "$C_RED" "$path" "$C_RST"
      info "换一个位置，或者先 mkdir -p 并 chown 给 root"
      continue
    fi

    # 已存在且非空时提醒一句，避免覆盖别人的目录
    if [ -d "$path" ] && [ -n "$(ls -A "$path" 2>/dev/null || true)" ]; then
      printf '    %s! %s 已存在且不为空%s\n' "$C_YEL" "$path" "$C_RST"
      printf '      确认装在这里请输入 yes（直接回车换一个）: '
      read -r ans2 || return 0
      [ "$(trim "${ans2-}")" = "yes" ] || continue
    fi

    BASE=$path
    break
  done

  BASE=${BASE%/}
  BASE_INSTALLED=0
  PATH_SOURCE="用户选择"
  set_dirs
  echo
  ok "安装路径 $BASE"
}

# 终端收尾：正常结束、Ctrl+C、kill 都要把光标和颜色还原，否则终端会变成无光标
on_exit() {
  printf '\033[?25h\033[0m'
}

on_interrupt() {
  INTERRUPTED=1
  trap - ERR INT TERM
  printf '\033[?25h\033[0m'
  local i
  if [ "${MENU_ACTIVE:-0}" = "1" ]; then
    for ((i = 0; i < ${MENU_LINES:-1}; i++)); do
      printf '\033[K\n'
    done
    MENU_ACTIVE=0
  else
    printf '\033[K\n'
  fi
  printf '  %s已中断%s  %s终端已恢复，未完成的步骤重跑一次即可%s\n' "$C_YEL" "$C_RST" "$C_DIM" "$C_RST"
  printf '\n'
  exit 130
}

trap on_exit EXIT
trap on_interrupt INT TERM

# 读一个按键，返回 up / down / enter / esc / eof / 字符本身
read_key() {
  local k rest
  if ! IFS= read -rsn1 k; then
    echo eof
    return 0
  fi
  if [ "$k" = $'\x1b' ]; then
    if ! IFS= read -rsn2 -t 0.05 rest; then
      echo esc
      return 0
    fi
    case "$rest" in
      '[A'|'OA') echo up ;;
      '[B'|'OB') echo down ;;
      '[C'|'OC') echo right ;;
      '[D'|'OD') echo left ;;
      *) echo esc ;;
    esac
    return 0
  fi
  if [ -z "$k" ]; then
    echo enter
  else
    echo "$k"
  fi
}

# 方向键菜单，选中项下标写入 MENU_RESULT；取消返回非零
#   参数：select_menu "底部提示" "标题|说明" "标题" ...
#   非终端环境（管道/CI）自动退回数字输入
MENU_RESULT=255
MENU_ACTIVE=0
MENU_LINES=0

select_menu() {
  local hint=${1:-}; shift
  local items=("$@")
  local n=${#items[@]}
  local cur=0 i choice key
  local -a labels=() descs=()
  local cw=0 w tmp

  MENU_RESULT=255

  if [ "$n" -eq 0 ]; then
    return 255
  fi

  # 拆 "标题|说明"，同时算出内容区宽度（CJK 按两列算）
  for i in "${!items[@]}"; do
    labels[$i]=${items[$i]%%|*}
    if [ "${items[$i]}" = "${labels[$i]}" ]; then
      descs[$i]=""
      w=$(( 2 + $(dw "${labels[$i]}") ))
    else
      descs[$i]=${items[$i]#*|}
      w=$(( 2 + $(dw "${labels[$i]}") + 3 + $(dw "${descs[$i]}") ))
    fi
    [ "$w" -gt "$cw" ] && cw=$w
  done
  w=$(( cw + 2 ))          # 框内宽度

  if [ ! -t 0 ]; then
    for i in "${!items[@]}"; do
      if [ -n "${descs[$i]}" ]; then
        echo "  $((i + 1))) ${labels[$i]}  ${descs[$i]}"
      else
        echo "  $((i + 1))) ${labels[$i]}"
      fi
    done
    read -r -p "请输入编号: " choice || return 255
    if ! echo "$choice" | grep -qE '^[0-9]+$'; then
      return 255
    fi
    if [ "$choice" -lt 1 ] || [ "$choice" -gt "$n" ]; then
      return 255
    fi
    MENU_RESULT=$((choice - 1))
    return 0
  fi

  local N=$(( n + 2 ))     # 上边框 + 选项 + 下边框
  printf '\033[?25l'
  for ((i = 0; i < N; i++)); do printf '\n'; done
  printf '\033[%dA' "$N"
  MENU_ACTIVE=1
  MENU_LINES=$N

  while true; do
    # 上边框
    printf '\r  %s╭%s╮%s\033[K\n' "$C_GRY" "$(rule "$w")" "$C_RST"
    # 选项：每行拼成一个字符串再整体打印，宽度只算一次，避免各分支算法不一致
    for i in "${!items[@]}"; do
      local plain pad line
      if [ -n "${descs[$i]}" ]; then
        plain="  ${labels[$i]} · ${descs[$i]}"
      else
        plain="  ${labels[$i]}"
      fi
      if [ "$i" -eq "$cur" ]; then
        pad=$(( w - 2 - $(dw "$plain") ))
        [ "$pad" -lt 0 ] && pad=0
        line="${C_SEL} ${plain} $(printf '%*s' "$pad" '')${C_RST}"
      else
        pad=$(( w - 1 - $(dw "$plain") ))
        [ "$pad" -lt 0 ] && pad=0
        if [ -n "${descs[$i]}" ]; then
          line="  ${C_WHT}${labels[$i]}${C_RST} ${C_DIM}· ${descs[$i]}${C_RST} $(printf '%*s' "$pad" '')"
        else
          line="  ${C_WHT}${labels[$i]}${C_RST} $(printf '%*s' "$pad" '')"
        fi
      fi
      printf '\r  %s│%s%s%s│%s\033[K\n' "$C_GRY" "$C_RST" "$line" "$C_GRY" "$C_RST"
    done
    # 下边框，提示文案右对齐嵌在里面
    local hw=0 d
    if [ -n "$hint" ]; then
      hw=$(dw "$hint")
      d=$(( w - hw - 2 ))
      [ "$d" -lt 0 ] && d=0
      printf '\r  %s╰%s%s %s %s╯%s\033[K\n' "$C_GRY" "$(rule "$d")" "$C_RST$C_DIM" "$hint" "$C_GRY" "$C_RST"
    else
      printf '\r  %s╰%s╯%s\033[K\n' "$C_GRY" "$(rule "$w")" "$C_RST"
    fi
    printf '\033[%dA' "$N"

    key=$(read_key)
    case "$key" in
      up)    cur=$(( (cur - 1 + n) % n )) ;;
      down)  cur=$(( (cur + 1) % n )) ;;
      enter)
        menu_leave
        MENU_RESULT=$cur
        return 0
        ;;
      q|Q|eof|esc)
        menu_leave
        return 255
        ;;
      [1-9])
        # 菜单超过 9 项时，"1" 可能想按的是 10/11，等一下看有没有第二位
        if [ "$n" -ge 10 ] && [ "$key" = "1" ]; then
          local k2
          if IFS= read -rsn1 -t 0.35 k2; then
            if [[ "$k2" =~ ^[0-9]$ ]] && [ "$((10#$key$k2))" -le "$n" ]; then
              key="${key}${k2}"
            fi
          fi
        fi
        if [ "$key" -le "$n" ]; then
          cur=$((key - 1))
          menu_leave
          MENU_RESULT=$cur
          return 0
        fi
        ;;
    esac
  done
}

# 光标落到菜单块下方并恢复显示，清掉最后一行避免残影
# 退出菜单绘制区：把光标移到框的下一行，保留整张菜单不上卷
menu_leave() {
  printf '\033[%dB\r' "${MENU_LINES:-1}"
  printf '\033[?25h'
  MENU_ACTIVE=0
}

usage() {
  cat <<'EOF'
用法: bash install_nginx.sh           不带参数运行，进入交互菜单
      bash install_nginx.sh [命令]    命令行直连，供脚本/自动化调用

命令:
  install    安装或升级。查最新版 → 编译 → 生产基线配置 → 日志切割 → 内核调优 → 启动
  repair     修复。重建缺失的目录/配置/用户/systemd，清理失效 pid，重启服务
  doctor     体检。只读检查，输出 OK/WARN/FAIL，不改任何东西
  status     查看运行状态
  uninstall  卸载。停服务，清理本脚本装的所有内容（会二次确认）
  help       显示本帮助

支持系统:
  Debian 12 (bookworm) / 13 (trixie)、Ubuntu 20.04 及以上
  CentOS / Rocky / Alma 等 RHEL 系，以及 Arch、Alpine、openSUSE 会在开始前
  说明差异后退出（SELinux、包名、包管理器都不同，硬装只会装出半成品）

环境变量:
  NGINX_BASE=/data/nginx  安装路径。首次安装会交互询问，直接回车用 /home/nginx。
                        装好之后路径记在 /etc/nginx-tool.conf，更新/卸载会自动找回，
                        不用自己记。只有在自动化场景才需要用这个变量显式指定。
                        和已安装位置不一致时会直接报错退出，不会装出第二套。
  NGINX_CHANNEL=stable  install 的目标版本通道：stable / mainline / 具体版本号（如 1.30.7）
                        默认 stable，每次 install 自动查官方最新稳定版，有新版就升级
  NGINX_MIRROR=auto     源码镜像源：auto 测速择优，或填具体地址（默认 auto）
  BUNDLED_OPENSSL=1   install 时源码编译 OpenSSL 1.1.1w（默认用系统 OpenSSL 3.x）
  FORCE_REBUILD=1     install 时强制重新编译（版本相同也重编）
  FORCE_CONF=1        install/repair 时覆盖已有 nginx.conf
  FORCE_YES=1         uninstall 时跳过确认，直接删（脚本/自动化用）
  FORCE_OS=1          跳过发行版检查，在未支持的发行版上强行运行（后果自负）

  环境变量优先级高于 tool.conf（菜单里选过的设置）。
EOF
}

# ============================================================
# 版本探测
# ============================================================
# 已装二进制的版本号；未安装或读不出来时输出空
# 用纯字符串处理，不走管道：set -e + pipefail 下管道中途失败会让整个脚本退出
installed_version() {
  [ -x "$NGINX_BIN" ] || return 0
  local out
  out=$("$NGINX_BIN" -v 2>&1 || true)
  out=${out##*nginx/}
  printf '%s' "${out%% *}"
  return 0
}

# 从官方 download 页解析某通道的最新版本；失败返回 1（调用方负责兜底）
remote_latest_version() {
  local ch=${1:-stable} html label
  command -v curl >/dev/null 2>&1 || return 1
  html=$(curl -fsSL --max-time 8 "$VERSION_INDEX_URL" 2>/dev/null) || return 1
  [ -n "$html" ] || return 1

  case "$ch" in
    stable)   label="Stable version" ;;
    mainline) label="Mainline version" ;;
    *)        return 1 ;;
  esac

  printf '%s' "$html" \
    | sed 's|<h4>|\n|g; s|</h4>|\n|g' \
    | awk -v want="$label" '
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        trim($0) == want { hit = 1; next }
        hit && trim($0) ~ /version$/ { stop = 1 }
        hit && !stop && !found {
          if (match($0, /nginx-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz/)) {
            print substr($0, RSTART + 6, RLENGTH - 13)
            found = 1
          }
        }'
}

# 确定本次要编译的版本：通道关键字联网解析，具体版本号直接用
resolve_nginx_version() {
  local ch=${NGINX_CHANNEL:-stable} latest

  if printf '%s' "$ch" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    NGINX_VERSION=$ch
    info "目标版本 ${NGINX_VERSION}（已锁定）"
    return 0
  fi

  case "$ch" in
    stable|mainline) ;;
    *)
      warn "NGINX_CHANNEL=$ch 不是 stable / mainline / 版本号，按 stable 处理"
      ch=stable
      ;;
  esac

  latest=$(remote_latest_version "$ch" 2>/dev/null || true)
  if [ -n "$latest" ]; then
    NGINX_VERSION=$latest
    info "官方 ${ch} 最新版 ${NGINX_VERSION}"
  else
    NGINX_VERSION=$NGINX_FALLBACK_VERSION
    warn "查不到官方最新版（网络受限），用内置版本 ${NGINX_VERSION}"
  fi
}

# ============================================================
# 版本变更说明
# ============================================================
# 抓官方 CHANGES 里本版本的条目，升级前打印，让人知道这次到底改了什么。
# 抓不到（断网 / 页面改版）就静默跳过，不能因为看不了说明就挡住升级。
show_changelog() {
  local ver=${1-} br url body
  command -v curl >/dev/null 2>&1 || return 0
  br=${ver%.*}
  url="https://nginx.org/en/CHANGES-${br}"
  body=$(curl -fsSL --max-time 8 "$url" 2>/dev/null) || return 0
  [ -n "$body" ] || return 0

  local seg
  seg=$(printf '%s' "$body" | awk -v v="$ver" '
    BEGIN { target = "Changes with nginx " v; n = 0 }
    index($0, "Changes with nginx ") == 1 {
      if (index($0, target) == 1) { on = 1 }
      else if (on) { on = 0 }
    }
    on && n < 30 { print; n++ }')

  [ -n "$seg" ] || return 0
  sec "本版变更 ${ver}（官方原文）"
  printf '%s\n' "$seg" | sed 's/^/    /'
  echo
  info "只截了前 30 行，完整记录：$url"
}

# ============================================================
# 运行时配置（$BASE/tool.conf）
# ============================================================
# 菜单里选过的版本通道 / 镜像源存这里，下次直接生效。
# 优先级：命令行环境变量 > tool.conf > 脚本内置默认值。
load_tool_conf() {
  [ -f "$TOOL_CONF" ] || return 0
  grep -q 'managed-by: install_nginx.sh' "$TOOL_CONF" 2>/dev/null || return 0

  local ch=${NGINX_CHANNEL_ENV} m=${NGINX_MIRROR_ENV} saved_ch="" saved_m=""
  # 只认这两行，避免整个文件被当成脚本执行
  saved_ch=$(sed -n 's/^NGINX_CHANNEL=//p' "$TOOL_CONF" | tr -d "\"'" | head -1)
  saved_m=$(sed -n 's/^NGINX_MIRROR=//p' "$TOOL_CONF" | tr -d "\"'" | head -1)

  [ -n "$ch" ] || ch=$saved_ch
  [ -n "$m" ] || m=$saved_m
  [ -n "$ch" ] && NGINX_CHANNEL=$ch
  [ -n "$m" ] && NGINX_MIRROR=$m
}

save_tool_conf() {
  mkdir -p "$BASE"
  cat > "$TOOL_CONF" <<EOF
# managed-by: install_nginx.sh
# 本文件由菜单「版本通道」「镜像源」写入，也可以手改。
# 命令行环境变量（如 NGINX_CHANNEL=mainline bash install_nginx.sh install）优先级更高。
NGINX_CHANNEL="$NGINX_CHANNEL"
NGINX_MIRROR="$NGINX_MIRROR"
EOF
  chmod 644 "$TOOL_CONF"
}

# 镜像地址 → 界面显示名
mirror_name() {
  local url=${1-} i
  for i in "${!MIRROR_NGINX[@]}"; do
    if [ "${MIRROR_NGINX[$i]}" = "$url" ]; then
      printf '%s' "${MIRROR_NAMES[$i]}"
      return 0
    fi
  done
  printf '%s' "$url"
}

# 当前通道设置的可读描述
channel_label() {
  if printf '%s' "$NGINX_CHANNEL" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    printf '锁定 %s' "$NGINX_CHANNEL"
  else
    printf '%s' "$NGINX_CHANNEL"
  fi
}

mirror_label() {
  if [ "$NGINX_MIRROR" = "auto" ]; then
    printf '自动测速'
  else
    mirror_name "$NGINX_MIRROR"
  fi
}

# ============================================================
# 镜像测速
# ============================================================
# 单个源的 HEAD 往返耗时（秒）；连不上记 LATENCY_DEAD，排序时自然沉底
LATENCY_DEAD=99
mirror_latency() {
  local url=${1-} ver=${2:-$NGINX_VERSION} t
  t=$(curl -sIL --max-time 4 -o /dev/null -w '%{time_total}' "${url}/nginx-${ver}.tar.gz" 2>/dev/null) || t=""
  case "$t" in
    ''|*[!0-9.]*) t=$LATENCY_DEAD ;;
  esac
  printf '%s' "$t"
}

# 按显示宽度左对齐补空格（中文占两列，printf 的 %-Ns 按字节算，不能直接用）
pad_dw() {
  local s=${1-} width=${2:-0} p
  p=$(( width - $(dw "$s") ))
  [ "$p" -lt 0 ] && p=0
  printf '%s%*s' "$s" "$p" ''
}

# 生成本次下载的源顺序：指定源排第一，auto 按实测延迟从快到慢
resolve_mirrors() {
  MIRRORS_ORDERED=()
  local u line

  if [ -n "$NGINX_MIRROR" ] && [ "$NGINX_MIRROR" != "auto" ]; then
    MIRRORS_ORDERED=("$NGINX_MIRROR")
    for u in "${MIRROR_NGINX[@]}"; do
      [ "$u" = "$NGINX_MIRROR" ] || MIRRORS_ORDERED+=("$u")
    done
    return 0
  fi

  local -a pairs=()
  for u in "${MIRROR_NGINX[@]}"; do
    pairs+=("$(mirror_latency "$u") $u")
  done
  while IFS= read -r line; do
    [ -n "$line" ] && MIRRORS_ORDERED+=("${line#* }")
  done < <(printf '%s\n' "${pairs[@]}" | sort -n)
}

# ============================================================
# 运行环境检查（只支持 Debian 系）
# ============================================================
# 本脚本按 Debian/Ubuntu 的包名、目录约定和 systemd 写法编写。其他发行版不硬闯：
# 装到一半失败留下的半成品（换了一半的源、编了一半的树、起了半个服务），
# 比一开始就拒绝难收拾得多。
detect_os() {
  OS_ID=""; OS_VER=""; OS_NAME=""; OS_LIKE=""; OS_FAMILY=""

  if [ -r /etc/os-release ]; then
    # 只取值不 source：这是外部文件，没理由在本进程里执行它
    OS_ID=$(sed -n 's/^ID=//p' /etc/os-release | tr -d '"' | head -1)
    OS_LIKE=$(sed -n 's/^ID_LIKE=//p' /etc/os-release | tr -d '"' | head -1)
    OS_VER=$(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"' | head -1)
    OS_NAME=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | tr -d '"' | head -1)
  fi
  [ -n "$OS_NAME" ] || OS_NAME=${OS_ID:-未知发行版}

  # ubuntu 的判断放前面：Mint / Pop!_OS 这类 ID_LIKE 同时带 ubuntu 和 debian，
  # 它们用的是 Ubuntu 的源和包，按 Ubuntu 处理才对
  case " $OS_ID $OS_LIKE " in
    *" ubuntu "*) OS_FAMILY=ubuntu ;;
    *" debian "*) OS_FAMILY=debian ;;
    *)            OS_FAMILY=unsupported ;;
  esac
}

unsupported_os_msg() {
  local fam="未识别的发行版"
  local why="本脚本按 Debian 的包名与目录约定编写，无法直接套用"

  case " $OS_ID $OS_LIKE " in
    *" rhel "*|*" centos "*|*" fedora "*|*" rocky "*|*" alma "*|*" openeuler "*|*" anolis "*|*" kylin "*)
      fam="RHEL 系（CentOS / Rocky / Alma / 麒麟 / openEuler）"
      why=$'编译依赖的包名是 pcre2-devel / zlib-devel / openssl-devel，不是 libpcre2-dev；\n    RHEL 系默认开 SELinux，装到 /home 或 /root 下会被拒绝访问，需要额外写策略\n    （用 NGINX_BASE=/data/nginx 这类路径可以少踩很多）'
      ;;
    *" arch "*)   fam="Arch 系";  why="用 pacman，包名与 Debian 完全不同" ;;
    *" alpine "*) fam="Alpine";   why="用 musl libc 和 apk，编译参数与 glibc 系统不通用" ;;
    *" suse "*)   fam="openSUSE"; why="用 zypper，包名与 Debian 完全不同" ;;
  esac

  printf '\n' >&2
  printf '  %s✗%s %s不支持的操作系统%s：%s\n' \
    "$C_RED" "$C_RST" "$C_BOLD" "$C_RST" "$OS_NAME" >&2
  printf '\n' >&2
  printf '    支持范围   Debian 12/13、Ubuntu 20.04 及以上\n' >&2
  printf '    当前系统   %s\n' "$fam" >&2
  printf '    差异说明   %s\n' "$why" >&2
  printf '\n' >&2
  printf '    %s要在本机强行尝试：FORCE_OS=1 bash %s install%s\n' "$C_DIM" "$0" "$C_RST" >&2
  printf '    %s希望支持这个发行版：https://github.com/3651809/nginx-tool/issues%s\n' "$C_DIM" "$C_RST" >&2
  printf '\n' >&2
  exit 1
}

require_supported_os() {
  if [ "$FORCE_OS" = "1" ]; then
    warn "FORCE_OS=1，跳过发行版检查（当前 ${OS_NAME}）"
    case "$OS_FAMILY" in
      debian|ubuntu) ;;
      *) OS_FAMILY=debian ;;
    esac
    return 0
  fi

  case "$OS_FAMILY" in
    debian|ubuntu) ;;
    *) unsupported_os_msg ;;
  esac

  # 版本下限只做提醒不做拦截：老版本报错会更难懂，先让人自己判断
  local major=${OS_VER%%.*}
  # testing / rolling 这类版本号不是数字，直接跳过比较，免得 [ -lt ] 报错
  case "$major" in ''|*[!0-9]*) return 0 ;; esac
  case "$OS_FAMILY" in
    debian)
      if [ "$major" -lt 12 ]; then
        warn "Debian ${OS_VER} 未经测试，建议 12 (bookworm) 或 13 (trixie)"
      fi
      ;;
    ubuntu)
      if [ "$major" -lt 20 ]; then
        warn "Ubuntu ${OS_VER} 未经测试，建议 20.04 及以上"
      fi
      ;;
  esac
}

# ============================================================
# 基础动作
# ============================================================
apt_sources_file() {
  local f
  for f in /etc/apt/sources.list.d/debian.sources \
           /etc/apt/sources.list.d/ubuntu.sources \
           /etc/apt/sources.list; do
    if [ -f "$f" ]; then
      printf '%s' "$f"
      return 0
    fi
  done
  return 1
}

# 官方源换国内镜像。两种文件格式都要认：
#   Debian 13 / Ubuntu 24.04 用 deb822 的 *.sources，更早的版本用一行的 sources.list
# 只替换域名、保留路径：/debian、/debian-security、/ubuntu 在镜像站上的布局一致
apt_mirror_rewrite() {
  local h bak

  if ! APT_SRC_FILE=$(apt_sources_file); then
    die "找不到 apt 源文件：/etc/apt/sources.list 和 sources.list.d/*.sources 都不存在"
  fi

  if grep -q "$MIRROR_APT" "$APT_SRC_FILE" 2>/dev/null; then
    info "已是 ${MIRROR_APT}，跳过换源"
    return 0
  fi
  if grep -qE "$MIRROR_KNOWN" "$APT_SRC_FILE" 2>/dev/null; then
    info "检测到已配置的镜像源，保持不动"
    return 0
  fi

  local -a hosts=()
  case "$OS_FAMILY" in
    ubuntu) hosts=(archive.ubuntu.com security.ubuntu.com ports.ubuntu.com) ;;
    *)      hosts=(deb.debian.org security.debian.org) ;;
  esac

  bak="${APT_SRC_FILE}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$APT_SRC_FILE" "$bak"
  for h in "${hosts[@]}"; do
    sed -i "s|${h}|${MIRROR_APT}|g" "$APT_SRC_FILE"
  done
  MIRROR_BAK=$bak
  info "已切换为 ${MIRROR_APT}（原文件：${bak}）"
}

setup_apt() {
  log "配置软件源与依赖"
  apt_mirror_rewrite

  export DEBIAN_FRONTEND=noninteractive

  # 换源后 update 失败多半是镜像站抽风，退回原源，别让整台机器卡在第一步
  if ! spin "更新软件包索引" apt-get update -qq; then
    if [ -n "${MIRROR_BAK:-}" ] && [ -f "$MIRROR_BAK" ]; then
      warn "换源后 apt update 失败，已回退原源"
      cp -a "$MIRROR_BAK" "$APT_SRC_FILE"
      MIRROR_BAK=""
      spin "重试软件包索引" apt-get update -qq
    else
      die "apt update 失败，检查网络与源配置：${APT_SRC_FILE:-未知}"
    fi
  fi

  spin "安装编译依赖" apt-get install -y --no-install-recommends "${BUILD_DEPS[@]}"
}

setup_dirs() {
  log "创建目录"
  mkdir -p "$BUILD_DIR" "$INSTALL_DIR" "$LOGS_DIR" "$CONF_DIR" \
           "$CERT_DIR" "$RUN_DIR" "$CACHE_DIR" "$BACKUP_DIR" "$VHOST_DIR"
  # 711 而非 700：webroot 下的 HTTP-01 验证文件要能被 nginx worker 读到，
  # 进入子目录要求每一级父目录都有 x 位；不给 r 是为了避免列出域名清单
  chmod 711 "$CERT_DIR"
  info "$BASE"

  # 路径记录紧跟着目录一起写：目录建了但记录没写，下次 install 就找不到这套安装，
  # 会当成全新机器再装一遍。两个动作绑定，减小这个窗口。
  write_path_conf
  info "已记录安装路径到 $PATH_CONF"
}

# 取 URL 的主机名，用于在下载进度里标明命中的是哪个源
url_host() { printf '%s' "${1-}" | sed -E 's#^[a-z]+://([^/]+).*#\1#'; }

# HEAD 预检：源挂了（404 / 连不上）就直接跳过，别让每个源都干等下载超时
# 405/501 表示服务端不支持 HEAD 但资源存在，按可用处理
url_ok() {
  command -v curl >/dev/null 2>&1 || return 0
  local code
  code=$(curl -sIL --max-time 6 -o /dev/null -w '%{http_code}' "${1-}" 2>/dev/null) || return 1
  case "$code" in
    200|206|301|302|303|307|308|405|416|501) return 0 ;;
    *) return 1 ;;
  esac
}

# 多源回退下载：逐个源试，tar 校验挡掉镜像返回的 HTML 错误页
fetch() {
  local out="$1"; shift
  if [ -s "$out" ] && tar -tzf "$out" >/dev/null 2>&1; then
    info "已存在，跳过 $(basename "$out")"
    return 0
  fi
  local url name host
  name=$(basename "$out")
  for url in "$@"; do
    host=$(url_host "$url")
    if ! url_ok "$url"; then
      info "跳过不可用源 $host"
      continue
    fi
    rm -f "$out"
    if command -v aria2c >/dev/null 2>&1; then
      spin "下载 $name  ($host)" aria2c -x16 -s16 -k1M -q --allow-overwrite=true --auto-file-renaming=false \
        --connect-timeout=15 --timeout=30 --max-tries=2 \
        -d "$(dirname "$out")" -o "$name" "$url" || true
    elif command -v wget >/dev/null 2>&1; then
      spin "下载 $name  ($host)" wget -c --tries=2 --timeout=30 -q -O "$out" "$url" || true
    elif command -v curl >/dev/null 2>&1; then
      spin "下载 $name  ($host)" curl -fsSL --retry 2 --connect-timeout 15 --max-time 300 -o "$out" "$url" || true
    else
      die "没有可用的下载工具：wget / curl / aria2c 都没有"
    fi
    if tar -tzf "$out" >/dev/null 2>&1; then
      return 0
    fi
    warn "$host 校验失败，换下一个源"
  done
  die "所有下载源均失败: $out"
}

download_sources() {
  log "下载源码"
  cd "$BUILD_DIR"

  local u
  local -a srcs=() urls=()
  if [ "${#MIRRORS_ORDERED[@]}" -gt 0 ]; then
    srcs=("${MIRRORS_ORDERED[@]}")
  else
    srcs=("${MIRROR_NGINX[@]}")
  fi
  for u in "${srcs[@]}"; do
    urls+=("${u}/nginx-${NGINX_VERSION}.tar.gz")
  done
  fetch "nginx-${NGINX_VERSION}.tar.gz" "${urls[@]}"

  if [ "$BUNDLED_OPENSSL" = "1" ]; then
    local -a ssl_urls=() zlib_urls=()
    for u in "${MIRROR_OPENSSL[@]}"; do
      ssl_urls+=("${u}/openssl-${OPENSSL_VERSION}.tar.gz")
    done
    ssl_urls+=("https://github.com/openssl/openssl/releases/download/OpenSSL_1_1_1w/openssl-${OPENSSL_VERSION}.tar.gz")
    for u in "${MIRROR_ZLIB[@]}"; do
      zlib_urls+=("${u}/zlib-${ZLIB_VERSION}.tar.gz")
    done
    zlib_urls+=("https://github.com/madler/zlib/releases/download/v${ZLIB_VERSION}/zlib-${ZLIB_VERSION}.tar.gz")

    fetch "openssl-${OPENSSL_VERSION}.tar.gz" "${ssl_urls[@]}" &
    local p_ssl=$!
    fetch "zlib-${ZLIB_VERSION}.tar.gz" "${zlib_urls[@]}" &
    local p_zlib=$!
    wait "$p_ssl" || die "openssl 源码下载失败"
    wait "$p_zlib" || die "zlib 源码下载失败"
  fi
}

build_nginx() {
  local cur

  # 上次安装到一半被打断时，旧二进制还挂在 .prev 上，先放回去再继续
  if [ ! -x "$NGINX_BIN" ] && [ -x "${NGINX_BIN}.prev" ]; then
    mv -f "${NGINX_BIN}.prev" "$NGINX_BIN"
    warn "检测到上次安装中断，已恢复旧二进制"
  fi

  cur=$(installed_version)

  if [ "$FORCE_REBUILD" != "1" ] && [ -n "$cur" ] && [ "$cur" = "$NGINX_VERSION" ]; then
    log "nginx 已是 ${cur}，无需编译"
    info "强制重编：FORCE_REBUILD=1 bash $0 install"
    return 0
  fi

  if [ -z "$cur" ]; then
    log "编译 nginx ${NGINX_VERSION}（首次安装）"
  elif [ "$FORCE_REBUILD" = "1" ]; then
    log "强制重编 nginx ${NGINX_VERSION}（当前 ${cur}）"
  else
    log "升级 nginx ${cur} → ${NGINX_VERSION}"
    show_changelog "$NGINX_VERSION"
  fi

  download_sources

  log "解压源码"
  cd "$BUILD_DIR"
  rm -rf "nginx-${NGINX_VERSION}"
  tar -zxf "nginx-${NGINX_VERSION}.tar.gz"
  if [ "$BUNDLED_OPENSSL" = "1" ]; then
    rm -rf "openssl-${OPENSSL_VERSION}" "zlib-${ZLIB_VERSION}"
    tar -zxf "openssl-${OPENSSL_VERSION}.tar.gz"
    tar -zxf "zlib-${ZLIB_VERSION}.tar.gz"
  fi

  log "执行 configure"
  cd "$BUILD_DIR/nginx-${NGINX_VERSION}"
  local opts=(
    --prefix="$INSTALL_DIR"
    --sbin-path="$INSTALL_DIR/sbin/nginx"
    --conf-path="$CONF_DIR/nginx.conf"
    --error-log-path="$LOGS_DIR/error.log"
    --http-log-path="$LOGS_DIR/access.log"
    --pid-path="$RUN_DIR/nginx.pid"
    --lock-path="$RUN_DIR/nginx.lock"
    --with-http_ssl_module
    --with-http_v2_module
    --with-http_realip_module
    --with-http_addition_module
    --with-http_sub_module
    --with-http_dav_module
    --with-http_flv_module
    --with-http_mp4_module
    --with-http_gunzip_module
    --with-http_gzip_static_module
    --with-http_auth_request_module
    --with-http_random_index_module
    --with-http_secure_link_module
    --with-http_stub_status_module
    --with-mail
    --with-mail_ssl_module
    --with-stream
    --with-stream_ssl_module
    --with-stream_realip_module
    --with-threads
    --with-file-aio
    --with-pcre-jit
  )
  if [ "$BUNDLED_OPENSSL" = "1" ]; then
    opts+=(
      --with-openssl="$BUILD_DIR/openssl-${OPENSSL_VERSION}"
      --with-zlib="$BUILD_DIR/zlib-${ZLIB_VERSION}"
    )
  fi
  spin "configure（模块与依赖检查）" ./configure "${opts[@]}"

  local jobs mem_mb
  jobs=$(nproc)
  mem_mb=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
  if [ "$BUNDLED_OPENSSL" = "1" ] && [ "$mem_mb" -lt 2048 ] && [ "$jobs" -gt 2 ]; then
    jobs=2
    info "内存 ${mem_mb}MB，并行度降为 2"
  fi

  log "编译 nginx（-j${jobs}）"
  spin "make -j${jobs}" make -j"$jobs"

  # 旧二进制改名腾位置，否则 make install 覆盖正在执行的程序会报 Text file busy。
  # 改名不影响运行中的进程（inode 不变），服务可以一直不停，等 restart 才真正切换。
  log "安装二进制"
  if [ -x "$NGINX_BIN" ]; then
    PREV_VERSION=$cur
    cp -a "$NGINX_BIN" "$BACKUP_DIR/nginx-${cur}.bin" 2>/dev/null || true
    mv -f "$NGINX_BIN" "${NGINX_BIN}.prev"
  fi
  if ! spin "安装到 ${INSTALL_DIR}" make install; then
    if [ -f "${NGINX_BIN}.prev" ]; then
      mv -f "${NGINX_BIN}.prev" "$NGINX_BIN"
      warn "安装失败，已回滚到旧二进制，服务仍在跑原版本"
    fi
    die "make install 失败"
  fi
  local newv
  newv=$(installed_version)
  if [ "$newv" != "$NGINX_VERSION" ]; then
    if [ -f "${NGINX_BIN}.prev" ]; then
      mv -f "${NGINX_BIN}.prev" "$NGINX_BIN"
      warn "新二进制版本不符，已回滚到旧版本"
    fi
    die "编译完成但版本不符：期望 ${NGINX_VERSION}，实际 ${newv:-读不到}"
  fi
  rm -f "${NGINX_BIN}.prev"
  info "新二进制 ${newv} 就位"

  REBUILT=1
}

# nginx 自带配置（mime.types 等）缺失时补齐，源码目录没了就从 tar 包恢复
ensure_conf() {
  log "检查 nginx 自带配置"
  local src="$BUILD_DIR/nginx-${NGINX_VERSION}/conf"
  local f missing=0

  for f in mime.types fastcgi_params scgi_params uwsgi_params; do
    if [ ! -f "$CONF_DIR/$f" ]; then
      missing=1
    fi
  done
  if [ "$missing" = "0" ]; then
    info "自带配置齐全"
    return 0
  fi

  if [ ! -d "$src" ]; then
    if [ ! -f "$BUILD_DIR/nginx-${NGINX_VERSION}.tar.gz" ]; then
      download_sources
    fi
    info "从 tar 包恢复 conf/"
    tar -zxf "$BUILD_DIR/nginx-${NGINX_VERSION}.tar.gz" -C "$BUILD_DIR" \
      "nginx-${NGINX_VERSION}/conf" || true
  fi
  [ -d "$src" ] || die "无法获取 nginx 自带配置目录"

  for f in mime.types fastcgi_params scgi_params uwsgi_params koi-utf koi-win win-utf; do
    if [ ! -f "$CONF_DIR/$f" ] && [ -f "$src/$f" ]; then
      cp "$src/$f" "$CONF_DIR/$f"
      info "补齐 $f"
    fi
  done
}

# ============================================================
# 配置生成
# ============================================================
write_nginx_conf() {
  cat > "$CONF_DIR/nginx.conf" <<'NGINXCONF'
# managed-by: install_nginx.sh
# config-version: 3
user  @USER@;
worker_processes  auto;
worker_rlimit_nofile  65535;

error_log  @BASE@/logs/error.log  warn;
pid        @BASE@/run/nginx.pid;

events {
    worker_connections  10240;
    multi_accept        on;
    use                 epoll;
}

http {
    # include 的相对路径基于 --prefix（@BASE@/install），与 conf 目录不在一处，故统一用绝对路径
    include       @BASE@/conf/mime.types;
    default_type  application/octet-stream;

    log_format  main  '$remote_addr - $remote_user [$time_local] "$request" '
                      '$status $body_bytes_sent "$http_referer" '
                      '"$http_user_agent" "$http_x_forwarded_for" '
                      'rt=$request_time urt=$upstream_response_time';

    access_log  @BASE@/logs/access.log  main  buffer=32k flush=5s;

    sendfile              on;
    tcp_nopush            on;
    tcp_nodelay           on;
    keepalive_timeout     65;
    keepalive_requests    1000;
    server_tokens         off;
    client_max_body_size  50m;
    client_header_timeout 15s;
    client_body_timeout   60s;
    send_timeout          60s;

    # 静态文件句柄缓存，减少系统调用
    open_file_cache          max=10000 inactive=30s;
    open_file_cache_valid    60s;
    open_file_cache_min_uses 2;
    open_file_cache_errors   on;

    gzip              on;
    gzip_min_length   1k;
    gzip_comp_level   5;
    gzip_vary         on;
    gzip_proxied      any;
    gzip_types        text/plain text/css text/xml application/json
                      application/javascript application/xml+rss image/svg+xml;

    # 以下 SSL 参数作为 conf.d 内 https server 的默认值
    ssl_protocols             TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache         shared:SSL:10m;
    ssl_session_timeout       1d;
    ssl_session_tickets       off;

    client_body_temp_path  @BASE@/cache/client_body;
    proxy_temp_path        @BASE@/cache/proxy;
    fastcgi_temp_path      @BASE@/cache/fastcgi;
    uwsgi_temp_path        @BASE@/cache/uwsgi;
    scgi_temp_path         @BASE@/cache/scgi;

    include @BASE@/conf/conf.d/*.conf;
}
NGINXCONF
  sed -i "s|@BASE@|$BASE|g; s|@USER@|$NGINX_USER|g" "$CONF_DIR/nginx.conf"
}

write_default_vhost() {
  cat > "$VHOST_DIR/default.conf" <<'DEFAULTCONF'
# managed-by: install_nginx.sh
# config-version: 3
server {
    listen       80 default_server;
    server_name  _;

    root   @BASE@/install/html;
    index  index.html index.htm;

    access_log @BASE@/logs/access.log main;

    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    # HTTP 方式申请证书时的验证路径，必须放在隐藏文件规则之前
    location ^~ /.well-known/acme-challenge/ {
        root @BASE@/cert/webroot;
        default_type text/plain;
    }

    # Let's Encrypt 等验证路径必须放行，否则会被下面的隐藏文件规则拦掉
    location ^~ /.well-known/ {
        allow all;
    }

    location ~ /\. {
        deny all;
        access_log off;
        log_not_found off;
    }

    location = /healthz {
        access_log off;
        default_type text/plain;
        return 200 "ok\n";
    }

    location = /nginx-status {
        stub_status;
        allow 127.0.0.1;
        deny  all;
        access_log off;
    }

    location ~* \.(jpg|jpeg|png|gif|ico|css|js|svg|woff|woff2)$ {
        expires 7d;
        access_log off;
    }

    location / {
        try_files $uri $uri/ =404;
    }
}
DEFAULTCONF
  sed -i "s|@BASE@|$BASE|g" "$VHOST_DIR/default.conf"
}

# 判断某个配置是否需要（重新）生成：
# 不存在、不是本脚本生成的、强制覆盖、或版本低于当前模板 → 需要
need_rebuild() {
  local f=$1 ver
  if [ ! -f "$f" ]; then
    return 0
  fi
  if ! grep -q "$MARKER" "$f"; then
    return 0
  fi
  if [ "$FORCE_CONF" = "1" ]; then
    return 0
  fi
  ver=$(sed -n 's/.*config-version: *\([0-9][0-9]*\).*/\1/p' "$f" | head -1)
  if [ -z "$ver" ]; then
    return 0
  fi
  if [ "$ver" -lt "$CONF_VERSION" ]; then
    return 0
  fi
  return 1
}

setup_conf() {
  log "生成配置"
  local conf=$CONF_DIR/nginx.conf
  local vhost=$VHOST_DIR/default.conf

  if need_rebuild "$conf"; then
    if [ -f "$conf" ]; then
      info "配置模板升级到 v${CONF_VERSION}（旧版已备份）"
    fi
    write_nginx_conf
    info "已写入 nginx.conf"
  else
    info "nginx.conf 已是最新（v${CONF_VERSION}），保留"
  fi

  if need_rebuild "$vhost"; then
    write_default_vhost
    info "已写入 conf.d/default.conf"
  else
    info "default.conf 已是最新，保留"
  fi

  chown -R root:root "$CONF_DIR"
  chmod 644 "$conf" "$vhost"
  chmod 755 "$VHOST_DIR"
}

# ============================================================
# 用户 / 权限 / 服务
# ============================================================
setup_user() {
  log "配置运行用户"
  if id -u "$NGINX_USER" >/dev/null 2>&1; then
    info "用户 $NGINX_USER 已存在"
  else
    # nologin 的位置各发行版不同（Debian 系 /usr/sbin、RHEL 系 /sbin），用 PATH 找
    local shell
    shell=$(command -v nologin || true)
    [ -n "$shell" ] || shell=/usr/sbin/nologin
    useradd -r -s "$shell" -d "$BASE" "$NGINX_USER"
    info "已创建用户 $NGINX_USER"
  fi

  # BASE 必须可被 nginx 用户进入，否则静态文件返回 403
  chmod 755 "$BASE"
  chown -R "$NGINX_USER:$NGINX_USER" "$LOGS_DIR" "$RUN_DIR" "$CACHE_DIR"
  if [ -d "$INSTALL_DIR/html" ]; then
    chown -R "$NGINX_USER:$NGINX_USER" "$INSTALL_DIR/html"
  fi
  chown root:root "$CONF_DIR" "$NGINX_BIN"
  chmod 755 "$NGINX_BIN"
  info "权限设置完成"
}

# 主进程已死但 pid 文件还在时，reload 会失败，先清掉
fix_pid() {
  if [ -f "$RUN_DIR/nginx.pid" ]; then
    local pid
    pid=$(cat "$RUN_DIR/nginx.pid" 2>/dev/null || echo "")
    if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
      rm -f "$RUN_DIR/nginx.pid"
      info "已清理失效 pid 文件"
    else
      info "pid 文件有效（$pid）"
    fi
  fi
}

write_service_unit() {
  local v
  v=$(installed_version)
  [ -n "$v" ] || v=$NGINX_VERSION
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=nginx ${v} (custom build)
Documentation=https://nginx.org/en/docs/
After=network-online.target remote-fs.target nss-lookup.target
Wants=network-online.target

[Service]
Type=forking
PIDFile=${RUN_DIR}/nginx.pid
ExecStartPre=${NGINX_BIN} -t -q
ExecStart=${NGINX_BIN}
ExecReload=${NGINX_BIN} -s reload
ExecStop=-/bin/kill -s QUIT \$MAINPID
TimeoutStopSec=5
KillMode=mixed
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
}

# ---- 端口占用 ----

# 80/443 上的监听 pid，去重后升序输出
port_holder_pids() {
  command -v ss >/dev/null 2>&1 || return 0
  # 用 grep 而不是 ss 的 filter 表达式：不同 iproute2 版本对 filter 支持不一致
  ss -lntp 2>/dev/null | grep -E ':(80|443)[[:space:]]' \
    | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -un
}

# 每个占用方打印一行：pid、进程名、可执行文件（二进制被替换过会带 (deleted)）
port_holders_report() {
  local pids=$1 all pid ppid exe
  all=" $pids "
  for pid in $pids; do
    # 主进程与 worker 会同时出现在同一条 LISTEN 记录里，只报主进程
    ppid=$(awk '/^PPid:/{print $2}' "/proc/$pid/status" 2>/dev/null)
    case "$all" in *" ${ppid:-0} "*) continue ;; esac
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null || echo '-')
    printf '      pid %-6s %-8s %s\n' "$pid" \
      "$(cat "/proc/$pid/comm" 2>/dev/null || echo '?')" "$exe"
  done
}

# 启动前确认端口是空的。只处理一种情况：本工具上一轮留下的 nginx 主进程，
# 它已脱离 systemd（ppid=1、二进制文件名带 deleted），却还占着 80/443，
# 新进程起来就是 EADDRINUSE。别人的 nginx 或别的程序一律不动，只报不动手
preflight_ports() {
  local pids pid exe stray foreign p i
  pids=$(port_holder_pids)
  [ -n "$pids" ] || return 0

  stray=""
  foreign=""
  for pid in $pids; do
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null || echo '-')
    case "$exe" in
      # 只认本工具装的那两个路径：正常二进制、升级时被挪开的旧二进制。
      # 二进制被替换掉之后，/proc/<pid>/exe 末尾会多一个 " (deleted)"
      "$NGINX_BIN"|"$NGINX_BIN (deleted)"|"$NGINX_BIN.prev"|"$NGINX_BIN.prev (deleted)")
        # 是我们的二进制，但不在本服务 cgroup 里 —— 说明是孤儿
        if grep -qs 'nginx\.service' "/proc/$pid/cgroup" 2>/dev/null; then
          foreign="$foreign $pid"
        else
          stray="$stray $pid"
        fi
        ;;
      *) foreign="$foreign $pid" ;;
    esac
  done

  if [ -n "$foreign" ]; then
    warn "80/443 被别的东西占着，本脚本不去动它："
    port_holders_report "$foreign"
    die "请先停掉上面的进程，或修改监听端口后重试"
  fi

  [ -n "$stray" ] || return 0
  warn "发现脱离 systemd 的 nginx 进程仍在占用端口："
  port_holders_report "$stray"
  info "发送 QUIT 让其处理完当前请求后退出..."

  for p in $stray; do kill -QUIT "$p" 2>/dev/null || true; done
  i=0
  while [ "$i" -lt 15 ]; do
    [ -z "$(port_holder_pids)" ] && break
    sleep 0.2
    i=$((i + 1))
  done

  if [ -n "$(port_holder_pids)" ]; then
    warn "3 秒内未退出，改用 TERM 强制结束"
    for p in $stray; do kill -TERM "$p" 2>/dev/null || true; done
    i=0
    while [ "$i" -lt 15 ]; do
      [ -z "$(port_holder_pids)" ] && break
      sleep 0.2
      i=$((i + 1))
    done
    [ -z "$(port_holder_pids)" ] || die "端口仍被占用，请手动检查：ss -lntp"
  fi

  ok "80/443 已释放"
}

# 服务起不来时一次把关键信息打全，避免用户再去逐个翻日志
diagnose() {
  echo
  sec "启动失败诊断"

  info "nginx -t"
  "$NGINX_BIN" -t 2>&1 | sed 's/^/      /' || true

  info "error.log 最后 20 行"
  if [ -f "$LOGS_DIR/error.log" ]; then
    tail -n 20 "$LOGS_DIR/error.log" | sed 's/^/      /' || true
  else
    info "  文件不存在：$LOGS_DIR/error.log"
  fi

  info "systemd 状态"
  systemctl --no-pager --lines=0 status nginx 2>&1 | sed -n '1,5p' | sed 's/^/      /' || true

  if command -v journalctl >/dev/null 2>&1; then
    info "journalctl 最后 20 行"
    journalctl -u nginx -n 20 --no-pager 2>/dev/null | sed 's/^/      /' || true
  fi

  info "端口占用"
  local busy
  busy=$(port_holder_pids)
  if [ -n "$busy" ]; then
    port_holders_report "$busy"
  else
    info "  80 / 443 没有被占用"
  fi

  info "目录属主与权限"
  ls -ld "$BASE" "$LOGS_DIR" "$RUN_DIR" "$CACHE_DIR" 2>/dev/null | sed 's/^/      /' || true
}

setup_service() {
  log "配置 systemd 服务"
  write_service_unit
  systemctl daemon-reload
  systemctl enable nginx >/dev/null 2>&1

  if [ "${REBUILT:-0}" = "1" ]; then
    # 二进制已经换过：reload 只让 master 重读配置，工作进程仍跑旧二进制，
    # master 进程不会自替换，必须 restart 才真正切到新版本
    info "二进制已更新，重启以加载新版本"
    # restart 是 stop + start：配置有问题会先把站停掉，再起不来。
    # 先用新二进制过一遍配置，不合格就还原旧二进制退出，服务不受影响
    if ! "$NGINX_BIN" -t -q; then
      fail "新版本校验配置未通过，取消切换"
      "$NGINX_BIN" -t 2>&1 | sed 's/^/      /' || true
      if [ -n "${PREV_VERSION:-}" ] && [ -f "$BACKUP_DIR/nginx-${PREV_VERSION}.bin" ]; then
        cp -af "$BACKUP_DIR/nginx-${PREV_VERSION}.bin" "$NGINX_BIN"
        warn "已还原旧二进制，仍在运行 ${PREV_VERSION}"
      fi
      die "配置校验失败，未重启服务"
    fi
    if ! systemctl restart nginx; then
      diagnose
      if [ -n "${PREV_VERSION:-}" ] && [ -f "$BACKUP_DIR/nginx-${PREV_VERSION}.bin" ]; then
        printf '\n      回滚到 %s：\n' "$PREV_VERSION"
        printf '        cp -a %s %s && systemctl start nginx\n' \
          "$BACKUP_DIR/nginx-${PREV_VERSION}.bin" "$NGINX_BIN"
      fi
      die "nginx 重启失败，原因见上方诊断"
    fi
    info "服务已重启（$(installed_version) 生效）"
  elif systemctl is-active --quiet nginx; then
    # reload 依赖 pid 文件，缺失时必然失败，直接 restart 更可靠
    if [ -f "$RUN_DIR/nginx.pid" ] && systemctl reload nginx 2>/dev/null; then
      info "服务已 reload（配置平滑生效）"
    else
      info "pid 文件缺失或 reload 失败，改用 restart"
      if ! systemctl restart nginx; then
        diagnose
        die "nginx 重启失败，原因见上方诊断"
      fi
      info "服务已重启"
    fi
  else
    # 服务没在跑却有人占着 80/443，多半是上一轮留下的孤儿进程，
    # 先清掉再 start，比等 systemctl 报 EADDRINUSE 再去翻日志快
    preflight_ports
    if ! systemctl start nginx; then
      diagnose
      die "nginx 启动失败，原因见上方诊断"
    fi
    info "服务已启动"
  fi

  check_pid_file
}

check_pid_file() {
  local i
  for i in 1 2 3 4 5; do
    if [ -f "$RUN_DIR/nginx.pid" ]; then
      return 0
    fi
    sleep 1
  done
  local dirs
  echo
  warn "pid 文件没有生成：$RUN_DIR/nginx.pid"
  info "配置里实际生效的 pid 指令："
  dirs=$("$NGINX_BIN" -T 2>/dev/null | grep -E '^[[:space:]]*pid[[:space:]]' || true)
  if [ -n "$dirs" ]; then
    printf '%s\n' "$dirs" | sed 's/^/      /'
  else
    info "  配置里没有 pid 指令"
  fi
  info "磁盘上找到的 pid 文件："
  dirs=$(find "$BASE" -maxdepth 4 -name '*.pid' 2>/dev/null || true)
  if [ -n "$dirs" ]; then
    printf '%s\n' "$dirs" | sed 's/^/      /'
  else
    info "  一个都没有，reload 会失败，执行「修复」重建目录与用户"
  fi
}

# ============================================================
# 生产基线：日志切割 / 内核参数 / 句柄限制
# ============================================================
setup_logrotate() {
  log "配置日志切割"
  cat > "$LOGROTATE_FILE" <<EOF
${LOGS_DIR}/*.log {
    daily
    rotate 14
    missingok
    notifempty
    compress
    delaycompress
    sharedscripts
    create 0640 ${NGINX_USER} ${NGINX_USER}
    postrotate
        ${NGINX_BIN} -s reopen >/dev/null 2>&1 || true
    endscript
}
EOF
  chmod 644 "$LOGROTATE_FILE"
  if logrotate -d "$LOGROTATE_FILE" >/dev/null 2>&1; then
    info "已写入 $LOGROTATE_FILE（按天切割，保留 14 天，压缩）"
  else
    info "已写入 $LOGROTATE_FILE"
  fi
}

setup_sysctl() {
  log "配置内核参数"
  cat > "$SYSCTL_FILE" <<'EOF'
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
fs.file-max = 1000000
EOF
  chmod 644 "$SYSCTL_FILE"
  if sysctl --system >/dev/null 2>&1; then
    info "已应用 $SYSCTL_FILE"
  else
    info "已写入 $SYSCTL_FILE（容器环境可能不允许应用，重启后生效）"
  fi
}

setup_limits() {
  log "配置文件句柄上限"
  cat > "$LIMITS_FILE" <<EOF
${NGINX_USER}  soft  nofile  65535
${NGINX_USER}  hard  nofile  65535
EOF
  chmod 644 "$LIMITS_FILE"
  info "已写入 $LIMITS_FILE"
}

# 改配置前先备份，出错能回滚
backup_conf() {
  if [ -z "$(ls -A "$CONF_DIR" 2>/dev/null)" ]; then
    return 0
  fi
  local dir="$BACKUP_DIR/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$dir"
  cp -a "$CONF_DIR/." "$dir/" 2>/dev/null || true
  info "配置已备份到 $dir"
  # 只保留最近 10 份
  local old
  old=$(ls -1d "$BACKUP_DIR"/*/ 2>/dev/null | sort -r | tail -n +11 || true)
  if [ -n "$old" ]; then
    echo "$old" | xargs -r rm -rf
  fi
}

# ============================================================
# 证书管理（acme.sh + Let's Encrypt + Cloudflare DNS）
# ============================================================
acme_installed() {
  [ -x "$ACME_SH" ]
}

acme_init() {
  if acme_installed; then
    return 0
  fi
  local tmp repo email
  email=${1:-admin@localhost}
  tmp=$(mktemp -d)

  for repo in "https://gitee.com/neilpang/acme.sh.git" \
              "https://github.com/acmesh-official/acme.sh.git"; do
    if git clone --depth 1 "$repo" "$tmp/acme" >/dev/null 2>&1; then
      break
    fi
    rm -rf "$tmp/acme"
  done
  if [ ! -d "$tmp/acme" ]; then
    rm -rf "$tmp"
    fail "下载 acme.sh 失败"
    info "git 不可用，或服务器连不上 gitee / github"
    return 1
  fi

  if ! ( cd "$tmp/acme" && ./acme.sh --install --home "$ACME_HOME" -m "$email" >/dev/null 2>&1 ); then
    rm -rf "$tmp"
    fail "安装 acme.sh 失败"
    info "$ACME_HOME 可能不可写"
    return 1
  fi
  rm -rf "$tmp"

  # acme.sh 默认 CA 已改为 ZeroSSL，这里显式切回 Let's Encrypt
  "$ACME_SH" --home "$ACME_HOME" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
}

# 把签好的证书复制到固定路径，并注册续签后的 reload 钩子
acme_install_cert() {
  local domain=$1
  local dir=$CERT_DIR/$domain
  mkdir -p "$dir"
  chmod 711 "$CERT_DIR"        # 只需可穿过，与 setup_dirs 保持一致
  chmod 700 "$dir"             # 私钥所在层，仅属主可进

  info "正在把证书复制到固定目录..."
  if ! "$ACME_SH" --home "$ACME_HOME" --install-cert -d "$domain" \
      --key-file       "$dir/privkey.pem" \
      --fullchain-file "$dir/fullchain.pem" \
      --reloadcmd      "systemctl reload nginx"; then
    fail "证书部署失败，检查 $dir 是否可写"
    return 1
  fi
  chmod 600 "$dir/privkey.pem"
  chmod 644 "$dir/fullchain.pem"
  ok "证书文件已就位：$dir/"
}

# 按服务商录入 API 凭证，成功后环境变量已就绪
acme_read_creds() {
  local provider=$1 v1 v2 v3
  case "$provider" in
    1)
      info "Cloudflare API Token"
      info "获取：登录 CF → 右上头像 → My Profile → API Tokens → Create Token"
      info "      模板 Edit zone DNS → Zone Resources 选根域名 → Create Token"
      echo
      read -r -s -p "    粘贴 Token（输入不显示）: " v1 || return 1
      v1=$(trim "$v1")
      echo
      if [ -z "$v1" ]; then
        warn "Token 不能为空"
        return 1
      fi
      export CF_Token="$v1"
      unset CF_Account_ID CF_Zone_ID 2>/dev/null || true
      ok "已收到，共 ${#v1} 个字符"
      ;;
    2)
      info "阿里云 AccessKey"
      info "建议用 RAM 子账号，只授予 AliyunDNSFullAccess 权限"
      info "获取：控制台 → 右上头像 → AccessKey 管理 → 创建 AccessKey"
      echo
      read -r -p "    AccessKey ID: " v1 || return 1
      v1=$(trim "$v1")
      read -r -s -p "    AccessKey Secret（输入不显示）: " v2 || return 1
      v2=$(trim "$v2")
      echo
      if [ -z "$v1" ] || [ -z "$v2" ]; then
        warn "两项都不能为空"
        return 1
      fi
      export Ali_Key="$v1" Ali_Secret="$v2"
      ok "已收到"
      ;;
    3)
      info "腾讯云 DNSPod Token"
      info "注意：是 DNSPod 的 Token，不是腾讯云的 SecretId / SecretKey"
      info "获取：DNSPod 控制台 → 用户中心 → 密钥管理 → 创建密钥"
      echo
      read -r -p "    Token ID: " v1 || return 1
      v1=$(trim "$v1")
      read -r -s -p "    Token Key（输入不显示）: " v2 || return 1
      v2=$(trim "$v2")
      echo
      if [ -z "$v1" ] || [ -z "$v2" ]; then
        warn "两项都不能为空"
        return 1
      fi
      export DP_Id="$v1" DP_Key="$v2"
      ok "已收到"
      ;;
    4)
      info "华为云需要三项，都在「我的凭证」页面里"
      info "地址：控制台右上角账号名 → 我的凭证"
      echo
      read -r -p "    IAM 用户名: " v1 || return 1
      v1=$(trim "$v1")
      read -r -s -p "    IAM 密码（输入不显示）: " v2 || return 1
      v2=$(trim "$v2")
      echo
      read -r -p "    账号名（页面上单独一栏，不是用户名）: " v3 || return 1
      v3=$(trim "$v3")
      if [ -z "$v1" ] || [ -z "$v2" ] || [ -z "$v3" ]; then
        warn "三项都不能为空"
        return 1
      fi
      export HUAWEICLOUD_Username="$v1"
      export HUAWEICLOUD_Password="$v2"
      export HUAWEICLOUD_DomainName="$v3"
      ok "已收到"
      ;;
  esac
  return 0
}

# HTTP 方式验证：准备 webroot 目录
acme_http_prepare() {
  mkdir -p "$CERT_DIR/webroot/.well-known/acme-challenge"
  chmod -R 755 "$CERT_DIR/webroot"
  chown -R "$NGINX_USER:$NGINX_USER" "$CERT_DIR/webroot" 2>/dev/null || true

  if ! grep -q 'acme-challenge' "$VHOST_DIR/default.conf" 2>/dev/null; then
    echo
    warn "default.conf 里没有 acme-challenge 规则"
    info "如果站点是你自己写的 server 块，需要在那块里也加："
    echo
    printf '        location ^~ /.well-known/acme-challenge/ {\n'
    printf '            root %s;\n' "$CERT_DIR/webroot"
    printf '        }\n'
    echo
  fi
  ok "验证目录已就绪：$CERT_DIR/webroot"
}

# 二级公共后缀：这些后缀算一个整体，根域名要往回多取一段
TWO_LEVEL_TLD="com.cn net.cn org.cn gov.cn edu.cn ac.cn com.hk com.tw com.mo co.uk org.uk ac.uk co.jp co.kr com.au net.au org.au com.sg"

# 取可注册的根域名：api.example.com → example.com，a.b.example.com → example.com
# 用于泛域名和注册邮箱，避免签成 *.api.example.com 这种没人用的三级泛域名
root_domain() {
  local d=${1-} n last2
  d=${d%.}
  n=$(printf '%s' "$d" | awk -F. '{print NF}')
  if [ "$n" -le 2 ]; then
    printf '%s' "$d"
    return 0
  fi
  last2=$(printf '%s' "$d" | awk -F. '{print $(NF-1)"."$NF}')
  case " $TWO_LEVEL_TLD " in
    *" $last2 "*)
      printf '%s' "$d" | awk -F. '{print $(NF-2)"."$(NF-1)"."$NF}'
      ;;
    *)
      printf '%s' "$last2"
      ;;
  esac
}

# 注册邮箱用的域名，规则同上
registrable_hint() { root_domain "${1-}"; }

acme_issue() {
  STEP_NO=0
  page_head "申请证书" "Let's Encrypt · 90 天有效 · 到期自动续"
  echo
  info "1. 申请免费证书，90 天有效"
  info "2. 自动验证这个域名确实是你的"
  info "3. 装到固定目录，续签后 nginx 配置不用再改"
  echo
  read -r -p "  按回车开始，Ctrl+C 取消..." _ || return 0

  # ---------- 1/5 域名 ----------
  log "填要签证书的域名"
  info "填浏览器地址栏里实际访问的那个域名，一个域名签一张证书"
  echo
  info "example.com       主域名，就填这个"
  info "api.example.com   子域名，原样填进来"
  echo
  info "开头不要带 http:// 或 https://，结尾不要带路径"
  local domain
  read -r -p "    域名: " domain || return 0
  domain=$(trim "$domain")
  domain=${domain#http://}
  domain=${domain#https://}
  domain=${domain%%/*}
  domain=${domain%.}
  if [ -z "$domain" ]; then
    warn "域名不能为空"
    return 1
  fi
  if ! printf '%s' "$domain" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$'; then
    warn "格式不对，只填域名本身，例如 api.example.com"
    return 1
  fi

  # ---------- 2/5 证书范围 ----------
  # 泛域名一律落在根域名上：填 api.example.com 时签 *.example.com，
  # 而不是 *.api.example.com —— 后者只能盖三级域名，日常用不上
  local root
  root=$(root_domain "$domain")
  log "这张证书管哪些域名"
  if [ "$root" != "$domain" ]; then
    info "${domain} 的根域名是 ${root}，泛域名按根域名签"
    echo
  fi
  opt 1 "只签 ${domain}"
  dsc "一张证书只管这一个域名，绝大多数情况选这个"
  echo
  opt 2 "连所有子域名一起签  *.${root}"
  if [ "$root" = "$domain" ]; then
    dsc "a.${root}、b.${root} 全都能用"
  else
    dsc "${root} 下所有二级域名都能用，包括 ${domain}"
  fi
  dsc "代价：只能用 DNS 验证，还要填服务商的 API key"
  echo
  local scope is_wild="n"
  read -r -p "    请选择 [1]: " scope || return 0
  scope=$(trim "$scope")
  if [ "${scope:-1}" = "2" ]; then
    is_wild="y"
  fi

  # 真正写进证书的名字：泛域名用根域名，单域名就用填的那个
  local issue_name=$domain
  if [ "$is_wild" = "y" ]; then
    issue_name=$root
  fi

  # ---------- 3/5 验证方式 ----------
  log "怎么证明这个域名是你的"
  local method provider=""
  if [ "$is_wild" = "y" ]; then
    info "泛域名只能用 DNS 验证，已自动选定"
    info "要签的名字：${issue_name} 和 *.${issue_name}"
    info "接着会问服务商和 API key"
    method="dns"
  else
    opt 1 "HTTP 验证（推荐）"
    dsc "不需要任何 key，也不用碰 DNS 面板"
    dsc "脚本在网站目录放一个文件，对方能访问就算验证通过："
    dsc "http://${domain}/.well-known/acme-challenge/xxxx"
    dsc "前提：${domain} 已解析到这台服务器，80 端口外网能访问"
    echo
    opt 2 "DNS 验证"
    dsc "在服务商那边临时加一条 TXT 记录来证明，需要服务商 API key"
    dsc "适用：域名还没解析过来，或 80 端口暂时打不开"
    echo
    local m
    read -r -p "    请选择 [1]: " m || return 0
    m=$(trim "$m")
    if [ "${m:-1}" = "2" ]; then
      method="dns"
    else
      method="http"
    fi
  fi

  # ---------- 4/5 凭证或目录 ----------
  if [ "$method" = "http" ]; then
    log "准备验证目录"
    acme_http_prepare
  else
    log "选域名服务商，填 API key"
    opt 1 "Cloudflare"
    opt 2 "阿里云"
    opt 3 "腾讯云 DNSPod"
    opt 4 "华为云"
    echo
    read -r -p "    请选择 [1]: " provider || return 0
    provider=$(trim "$provider")
    provider=${provider:-1}
    if ! printf '%s' "$provider" | grep -qE '^[1-4]$'; then
      warn "编号无效"
      return 1
    fi
    echo
    if ! acme_read_creds "$provider"; then
      return 1
    fi
  fi

  # ---------- 5/5 签发 ----------
  log "开始签发，预计 1~2 分钟"
  info "期间不要关闭窗口；中途 Ctrl+C 会留下半成品记录，重跑一次即可"
  if ! acme_init "admin@$(registrable_hint "$domain")"; then
    return 1
  fi
  if [ ! -x "$ACME_SH" ]; then
    fail "安装后找不到 $ACME_SH"
    info "检查 $ACME_HOME 是否可写，或手动执行 acme.sh --install"
    return 1
  fi
  ok "签发工具已就绪"

  local -a args
  local dnsname
  if [ "$method" = "http" ]; then
    args=(--issue --webroot "$CERT_DIR/webroot" --server letsencrypt -d "$issue_name")
    info "正在写入验证文件并等待 Let's Encrypt 校验..."
  else
    case "$provider" in
      1) dnsname="dns_cf" ;;
      2) dnsname="dns_ali" ;;
      3) dnsname="dns_dp" ;;
      4) dnsname="dns_huaweicloud" ;;
    esac
    args=(--issue --dns "$dnsname" --server letsencrypt -d "$issue_name")
    if [ "$is_wild" = "y" ]; then
      args+=(-d "*.${issue_name}")
    fi
    info "正在添加 DNS 验证记录并等待生效..."
  fi

  local logf
  logf=$(mktemp)
  if ! "$ACME_SH" --home "$ACME_HOME" "${args[@]}" >"$logf" 2>&1; then
    fail "签发失败"
    echo
    info "日志最后 20 行："
    tail -n 20 "$logf" | sed 's/^/      /'
    echo
    info "按这个顺序排查："
    if [ "$method" = "http" ]; then
      info "1. ${domain} 有没有解析到这台服务器：ping ${domain}"
      info "2. 80 端口外网能不能访问（用「外网访问排查」）"
      info "3. 自己的 server 块里有没有 acme-challenge 规则"
      info "4. 域名还没解析的话，改用 DNS 验证重试"
    else
      info "1. key 是否复制完整、权限是否正确"
      info "2. 域名在服务商那边解析是否正常"
      info "3. 服务器能不能出外网 443："
      info "   curl -I --max-time 10 https://acme-v02.api.letsencrypt.org/directory"
    fi
    rm -f "$logf"
    return 1
  fi
  rm -f "$logf"
  ok "验证通过，证书已签发"

  if ! acme_install_cert "$issue_name"; then
    return 1
  fi

  local -a done_lines=()
  if [ "$is_wild" = "y" ]; then
    done_lines+=("$(kv 覆盖 "${issue_name} 和 *.${issue_name}")")
  else
    done_lines+=("$(kv 覆盖 "${issue_name}")")
  fi
  done_lines+=("$(kv 证书 "${CERT_DIR}/${issue_name}/fullchain.pem")")
  done_lines+=("$(kv 私钥 "${CERT_DIR}/${issue_name}/privkey.pem")")
  done_lines+=("$(kv 续签 "每天自动检查，续完自动 reload")")

  echo
  panel_box "签发完成" "${done_lines[@]}"
  echo
  info "在 https 那个 server 块里加两行："
  echo
  printf '      ssl_certificate     %s\n' "${CERT_DIR}/${issue_name}/fullchain.pem;"
  printf '      ssl_certificate_key %s\n' "${CERT_DIR}/${issue_name}/privkey.pem;"
  echo
  info "然后执行 systemctl reload nginx"
  info "路径固定，续签后自动生效，这两行永远不用再改"
}

# 读证书实际覆盖的域名，空格分隔；目录名看不出泛域名盖了哪些名字时用
cert_sans() {
  openssl x509 -noout -ext subjectAltName -in "${1}/fullchain.pem" 2>/dev/null \
    | grep -o 'DNS:[^,[:space:]]*' | sed 's/^DNS://' | paste -sd' ' -
}

acme_list() {
  page_head "证书列表" "到期时间 · 剩余天数"

  local found=0 d name end_date end_ts now_ts days sans
  now_ts=$(date +%s)
  for d in "$CERT_DIR"/*/; do
    if [ ! -f "$d/fullchain.pem" ]; then
      continue
    fi
    found=1
    name=$(basename "$d")
    end_date=$(openssl x509 -enddate -noout -in "$d/fullchain.pem" 2>/dev/null | cut -d= -f2)
    if [ -z "$end_date" ]; then
      warn "$name  无法读取有效期"
      continue
    fi
    end_ts=$(date -d "$end_date" +%s 2>/dev/null || echo 0)
    days=$(( (end_ts - now_ts) / 86400 ))
    if [ "$days" -lt 0 ]; then
      fail "$name  已过期  $(date -d "$end_date" '+%Y-%m-%d' 2>/dev/null)"
    elif [ "$days" -lt 15 ]; then
      warn "$name  剩余 ${days} 天  ← 即将到期，检查自动续签"
    else
      ok "$name  剩余 ${days} 天  ${C_DIM}到期 $(date -d "$end_date" '+%Y-%m-%d' 2>/dev/null)${C_RST}"
    fi
    # 泛域名证书的目录名是根域名，看不出它到底盖了哪些名字，补一行覆盖范围
    sans=$(cert_sans "$d")
    if printf '%s' "$sans" | grep -qF '*'; then
      dsc "覆盖 ${sans}"
    fi
  done

  if [ "$found" = "0" ]; then
    info "暂无证书，选「申请证书」签第一张"
  fi
}

acme_renew() {
  page_head "手动续签" "强制续一次，验证流程是否通"
  if ! acme_installed; then
    warn "acme.sh 未安装，先申请一张证书"
    return 1
  fi

  local d name n_ok=0 n_bad=0
  for d in "$CERT_DIR"/*/; do
    if [ ! -f "$d/fullchain.pem" ]; then
      continue
    fi
    name=$(basename "$d")
    if "$ACME_SH" --home "$ACME_HOME" --renew -d "$name" --force >/dev/null 2>&1; then
      ok "$name  续签成功"
      n_ok=$((n_ok + 1))
    else
      fail "$name  续签失败，查看 $ACME_HOME/acme.sh.log"
      n_bad=$((n_bad + 1))
    fi
  done

  echo
  if [ "$n_ok" = "0" ] && [ "$n_bad" = "0" ]; then
    info "没有可续签的证书"
    return 0
  fi
  panel_box "续签结果" \
    "$(kv 成功 "${C_GRN}${n_ok}${C_RST} 个")" \
    "$(kv 失败 "${C_RED}${n_bad}${C_RST} 个")"
}

acme_cron() {
  page_head "自动续签" "每天检查，到期自动续"
  if ! acme_installed; then
    warn "acme.sh 未安装，先申请一张证书"
    return 1
  fi
  if ! command -v crontab >/dev/null 2>&1; then
    fail "系统没有 crontab"
    info "先安装：apt-get install -y cron"
    return 1
  fi

  if crontab -l 2>/dev/null | grep -qF "$ACME_HOME"; then
    ok "cron 任务已存在"
    crontab -l 2>/dev/null | grep -F "$ACME_HOME" | sed 's/^/      /'
    return 0
  fi

  ( crontab -l 2>/dev/null; echo "0 3 * * * \"$ACME_SH\" --cron --home \"$ACME_HOME\" > /dev/null" ) | crontab -
  ok "已添加：每天 03:00 检查，到期前自动续"
  info "续签后自动 reload nginx，路径不变"
}

acme_snippet() {
  page_head "nginx 引用片段" "复制到 server 块里用"

  local names=() d name
  for d in "$CERT_DIR"/*/; do
    if [ -f "$d/fullchain.pem" ]; then
      names+=("$(basename "$d")")
    fi
  done

  if [ "${#names[@]}" -eq 0 ]; then
    warn "还没有证书，先申请"
    return 0
  fi

  if ! select_menu "↑↓ 移动   ↵ 确认   q 返回" "${names[@]}"; then
    return 0
  fi
  name=${names[$MENU_RESULT]}

  local sans
  sans=$(cert_sans "$CERT_DIR/$name")
  echo
  info "把下面两行放进对应的 server 块（listen 443 ssl 那个）："
  if printf '%s' "$sans" | grep -qF '*'; then
    info "这张证书覆盖 ${sans}，任何一个子域名的 server 块都指向同一对文件"
  fi
  echo
  printf '      ssl_certificate     %s\n' "${CERT_DIR}/${name}/fullchain.pem;"
  printf '      ssl_certificate_key %s\n' "${CERT_DIR}/${name}/privkey.pem;"
  echo
  info "证书路径固定，续签后自动生效，这两行不用再改"
}

do_cert_menu() {
  while true; do
    page_head "证书管理" "Let's Encrypt · 自动续签"

    if ! select_menu "↑↓ 移动   ↵ 确认   q 返回" \
      "申请证书|Cloudflare / 阿里云 / 腾讯云 / 华为云 / HTTP" \
      "查看证书列表|到期时间 · 剩余天数" \
      "手动续签|强制续一次，验证流程是否通" \
      "配置自动续签|每天检查，到期自动续" \
      "显示引用片段|复制到 nginx 配置里用" \
      "返回上级"; then
      return 0
    fi

    echo
    case "$MENU_RESULT" in
      0) acme_issue || true ;;
      1) acme_list || true ;;
      2) acme_renew || true ;;
      3) acme_cron || true ;;
      4) acme_snippet || true ;;
      5) return 0 ;;
    esac
    echo
    read -r -p "按回车返回..." _ || return 0
  done
}

# ============================================================
# 命令: channel（版本通道）
# ============================================================
channel_pin_version() {
  local v
  printf '    输入版本号（如 1.30.7，留空取消）: '
  read -r v || return 0
  v=$(trim "${v-}")
  if [ -z "$v" ]; then
    info "已取消"
    return 0
  fi
  if ! printf '%s' "$v" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    warn "格式不对：$v，要 1.30.7 这样"
    return 0
  fi
  NGINX_CHANNEL=$v
  save_tool_conf
  ok "已锁定 ${v}，install 时只编这个版本"
  info "想恢复自动跟随，重新选 stable 或 mainline"
}

channel_show_latest() {
  local s m cur
  s=$(remote_latest_version stable 2>/dev/null || true)
  m=$(remote_latest_version mainline 2>/dev/null || true)
  cur=$(installed_version)
  if [ -z "$s" ] && [ -z "$m" ]; then
    warn "查不到官方版本（网络受限）"
    return 0
  fi
  panel_box "官方最新版" \
    "$(kv stable "${s:-查询失败}")" \
    "$(kv mainline "${m:-查询失败}")" \
    "$(kv 已装 "${cur:-未安装}")" \
    "$(kv 当前设置 "$(channel_label)")"
}

do_channel_menu() {
  local cur
  while true; do
    page_head "版本通道" "当前 $(channel_label)"
    echo
    cur=$(installed_version)
    info "已装 ${cur:-未安装}"

    if ! select_menu "↑↓ 移动   ↵ 确认   q 返回" \
      "stable|跟随官方稳定版，补丁优先（推荐生产）" \
      "mainline|跟随官方主线版，新特性优先" \
      "锁定版本|固定在一个具体版本，不再自动跟" \
      "查看最新|联网查两个通道当前版本" \
      "返回"; then
      echo
      return 0
    fi

    echo
    case "$MENU_RESULT" in
      0)
        NGINX_CHANNEL=stable
        save_tool_conf
        ok "已设为 stable：每次 install 自动查最新稳定版"
        ;;
      1)
        NGINX_CHANNEL=mainline
        save_tool_conf
        ok "已设为 mainline：每次 install 自动查最新主线版"
        ;;
      2) channel_pin_version ;;
      3) channel_show_latest ;;
      4) return 0 ;;
    esac

    if [ "$MENU_RESULT" -le 3 ]; then
      printf '\n'
      read -r -p "  按回车返回..." _ || return 0
    fi
  done
}

# ============================================================
# 命令: mirror（下载源）
# ============================================================
do_mirror_speedtest() {
  local ver u t
  ver=$(installed_version)
  [ -n "$ver" ] || ver=$NGINX_FALLBACK_VERSION
  sec "各源延迟（测 nginx-${ver}.tar.gz）"
  for u in "${MIRROR_NGINX[@]}"; do
    t=$(mirror_latency "$u" "$ver")
    if [ "$t" = "$LATENCY_DEAD" ]; then
      printf '  %s✗%s  %s %s不可达%s\n' "$C_RED" "$C_RST" \
        "$(pad_dw "$(mirror_name "$u")" 8)" "$C_DIM" "$C_RST"
    else
      printf '  %s✓%s  %s %s%.2fs%s\n' "$C_GRN" "$C_RST" \
        "$(pad_dw "$(mirror_name "$u")" 8)" "$C_DIM" "$t" "$C_RST"
    fi
  done
  if [ "$NGINX_MIRROR" != "auto" ]; then
    info "当前固定用 $(mirror_name "$NGINX_MIRROR")，其余做后备"
  else
    info "当前自动测速，每次 install 按上面的顺序重排"
  fi
}

mirror_custom_url() {
  local u
  printf '    镜像地址（如 https://mirror.example.com/nginx，留空取消）: '
  read -r u || return 0
  u=$(trim "${u-}")
  u=${u%/}
  if [ -z "$u" ]; then
    info "已取消"
    return 0
  fi
  if ! printf '%s' "$u" | grep -qE '^https?://'; then
    warn "要以 http:// 或 https:// 开头"
    return 0
  fi
  NGINX_MIRROR=$u
  save_tool_conf
  ok "已切换到 $u"
  info "其余内置源仍会作为后备"
}

do_mirror_menu() {
  local u cur
  while true; do
    page_head "镜像源" "当前 $(mirror_label)"
    echo
    cur=$(installed_version)
    info "已装 ${cur:-未安装}"

    if ! select_menu "↑↓ 移动   ↵ 确认   q 返回" \
      "自动测速|每次 install 测延迟，最快的先用（推荐）" \
      "华为云|mirrors.huaweicloud.com" \
      "搜狐|mirrors.sohu.com" \
      "官方|nginx.org" \
      "自定义|填自己的镜像地址" \
      "测速|看各源现在有多快" \
      "返回"; then
      echo
      return 0
    fi

    echo
    case "$MENU_RESULT" in
      0)
        NGINX_MIRROR=auto
        save_tool_conf
        ok "已设为自动测速"
        ;;
      1|2|3)
        u=${MIRROR_NGINX[$((MENU_RESULT - 1))]}
        NGINX_MIRROR=$u
        save_tool_conf
        ok "已切换到 $(mirror_name "$u")"
        info "其余源仍作为后备，主源失败会自动换"
        ;;
      4) mirror_custom_url ;;
      5) do_mirror_speedtest ;;
      6) return 0 ;;
    esac

    if [ "$MENU_RESULT" -le 5 ]; then
      printf '\n'
      read -r -p "  按回车返回..." _ || return 0
    fi
  done
}

# ============================================================
# 命令: install
# ============================================================
do_install() {
  STEP_NO=0
  REBUILT=0
  local order="" u

  # 路径判定要在任何写操作之前 —— 装错地方比装失败难收拾得多
  resolve_base

  # 首次安装：问一次路径。已装过的直接沿用（更新场景，不能改路径）
  if [ "$BASE_INSTALLED" = "0" ]; then
    if [ "$BASE_ORPHAN" = "1" ]; then
      # 目录存在但没二进制：不当全新机器处理，让用户确认
      printf '\n'
      warn "$BASE 已存在，但里面没有 nginx 二进制"
      info "可能是上次装了一半，也可能这个目录归别的程序用"
      echo
      printf '    继续会往这个目录里写文件。确认请输入 yes（回车取消）: '
      read -r ans_orphan || return 0
      [ "$(trim "${ans_orphan-}")" = "yes" ] || { info "已取消"; return 0; }
    fi
    ask_install_path
    # 用户可能取消（read 失败），此时 BASE 不该被动过
    [ -n "$BASE" ] || die "安装路径为空，退出"
  else
    info "安装路径 $BASE（沿用现有安装）"
  fi

  setup_apt
  log "确定目标版本"
  resolve_nginx_version
  log "选择下载源"
  resolve_mirrors
  for u in "${MIRRORS_ORDERED[@]}"; do
    order+="$(mirror_name "$u") → "
  done
  info "$(mirror_label)，顺序：${order% → }"
  setup_dirs
  build_nginx
  ensure_conf
  backup_conf
  setup_conf
  setup_user
  fix_pid
  setup_service
  setup_logrotate
  setup_sysctl
  setup_limits

  # 源码目录编译完就没用了，几百 MB 留着占盘；tar 包保留，重编不用重下
  log "清理编译产物"
  local src="$BUILD_DIR/nginx-${NGINX_VERSION}" freed=""
  if [ -d "$src" ]; then
    freed=$(du -sm "$src" 2>/dev/null | cut -f1 || true)
    rm -rf "$src" "$BUILD_DIR/openssl-${OPENSSL_VERSION}" "$BUILD_DIR/zlib-${ZLIB_VERSION}"
    info "已删除源码目录${freed:+，释放 ${freed}MB}"
  else
    info "没有源码目录，跳过"
  fi

  done_msg "安装完成"
  local ver cur
  ver=$("$NGINX_BIN" -v 2>&1 | tr -d '\n')
  cur=$(installed_version)
  panel_box "nginx ${cur:-未知} 已就绪" \
    "$(kv 二进制 "$NGINX_BIN")" \
    "$(kv 主配置 "$CONF_DIR/nginx.conf")" \
    "$(kv 站点配置 "$VHOST_DIR/*.conf")" \
    "$(kv 日志 "$LOGS_DIR/  按天切割，保留 14 天")" \
    "$(kv 证书 "$CERT_DIR/")" \
    "$(kv 备份 "$BACKUP_DIR/")" \
    "$(kv 健康检查 "http://127.0.0.1/healthz")" \
    "$(kv 管理 "systemctl {start|stop|restart|reload|status} nginx")" \
    "$(kv 版本 "$ver")"
  echo
  do_doctor || true
}

# ============================================================
# 命令: repair
# ============================================================
do_repair() {
  STEP_NO=0
  log "修复模式"

  if [ ! -x "$NGINX_BIN" ]; then
    warn "nginx 二进制不存在：$NGINX_BIN"
    info "无法原地修复，转入完整安装"
    do_install
    return 0
  fi

  setup_dirs
  ensure_conf
  backup_conf
  setup_conf
  setup_user
  fix_pid
  setup_service
  setup_logrotate

  done_msg "修复完成"
  info "配置 / 权限 / 服务按当前模板重建，站点配置未改动"
  echo
  do_doctor || true
}

# ============================================================
# 命令: doctor（只读）
# ============================================================
check_perm() {
  local path=$1 want=$2 label=$3 mode
  if [ ! -d "$path" ]; then
    fail "$label 目录不存在：$path"
    return 0
  fi
  mode=$(stat -c '%a' "$path" 2>/dev/null || echo "?")
  if [ -n "$want" ] && [ "$mode" != "$want" ]; then
    fail "$label 权限 $mode，应为 $want：$path"
  else
    ok "$label $mode  $path"
  fi
}

do_doctor() {
  N_FAIL=0
  N_WARN=0
  N_OK=0
  local cver="" cur latest
  page_head "nginx 体检" "只读检查 · 不改动任何东西"

  sec "系统"
  if [ "$OS_FAMILY" = "debian" ] || [ "$OS_FAMILY" = "ubuntu" ]; then
    ok "$OS_NAME"
  else
    warn "$OS_NAME（不在支持范围内，FORCE_OS=1 跳过检查）"
  fi

  sec "二进制"
  if [ -x "$NGINX_BIN" ]; then
    ok "$NGINX_BIN"
    info "$("$NGINX_BIN" -v 2>&1)"
  else
    fail "不存在或不可执行：$NGINX_BIN"
  fi

  sec "版本"
  cur=$(installed_version)
  if [ -n "$cur" ]; then
    ok "当前 ${cur}"
    latest=$(remote_latest_version stable 2>/dev/null || true)
    if [ -z "$latest" ]; then
      info "查不到官方最新版（网络受限），跳过比对"
    elif [ "$cur" = "$latest" ]; then
      ok "已是最新 stable（${latest}）"
    else
      warn "官方 stable 已到 ${latest}，当前 ${cur} → 执行「安装 / 更新」升级"
    fi
  else
    info "未安装，跳过版本比对"
  fi

  sec "配置"
  if [ -f "$CONF_DIR/nginx.conf" ]; then
    cver=$(sed -n 's/.*config-version: *\([0-9][0-9]*\).*/\1/p' "$CONF_DIR/nginx.conf" | head -1)
    if [ -z "$cver" ]; then
      warn "配置无版本标记（旧版模板）→ 执行「安装 / 更新」升级到 v${CONF_VERSION}"
    elif [ "$cver" -lt "$CONF_VERSION" ]; then
      warn "配置版本 v${cver}，最新 v${CONF_VERSION} → 执行「安装 / 更新」升级"
    else
      ok "配置版本 v${cver}"
    fi

    if "$NGINX_BIN" -t -q 2>/dev/null; then
      ok "nginx.conf 语法通过"
    else
      fail "nginx.conf 语法错误"
      "$NGINX_BIN" -t 2>&1 | sed 's/^/         /' || true
    fi
  else
    fail "缺少 $CONF_DIR/nginx.conf"
  fi

  local f
  for f in mime.types fastcgi_params scgi_params uwsgi_params; do
    if [ -f "$CONF_DIR/$f" ]; then
      ok "$f"
    else
      warn "缺少 $CONF_DIR/$f"
    fi
  done

  if ls "$VHOST_DIR"/*.conf >/dev/null 2>&1; then
    ok "conf.d 站点 $(ls "$VHOST_DIR"/*.conf 2>/dev/null | wc -l) 个"
  else
    warn "conf.d 下没有站点配置"
  fi

  sec "用户与权限"
  if id -u "$NGINX_USER" >/dev/null 2>&1; then
    ok "用户 $NGINX_USER 存在"
  else
    fail "用户 $NGINX_USER 不存在"
  fi
  check_perm "$BASE" 755 "BASE"
  check_perm "$LOGS_DIR" "" "logs"
  check_perm "$RUN_DIR" "" "run"
  check_perm "$CACHE_DIR" "" "cache"

  sec "systemd 与服务"
  if [ -f "$SERVICE_FILE" ]; then
    ok "unit 文件存在"
    if grep -q "ExecStart=${NGINX_BIN}$" "$SERVICE_FILE"; then
      ok "ExecStart 指向 $NGINX_BIN"
    else
      fail "ExecStart 路径与当前二进制不一致"
    fi
  else
    fail "缺少 $SERVICE_FILE"
  fi

  if systemctl is-active --quiet nginx 2>/dev/null; then
    ok "服务运行中"
    local mainpid pidfile
    mainpid=$(systemctl show -p MainPID --value nginx 2>/dev/null || echo 0)
    if [ -f "$RUN_DIR/nginx.pid" ]; then
      pidfile=$(cat "$RUN_DIR/nginx.pid" 2>/dev/null || echo "")
      if [ "$pidfile" = "$mainpid" ]; then
        ok "pid 文件与主进程一致（$mainpid）"
      else
        fail "pid 文件($pidfile) 与主进程($mainpid) 不一致"
      fi
    else
      fail "pid 文件缺失，reload 会失败：$RUN_DIR/nginx.pid"
    fi
  else
    fail "服务未运行"
  fi

  sec "生产基线"
  if [ -f "$LOGROTATE_FILE" ]; then
    ok "日志切割已配置"
  else
    warn "日志切割未配置，日志会无限增长"
  fi
  if [ -f "$SYSCTL_FILE" ]; then
    ok "内核参数已配置"
  else
    warn "内核参数未配置"
  fi
  if [ -f "$LIMITS_FILE" ]; then
    ok "句柄上限已配置"
  else
    warn "句柄上限未配置"
  fi
  if grep -q 'server_tokens\s*off' "$CONF_DIR/nginx.conf" 2>/dev/null; then
    ok "版本号已隐藏"
  else
    warn "server_tokens 未关闭，响应头会暴露版本"
  fi

  sec "监听与响应"
  if ss -lntp 2>/dev/null | grep -qE ':80\s'; then
    ok "80 端口监听中"
  else
    warn "80 端口未监听"
  fi
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1/healthz 2>/dev/null) || code=000
  if [ "$code" = "200" ]; then
    ok "健康检查 /healthz 返回 200"
  elif [ -z "$cver" ] || [ "${cver:-0}" -lt "$CONF_VERSION" ]; then
    warn "健康检查 /healthz 返回 $code（配置未升级，升级后才有该端点）"
  else
    warn "健康检查返回 $code"
  fi

  echo
  local verdict
  if [ "$N_FAIL" -eq 0 ] && [ "$N_WARN" -eq 0 ]; then
    verdict="${C_GRN}${C_BOLD}全部通过${C_RST}"
  elif [ "$N_FAIL" -eq 0 ]; then
    verdict="${C_YEL}${N_WARN} 项警告${C_RST} ${C_DIM}· 可执行「修复」${C_RST}"
  else
    verdict="${C_RED}${C_BOLD}${N_FAIL} 项失败${C_RST} ${C_DIM}· ${N_WARN} 项警告 · 执行「修复」${C_RST}"
  fi

  panel_box "体检结果" \
    "$(kv 通过 "${C_GRN}${N_OK}${C_RST} 项")" \
    "$(kv 警告 "${C_YEL}${N_WARN}${C_RST} 项")" \
    "$(kv 失败 "${C_RED}${N_FAIL}${C_RST} 项")" \
    "$(kv 结论 "$verdict")"

  if [ "$N_FAIL" -ne 0 ]; then
    return 1
  fi
  return 0
}

# ============================================================
# 命令: status
# ============================================================
do_status() {
  if [ ! -x "$NGINX_BIN" ]; then
    page_head "运行状态"
    warn "未安装：$NGINX_BIN 不存在"
    info "回主菜单选「安装 / 更新」开始编译"
    return 1
  fi

  page_head "运行状态" "版本 · 进程 · 端口"

  local ver state pid
  ver=$("$NGINX_BIN" -v 2>&1 | sed 's/nginx version: //')
  if systemctl is-active --quiet nginx 2>/dev/null; then
    pid=$(systemctl show -p MainPID --value nginx 2>/dev/null || echo "?")
    state="${C_GRN}运行中${C_RST}  ${C_DIM}pid ${pid}${C_RST}"
  else
    state="${C_YEL}已停止${C_RST}"
  fi

  panel_box "nginx" \
    "$(kv 版本 "$ver")" \
    "$(kv 状态 "$state")" \
    "$(kv 二进制 "$NGINX_BIN")" \
    "$(kv 主配置 "$CONF_DIR/nginx.conf")" \
    "$(kv 站点 "$VHOST_DIR")" \
    "$(kv 日志 "$LOGS_DIR/")"

  echo
  sec "端口监听"
  if ss -lntp 2>/dev/null | grep -qE ':(80|443)\s'; then
    ss -lntp 2>/dev/null | grep -E ':(80|443)\s' | sed 's/^/  /'
  else
    warn "未监听 80 / 443"
  fi
}

# ============================================================
# 运维: 外网访问排查
# ============================================================
do_netcheck() {
  STEP_NO=0
  page_head "外网访问排查" "逐层定位打不开的原因"

  local code pubip is_tencent=0 listening=0

  log "端口监听"
  if ss -lntp 2>/dev/null | grep -qE ':80\s'; then
    listening=1
    ss -lntp 2>/dev/null | grep -E ':(80|443)\s' | sed 's/^/    /'
  else
    warn "80 未监听 → 服务没起来，或监听地址不是 0.0.0.0"
  fi

  log "本机回环访问"
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1/ 2>/dev/null) || code=000
  info "http://127.0.0.1/  →  HTTP ${code}"

  log "公网 IP"
  pubip=$(curl -s -m 5 http://metadata.tencentyun.com/latest/meta-data/public-ipv4 2>/dev/null || true)
  if [ -n "$pubip" ]; then
    is_tencent=1
    info "${pubip}  （腾讯云 CVM）"
  else
    pubip=$(curl -s -m 5 https://api.ipify.org 2>/dev/null || true)
    info "${pubip:-未获取到（可能无法访问外网）}"
  fi

  if [ -n "$pubip" ]; then
    log "本机经公网 IP 访问"
    local pcode
    pcode=$(curl -s -o /dev/null -w '%{http_code}' -m 5 "http://${pubip}/" 2>/dev/null) || pcode=000
    info "http://${pubip}/  →  HTTP ${pcode}"
    code=$pcode
  fi

  log "系统防火墙"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw status | sed 's/^/    /'
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -q running; then
    firewall-cmd --list-all 2>/dev/null | sed 's/^/    /'
  else
    local rules
    rules=$(iptables -S INPUT 2>/dev/null | grep -vE '^-P INPUT ACCEPT$' | head -10 || true)
    if [ -z "$rules" ]; then
      info "无自定义规则，默认放行"
    else
      echo "$rules" | sed 's/^/    /'
    fi
  fi

  log "站点文件"
  if [ -d "$INSTALL_DIR/html" ]; then
    ls -l "$INSTALL_DIR/html" 2>/dev/null | head -6 | sed 's/^/    /'
  else
    warn "$INSTALL_DIR/html 不存在"
  fi
  if [ -f "$INSTALL_DIR/html/index.html" ]; then
    info "index.html 存在（$(stat -c%s "$INSTALL_DIR/html/index.html" 2>/dev/null || echo "?") 字节）"
  else
    warn "没有 index.html → 访问 / 会 403 或 404"
  fi

  log "根路径实际返回"
  local body
  body=$(curl -s -m 5 http://127.0.0.1/ 2>/dev/null) || body=""
  if [ -n "$body" ]; then
    printf '%s\n' "$body" | head -3 | sed 's/^/    /'
  else
    info "无响应"
  fi

  sec "结论"
  if [ "$listening" = "0" ]; then
    fail "80 端口没有监听 → nginx 没在跑，跟外网无关"
    info "处理：选「修复」或「重载 / 重启」，再看 error.log"
  elif [ "$code" = "000" ]; then
    fail "80 在监听，但走公网 IP 打不通 → 系统防火墙拦截"
    info "处理：ufw allow 80/tcp  或  iptables -I INPUT -p tcp --dport 80 -j ACCEPT"
  elif [ "$code" = "200" ]; then
    ok "服务器本机经公网 IP 可访问，nginx 正常"
    if [ "$is_tencent" = "1" ]; then
      warn "外网打不开 → 腾讯云安全组未放行 80 端口（最常见）"
      info "处理：控制台 → 云服务器 → 安全组 → 入站规则 → 放行 TCP:80、TCP:443"
    else
      warn "外网打不开 → 检查云厂商安全组 / 网络 ACL"
    fi
  else
    warn "返回 HTTP ${code}，服务在但页面有问题"
    info "处理：选「查看日志」看 error.log"
  fi
}

# ============================================================
# 运维: 查看日志
# ============================================================
do_view_logs() {
  page_head "查看日志"

  if ! select_menu "↑↓ 移动   ↵ 确认   q 返回" \
    "access.log|访问日志，谁来了、返回什么状态码" \
    "error.log|错误日志，出问题先看这个"; then
    return 0
  fi

  local f=$LOGS_DIR/access.log
  if [ "$MENU_RESULT" = "1" ]; then
    f=$LOGS_DIR/error.log
  fi

  page_head "$(basename "$f")" "最后 50 行"
  if [ -f "$f" ]; then
    tail -n 50 "$f" | sed 's/^/  /'
  else
    warn "文件不存在：$f"
  fi
}

# ============================================================
# 运维: 重载 / 重启
# ============================================================
do_reload() {
  page_head "重载 / 重启"

  if ! select_menu "↑↓ 移动   ↵ 确认   q 返回" \
    "reload|平滑重载，连接不断，改完配置用这个" \
    "restart|完全重启，连接会断，进程卡死时用"; then
    return 0
  fi

  echo
  if ! "$NGINX_BIN" -t -q 2>/dev/null; then
    fail "配置校验失败，已中止"
    "$NGINX_BIN" -t 2>&1 | sed 's/^/      /' || true
    return 1
  fi
  ok "配置校验通过"

  if [ "$MENU_RESULT" = "1" ]; then
    if systemctl restart nginx; then ok "已重启"; else fail "重启失败，看 error.log"; fi
  else
    if systemctl reload nginx; then ok "已重载"; else fail "重载失败，看 error.log"; fi
  fi
}

# ============================================================
# 运维: 备份配置
# ============================================================
do_backup() {
  page_head "备份配置"
  local dir="$BACKUP_DIR/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$dir"
  cp -a "$CONF_DIR/." "$dir/" 2>/dev/null || true
  ok "已备份到 $dir"
  echo
  info "现有备份："
  ls -1dt "$BACKUP_DIR"/*/ 2>/dev/null | head -10 | sed 's|.*/|    &|' | sed 's|/$||' || echo "    无"
}

# ============================================================
# 运维: 回滚二进制
# ============================================================
do_rollback() {
  page_head "回滚" "切回之前备份的二进制"
  local cur f i
  cur=$(installed_version)

  local -a bins=() names=()
  for f in "$BACKUP_DIR"/nginx-*.bin; do
    [ -f "$f" ] || continue
    bins+=("$f")
    names+=("$(basename "$f" .bin | sed 's/^nginx-//')")
  done

  if [ "${#names[@]}" -eq 0 ]; then
    warn "没有可回滚的二进制备份"
    info "每次升级会把旧二进制存到 $BACKUP_DIR/nginx-<版本>.bin"
    return 0
  fi

  panel_box "当前版本" \
    "$(kv 已装 "${cur:-未知}")" \
    "$(kv 备份 "${#names[@]} 份")"
  echo

  local -a items=()
  for i in "${!names[@]}"; do
    if [ "${names[$i]}" = "$cur" ]; then
      items+=("${names[$i]}|和当前版本相同")
    else
      items+=("${names[$i]}|$(date -r "${bins[$i]}" '+%m-%d %H:%M' 2>/dev/null || echo '')")
    fi
  done

  if ! select_menu "↑↓ 移动   ↵ 确认   q 返回" "${items[@]}"; then
    echo
    return 0
  fi

  local pick=${bins[$MENU_RESULT]} ver=${names[$MENU_RESULT]}
  if [ "$ver" = "$cur" ]; then
    info "和当前版本一样，不用回滚"
    return 0
  fi

  echo
  printf '    即将把二进制换成 %s，服务会重启（中断约 1 秒）\n' "$ver"
  local ans
  read -r -p "    确认请输入 yes: " ans || return 0
  if [ "$(trim "${ans-}")" != "yes" ]; then
    info "已取消"
    return 0
  fi

  # 当前这把也留一份，回滚之后想再滚回来还有得选
  if [ -x "$NGINX_BIN" ] && [ -n "$cur" ]; then
    cp -a "$NGINX_BIN" "$BACKUP_DIR/nginx-${cur}.bin" 2>/dev/null || true
  fi

  # 正在运行的二进制不能覆盖写（Text file busy），先改名让出路径再放新的
  local old="${NGINX_BIN}.rollback-old"
  mv -f "$NGINX_BIN" "$old" 2>/dev/null || true
  if ! cp -a "$pick" "$NGINX_BIN"; then
    warn "写入失败，恢复原来的二进制"
    [ -f "$old" ] && mv -f "$old" "$NGINX_BIN"
    return 1
  fi
  chmod 755 "$NGINX_BIN"
  chown root:root "$NGINX_BIN"
  rm -f "$old"

  if ! systemctl restart nginx; then
    diagnose
    warn "重启失败，二进制已经是 ${ver}，多半是配置不兼容这个版本"
    return 1
  fi

  ok "已回滚到 $(installed_version)"
  info "只换了二进制，配置没动。要连配置一起恢复，从 $BACKUP_DIR/ 挑一份覆盖回去"
}

# ============================================================
# 运维: 一键卸载
# ============================================================
do_uninstall() {
  local ans keep ts archive confirm
  STEP_NO=0
  page_head "卸载 nginx" "会清掉本脚本装的全部内容"

  panel_box "将删除" \
    "$(kv 数据目录 "$BASE")" \
    "          └ 二进制 / 配置 / 日志 / 证书 / 备份 / acme.sh" \
    "$(kv 服务单元 "$SERVICE_FILE")" \
    "$(kv 日志切割 "$LOGROTATE_FILE")" \
    "$(kv 内核参数 "$SYSCTL_FILE")" \
    "$(kv 句柄限制 "$LIMITS_FILE")" \
    "$(kv 定时任务 "acme.sh 每天自动续签")" \
    "$(kv 系统用户 "$NGINX_USER")"
  echo
  info "不会动：apt 装的软件包、其它程序、系统防火墙规则"
  echo

  if [ "${FORCE_YES:-0}" != "1" ]; then
    read -r -p "  确认卸载请输入 yes（直接回车取消）: " ans || return 0
    confirm=$(trim "${ans-}")
    if [ "$confirm" != "yes" ]; then
      info "已取消，什么都没删"
      return 0
    fi
    echo
    read -r -p "  先把 配置 / 证书 / 备份 打包到 /root 留档？[Y/n]: " keep || return 0
    keep=$(trim "${keep-}")
  else
    keep="y"
  fi

  if [ "${keep:-y}" != "n" ] && [ "${keep:-y}" != "N" ]; then
    ts=$(date +%Y%m%d-%H%M%S)
    archive=/root/nginx-uninstall-${ts}.tar.gz
    log "打包留档"
    if [ -d "$BASE" ]; then
      local -a items=()
      local sub
      for sub in conf cert backup; do
        [ -d "$BASE/$sub" ] && items+=("$sub") || true
      done
      if [ "${#items[@]}" -gt 0 ]; then
        tar -czf "$archive" -C "$BASE" "${items[@]}" 2>/dev/null || true
      fi
    fi
    if [ -s "$archive" ]; then
      chmod 600 "$archive" 2>/dev/null || true
      ok "$archive  （$(du -h "$archive" | cut -f1)，含私钥，权限 600）"
    else
      warn "没打包成功，继续删除。证书会一起没，后面要重新申请"
      archive=""
    fi
  fi

  log "停止并禁用服务"
  systemctl stop nginx 2>/dev/null || true
  systemctl disable nginx 2>/dev/null || true
  ok "服务已停止并取消开机自启"

  log "删除 systemd 单元"
  rm -f "$SERVICE_FILE"
  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed nginx 2>/dev/null || true
  ok "$SERVICE_FILE"

  log "删除日志切割 / 内核调优 / 句柄限制"
  rm -f "$LOGROTATE_FILE" "$SYSCTL_FILE" "$LIMITS_FILE"
  sysctl --system >/dev/null 2>&1 || true
  ok "logrotate / sysctl.d / limits.d 已清理"

  log "移除证书自动续签任务"
  if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -qF "$ACME_HOME"; then
    crontab -l 2>/dev/null | grep -vF "$ACME_HOME" | crontab - 2>/dev/null || true
    ok "已移除"
  else
    info "没有相关任务，跳过"
  fi

  log "删除数据目录"
  # 路径现在可配置了，卸载里那条 rm -rf 的风险跟着变大。
  # 除了空值和 /，还要拦一级目录和本脚本自己的默认路径被误解析的情况。
  if [ -z "${BASE:-}" ]; then
    fail "BASE 变量为空，拒绝删除"
    return 1
  fi
  if [ "$BASE" = "/" ] || base_is_too_shallow "$BASE"; then
    fail "BASE 路径异常（$BASE），拒绝删除"
    info "只允许删除二级及以上目录，例如 /data/nginx"
    return 1
  fi
  # 真正 rm 之前再核对一次：这个目录是不是本脚本装的
  if [ -d "$BASE" ] && [ ! -x "$NGINX_BIN" ]; then
    warn "$BASE 里没有 nginx 二进制（$NGINX_BIN）"
    info "这可能不是本脚本的安装目录"
    echo
    read -r -p "         确认仍要删除请输入 delete: " ans2 || return 1
    [ "$(trim "${ans2-}")" = "delete" ] || { info "已跳过"; return 0; }
  fi
  local skip_dir=0
  if [ -d "$BASE" ]; then
    if [ -f "$CONF_DIR/nginx.conf" ] && ! grep -q "$MARKER" "$CONF_DIR/nginx.conf" 2>/dev/null; then
      warn "$CONF_DIR/nginx.conf 里没有 $MARKER 标记"
      info "这个目录可能不是本脚本建的"
      echo
      read -r -p "         确认要删请输入 delete: " ans || skip_dir=1
      if [ "$(trim "${ans-}")" != "delete" ]; then
        skip_dir=1
      fi
    fi
    if [ "$skip_dir" = "1" ]; then
      info "已跳过，$BASE 原样保留"
    else
      rm -rf "$BASE"
      ok "$BASE 已删除"
    fi
  else
    info "$BASE 不存在，跳过"
  fi

  # 路径记录必须删。留着的话下次 install 会读到这条，以为已装在这，
  # 结果装到空目录里；而且和 systemd 单元对不上时会直接报冲突。
  if [ -f "$PATH_CONF" ]; then
    rm -f "$PATH_CONF" && ok "已删除路径记录 $PATH_CONF"
  fi

  log "删除系统用户"
  if id "$NGINX_USER" >/dev/null 2>&1; then
    if command -v pgrep >/dev/null 2>&1 && pgrep -u "$NGINX_USER" >/dev/null 2>&1; then
      warn "用户 $NGINX_USER 还有进程在跑，先保留"
    elif userdel "$NGINX_USER" 2>/dev/null; then
      groupdel "$NGINX_USER" 2>/dev/null || true
      ok "用户 $NGINX_USER 已删除"
    else
      warn "用户 $NGINX_USER 删不掉，需要时手动执行：userdel $NGINX_USER"
    fi
  else
    info "用户 $NGINX_USER 不存在，跳过"
  fi

  log "回收端口"
  if ss -lntp 2>/dev/null | grep -qE ':(80|443)\s'; then
    warn "80 / 443 还有别的程序在监听（不是 nginx，未处理）"
    ss -lntp 2>/dev/null | grep -E ':(80|443)\s' | sed 's/^/       /'
  else
    ok "80 / 443 已释放"
  fi

  echo
  local -a tail_lines=()
  if [ -n "${archive:-}" ]; then
    tail_lines+=("$(kv 留档 "$archive")")
    tail_lines+=("$(kv 恢复 "解开放回 $BASE，再执行「安装 / 更新」")")
  fi
  tail_lines+=("$(kv 重装 "重新执行本脚本即可")")
  panel_box "卸载完成" "${tail_lines[@]}"
}

# ============================================================
# 交互菜单
# ============================================================
menu_status_line() {
  if [ ! -x "$NGINX_BIN" ]; then
    printf '%s●%s  未安装' "$C_GRY" "$C_RST"
    return 0
  fi
  local pid
  if systemctl is-active --quiet nginx 2>/dev/null; then
    pid=$(systemctl show -p MainPID --value nginx 2>/dev/null || echo "?")
    printf '%s●%s  %s运行中%s  %spid %s%s' "$C_GRN" "$C_RST" "$C_GRN" "$C_RST" "$C_DIM" "$pid" "$C_RST"
  else
    printf '%s●%s  %s已安装，未运行%s' "$C_YEL" "$C_RST" "$C_YEL" "$C_RST"
  fi
}

interactive_menu() {
  local cur
  while true; do
    cur=$(installed_version)
    page_head "nginx ${cur:-未安装}  ·  管理控制台"
    printf '    %s  %s·%s  %s%s%s\n' "$(menu_status_line)" "$C_DIM" "$C_RST" \
      "$C_DIM" "$BASE  ·  通道 $(channel_label) · 源 $(mirror_label)" "$C_RST"
    echo

    if ! select_menu "↑↓ 移动   ↵ 确认   q 退出" \
      "安装 / 更新|查最新版 · 编译 · 生产基线 · 开机自启" \
      "版本通道|stable / mainline / 锁定具体版本" \
      "镜像源|自动测速 / 指定 / 自定义" \
      "修复|重建配置、权限、服务" \
      "体检|只读检查，不改动任何东西" \
      "运行状态|版本、进程、端口监听" \
      "证书管理|申请 · 续签 · 到期查看" \
      "查看日志|access / error" \
      "重载 / 重启|改完配置用重载" \
      "回滚|切回之前备份的二进制" \
      "备份配置|打包 conf 目录" \
      "外网访问排查|端口、防火墙、公网 IP" \
      "卸载|停服务，清掉本脚本装的全部内容" \
      "退出"; then
      echo
      return 0
    fi

    echo
    case "$MENU_RESULT" in
      0) do_install ;;
      1) do_channel_menu ;;
      2) do_mirror_menu ;;
      3) do_repair ;;
      4) do_doctor || true ;;
      5) do_status || true ;;
      6) do_cert_menu || true ;;
      7) do_view_logs || true ;;
      8) do_reload || true ;;
      9) do_rollback || true ;;
      10) do_backup || true ;;
      11) do_netcheck || true ;;
      12) do_uninstall || true ;;
      13) info "已退出"; return 0 ;;
    esac

    echo
    if [ -t 0 ]; then
      printf '  %s按回车返回菜单%s' "$C_DIM" "$C_RST"
      read -r _ || return 0
      printf '\n'
    fi
  done
}

# ============================================================
# 入口
# ============================================================
main() {
  local arg1=${1:-}

  case "$arg1" in
    help|-h|--help)
      usage
      return 0
      ;;
  esac

  [ "$(id -u)" = "0" ] || die "请用 root 运行"

  # 发行版检查放在所有实际动作之前。help 已经在上面的分支返回了，
  # 所以任何系统都能看帮助，只有真要动系统时才拦
  detect_os
  # 卸载和只读命令不卡发行版：用 FORCE_OS 装上去的机器，必须还能查状态、还能卸干净
  case "$arg1" in
    uninstall|status|doctor) ;;
    *) require_supported_os ;;
  esac

  # 先判定这次操作哪一份安装，再读 tool.conf（它就在 BASE 下面）——
  # 顺序反了会拿默认路径去读，装了非默认路径的机器就读不到自己的配置
  resolve_base

  # 菜单里存过的版本通道 / 镜像源，命令行没指定时生效
  load_tool_conf

  # 不带参数：有终端就进菜单，无终端（管道/CI）直接安装
  if [ $# -eq 0 ]; then
    if [ -t 0 ]; then
      interactive_menu
    else
      do_install
    fi
    return 0
  fi

  case "$arg1" in
    install)   do_install ;;
    repair)    do_repair ;;
    doctor)    do_doctor || exit 1 ;;
    status)    do_status || exit 1 ;;
    uninstall) do_uninstall ;;
    *)
      echo "未知命令: ${arg1}" >&2
      echo
      usage
      exit 1
      ;;
  esac
}

main "$@"
