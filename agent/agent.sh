#!/bin/sh
# ============================================================================
# Node Panel Agent · POSIX shell 实现
#
# 设计目标：任何主流 Linux（Debian / Ubuntu / CentOS / Rocky / Alpine …）
# 不装任何额外运行时就能跑，空闲时几乎不占内存 —— 64MB 的 Alpine 小鸡也扛得住。
#
#   · 不依赖 Node / Python / jq，只用 busybox 都有的 sh + sed + awk + base64
#   · 不常驻内存：脚本本体常驻约 2MB，配置与流量采集都在子进程里做完即释放
#   · 配置由面板编译成 shell 配置包下发（见 lib/agentBundle.js），本脚本只负责
#     「比对 hash → 执行配置包 → 收敛服务 → 端口自检 → 采流量上报」
#   · Hysteria2 用 pid 文件自己托管，不依赖 systemd / OpenRC 的模板单元
#
# 环境变量（写在同目录 agent.env，或用环境变量覆盖）：
#   PANEL_URL        面板地址，必填
#   AGENT_TOKEN      服务器 token 或独立节点 token，必填
#   INTERVAL         轮询间隔秒数，默认 60
#   XRAY_CONFIG      Xray 配置路径，默认 /usr/local/etc/xray/config.json
#   XRAY_ALIAS       Xray 的本地伪装名（二进制/服务/进程名），默认 xray。
#                    0.1.9 起部署脚本全新安装时默认 webcore：二进制、systemd 单元、
#                    配置目录全部换成这个名字，机器上看不到「xray」字样；
#                    老机器 agent.env 没写这一项，就继续用官方名，互不影响
#   RELOAD_CMD       重载 Xray 的命令，默认自动探测
#   SOCK_CMD         端口自检用的命令，默认自动用 ss / netstat（每行「协议 本地地址」）
#   HYSTERIA_DIR     Hysteria2 配置目录，默认 /etc/hysteria（伪装部署为 /etc/streamd）
#   HYSTERIA_BIN     hysteria 可执行文件，默认 /usr/local/bin/hysteria（伪装部署为
#                    /usr/local/bin/streamd —— 名字改了，二进制本身没动）
#   HOP_AUTO_INSTALL 本机既没有 nft 也没有 iptables 时自动装一个（apk / apt / dnf …），
#                    默认 1。端口跳跃是「装了 NAT 规则才生效」的功能，Alpine 的最小
#                    系统两个都没有；设成 0 就只记日志，完全不碰包管理器
#   ORPHAN_GRACE     面板回 401 持续多少秒后转低频重试，默认 21600（6 小时）。
#                    401 的含义是「面板上没有这个 token 了」（服务器 / 节点记录被删，
#                    或 token 被重置），和「连不上面板」是两回事 —— 后者永远按正常
#                    间隔重试，绝不能因为网络抖动就降低一台活节点的轮询频率
#   ORPHAN_INTERVAL  转低频之后的轮询间隔秒数，默认 1800（30 分钟）
#   STATE_DIR        状态目录，默认 /opt/nodepanel
#   RUN_DIR          运行时目录（pid），默认 /run/nodepanel
#   LOG_DIR          日志目录，默认 /var/log/nodepanel
#
# 用法：
#   sh agent.sh            常驻循环（systemd / OpenRC 用这个）
#   sh agent.sh --once     只跑一轮（cron 用这个）
#   sh agent.sh --uninstall [--purge]
#                          在本机把自己卸干净（不联网、不依赖面板）
#   sh agent.sh --version
# ============================================================================

# 版本号和面板 package.json 保持一致：部署脚本会把这一行替换成面板当前版本，
# 面板据此判断「agent 是不是该重新部署了」，两边版本号必须同一处来源
VERSION='0.2.10'

SELF_DIR=$(dirname "$0")
# 自更新要原子替换「自己」，所以必须拿到绝对路径（cron 里 $0 常常是相对路径）
SELF_PATH=$0
case "$SELF_PATH" in
  /*) : ;;
  *) SELF_PATH=$(cd "$SELF_DIR" 2>/dev/null && pwd)/$(basename "$0") ;;
esac
# 自更新后 exec 重启要用同一批参数，函数里的 $@ 不是脚本参数
RUN_ARGS="$*"
ENV_FILE=${AGENT_ENV:-$SELF_DIR/agent.env}

# 本轮「配置应用结果」的聚合状态，回执用。
# 这几个变量由 reload_xray / hy_sync / probe_ports 写入，tick() 读完就重置。
#   RC_OK    1=一切正常，0=有失败（面板上标红）
#   RC_XRAY  ok / fail / skip
#   RC_HY    「跑起来的实例数/期望实例数」，没有 Hysteria2 节点时为空
#   RC_HOP   「装上的跳跃规则数/期望数」，没开端口跳跃时为空
#   BAD_PORTS 本轮没在监听的端口（tcp:42000,udp:8443），面板据此报「端口未监听」
RC_OK=1
RC_XRAY=''
RC_HY=''
RC_HY_FAIL=''
RC_HOP=''
RC_ERR=''
BAD_PORTS=''
# reload / start 之后端口 bind 需要一点时间，自检前先等一下
NP_JUST_RESTARTED=0

# 读 agent.env 里的 key=value，但**绝不 source 它**。
# 原因：值里带空格时（RELOAD_CMD=systemctl restart xray），source 会把空格后面那截
# 当成另一条命令去执行，日志里就会一直刷
#   /opt/nodepanel/agent.sh: . /opt/nodepanel/agent.env: restart: not found
# 而且 RELOAD_CMD 会被悄悄清空，Xray 再也重载不了。
env_read() {
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$ENV_FILE" 2>/dev/null \
    | tr -d '\r' \
    | tail -n 1 \
    | sed "s/[[:space:]]*$//; s/^'\(.*\)'$/\1/; s/^\"\(.*\)\"$/\1/"
}

if [ -f "$ENV_FILE" ]; then
  for _env_key in PANEL_URL PANEL_URL_BACKUP AGENT_TOKEN INTERVAL XRAY_ALIAS XRAY_CONFIG RELOAD_CMD HYSTERIA_DIR \
                  KERNEL STATS_BIN \
                  HYSTERIA_BIN HYSTERIA_AUTO_INSTALL HOP_AUTO_INSTALL STATE_DIR RUN_DIR LOG_DIR \
                  HTTP_TIMEOUT LOG_MAX RELAY_ONLY FAILOVER_AFTER BACKOFF_MAX \
                  ACME_SH ACME_EMAIL REPORT_IP SOCK_CMD ORPHAN_GRACE ORPHAN_INTERVAL DISABLED_INTERVAL; do
    _env_val=$(env_read "$_env_key")
    [ -n "$_env_val" ] || continue
    # 赋值语境下不做分词，带空格的值能原样存进变量
    eval "$_env_key=\$_env_val"
  done
fi

PANEL_URL=${PANEL_URL:-}
# 备用面板地址（0.1.5x）：主地址连续取不到配置时切过去。
# 部署脚本会写一份，之后**以面板下发的 NP_BACKUP_URL 为准**（state.env）——
# 主地址已经断了的时候没法重跑部署命令，改配置只能在面板上改完等下发的下一轮生效。
PANEL_URL_BACKUP=${PANEL_URL_BACKUP:-}
# 连续失败几次切一次；退避上限（秒）。两者都按「次数」而不是时间算，
# 因为 INTERVAL 本身可以被改，按时间算会让切点漂移。
FAILOVER_AFTER=${FAILOVER_AFTER:-3}
BACKOFF_MAX=${BACKOFF_MAX:-900}
AGENT_TOKEN=${AGENT_TOKEN:-}
# 中转机：只同步端口转发规则，完全不碰 Xray / Hysteria2 / 证书 / 端口跳跃
RELAY_ONLY=${RELAY_ONLY:-0}
INTERVAL=${INTERVAL:-60}
XRAY_ALIAS=${XRAY_ALIAS:-xray}
XRAY_CONFIG=${XRAY_CONFIG:-/usr/local/etc/xray/config.json}
# 节点内核代号（0.2.0）：netcore = sing-box 的伪装名（下发面统一用代号，
# agent.env 里 cat 不出内核）。agent.env 是部署时的初始值；state.env 每轮下发的
# NP_KERNEL 优先（面板权威，见 kernel_id）。变量名沿用 XRAY_* 是历史兼容：
# netcore 机器上 $XRAY_BIN 指向 sing-box、$XRAY_CONFIG 就是 sing-box 的配置
KERNEL=${KERNEL:-xray}
# 统计查询客户端（netcore 机器用）：部署时装的 Xray CLI 路径，Xray 机器恒空
STATS_BIN=${STATS_BIN:-}
HYSTERIA_DIR=${HYSTERIA_DIR:-/etc/hysteria}
HYSTERIA_BIN=${HYSTERIA_BIN:-/usr/local/bin/hysteria}
# 配置包（bundle）是「sh 子进程」执行的：不 export 的话，里面引用的
# $XRAY_CONFIG / $XRAY_ALIAS（内核切换闸探测二进制身份用）/ $HYSTERIA_DIR /
# $HYSTERIA_BIN 全是空的，文件会写到别处去
export XRAY_ALIAS XRAY_CONFIG HYSTERIA_DIR HYSTERIA_BIN
# 有 hy2 实例却没有二进制时自己装一个（见 hy_install）；关掉就只记日志
HYSTERIA_AUTO_INSTALL=${HYSTERIA_AUTO_INSTALL:-1}
# 端口跳跃缺 nft/iptables 时自己装一个（见 hop_install_backend）；关掉就只记日志
HOP_AUTO_INSTALL=${HOP_AUTO_INSTALL:-1}
STATE_DIR=${STATE_DIR:-/opt/nodepanel}
RUN_DIR=${RUN_DIR:-/run/nodepanel}
LOG_DIR=${LOG_DIR:-/var/log/nodepanel}
# 配置包（bundle）按 $STATE_DIR 写 state.env / changed.env —— 伪装部署时目录不是
# /opt/nodepanel，不 export 的话 bundle 只能退回面板算好的兜底值（这里同步给它是
# 为了让「机器自己说了算」这条原则在两侧一致）
export STATE_DIR
HTTP_TIMEOUT=${HTTP_TIMEOUT:-15}
LOG_MAX=${LOG_MAX:-5242880}
# 关掉公网 IP 上报：面板在反代后面、或者只想手动填地址时用
REPORT_IP=${REPORT_IP:-1}
# 401 宽限期与降级后的轮询间隔。宽限期要足够长：面板换域名、临时迁移、从备份恢复
# 都可能让 token 短暂对不上，几分钟的宽限会把一整片节点误判成「已被删除」
ORPHAN_GRACE=${ORPHAN_GRACE:-21600}
ORPHAN_INTERVAL=${ORPHAN_INTERVAL:-1800}
# 面板上停用这台服务器之后的轮询间隔：1 小时问一次「有没有重新启用」。
# 停用期间不重载服务、不做端口自检（见 apply_services / probe_ports）。
DISABLED_INTERVAL=${DISABLED_INTERVAL:-3600}

# 401 状态：0=正常；1=已过宽限期，本轮起转低频重试
NP_ORPHAN=0
# 本轮取包拿到的 HTTP 状态码（000 = 连不上 / 拿不到），由 fetch_bundle 写入
NP_HTTP_CODE=''

# 看版本不需要配置：装好没装好、装的是哪一版，先问这个最省事
# log 必须定义在这个 case 之前：--uninstall 分支第一句就要用它，
# 而它原本在 200 行之后才定义，卸载时会先报一句 `log: not found`（不影响结果但很难看）
log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

case "${1:-}" in
  --version | -v)
    echo "nodepanel-agent $VERSION (shell)"
    exit 0
    ;;
  --uninstall)
    CURRENT_ACTION=uninstall
    log "开始卸载：主动停止 agent（原因：执行了 --uninstall）"
    # 卸载会删掉脚本自己所在的目录：先把自己拷到 /tmp 再 exec，
    # 免得某些 shell 边读边执行时读到已经被 unlink 的文件。
    # 真正的清理逻辑在 np_uninstall（文件末尾），这里只负责换个安全的位置执行它
    _np_tmp="/tmp/.nodepanel-uninstall.$$"
    if cp -f "$SELF_PATH" "$_np_tmp" 2>/dev/null && chmod 700 "$_np_tmp" 2>/dev/null; then
      # AGENT_ENV 必须带过去：副本的 SELF_DIR 是 /tmp，读不到原来的 agent.env，
      # 就不知道 XRAY_ALIAS / HYSTERIA_DIR 这些伪装名，清理会漏掉真正在跑的那套
      _np_env=$(cd "$SELF_DIR" 2>/dev/null && pwd)/agent.env
      AGENT_ENV=$_np_env exec sh "$_np_tmp" __np_uninstall "$@"
    fi
    echo "✗ 无法把脚本复制到 /tmp，卸载中止（面板上的卸载命令同样能用）" >&2
    exit 1
    ;;
esac

# 卸载不需要配置：面板删了、token 失效了、agent.env 被手删了，都得能卸
case "${1:-}" in
  __np_uninstall) NP_MODE='uninstall' ;;
  *) NP_MODE='run' ;;
esac

if [ "$NP_MODE" = 'run' ] && { [ -z "$PANEL_URL" ] || [ -z "$AGENT_TOKEN" ]; }; then
  echo "✗ 缺少 PANEL_URL 或 AGENT_TOKEN，请检查 $SELF_DIR/agent.env" >&2
  exit 1
fi
PANEL_URL=${PANEL_URL%/}
PANEL_URL_BACKUP=${PANEL_URL_BACKUP%/}

# 卸载模式不要建目录：正要删的东西被重新 mkdir 出来，
# 会让「本来就没有 /var/log/nodepanel」的机器卸完反而多一个空目录
if [ "$NP_MODE" = 'run' ]; then
  mkdir -p "$STATE_DIR" "$RUN_DIR" "$LOG_DIR" 2>/dev/null
fi

# ------------------------- 主备地址与失败退避 -------------------------------
# 状态落盘而不是只放内存：--once（cron）模式下每轮都是新进程，
# 只放内存会让「连续失败几次」永远数到 1，切不过去。
NP_ACTIVE=$(cat "$STATE_DIR/.panel-active" 2>/dev/null)
case "$NP_ACTIVE" in backup | main) ;; *) NP_ACTIVE=main ;; esac
NP_FAIL_COUNT=$(cat "$STATE_DIR/.fail-count" 2>/dev/null)
case "$NP_FAIL_COUNT" in '' | *[!0-9]*) NP_FAIL_COUNT=0 ;; esac

# 本轮要用的基础地址。空备用地址时永远走主地址，行为与旧版一致。
NP_BASE_URL=$PANEL_URL
if [ "$NP_ACTIVE" = 'backup' ] && [ -n "$PANEL_URL_BACKUP" ]; then
  NP_BASE_URL=$PANEL_URL_BACKUP
fi

# 记录本轮结果并决定要不要切地址。
# $1 = 1 表示网络层失败（000 / 空响应 / 超时）。
#
# 注意只把「连不上」算失败：401 说明链路是通的（面板不认这个 token），
# 切到备用地址照样 401，反而会把「面板记录被删」误当成网络故障。
#
# 关键设计：**切换不清零失败计数**。
# 早期版本切换后把计数归零，结果是「主备都不通」时永远在 60/120 秒之间来回，
# 一天试五百多次 —— 面板整体挂掉时反而比不配备用地址更吵（不配会退到 900 秒）。
# 现在计数只由「成功」清零，退避因此能一路增长到 BACKOFF_MAX；
# 地址则按 FAILOVER_AFTER 的整数倍切换（3、6、9…），到上限后正好是每 15 分钟
# 换一条路试一次，两条链路都有机会，频率又是最省的。
np_advance_link() {
  if [ "${1:-0}" = '1' ]; then
    NP_FAIL_COUNT=$((NP_FAIL_COUNT + 1))
  else
    NP_FAIL_COUNT=0
    rm -f "$STATE_DIR/.just-switched" 2>/dev/null
  fi
  printf '%s\n' "$NP_FAIL_COUNT" > "$STATE_DIR/.fail-count" 2>/dev/null

  [ "$NP_FAIL_COUNT" -ge "$FAILOVER_AFTER" ] || return 0
  # 只在阈值整数倍处切换：否则到达阈值后每一轮都会切换，等于没有退避
  [ $((NP_FAIL_COUNT % FAILOVER_AFTER)) -eq 0 ] || return 0
  [ -n "$PANEL_URL_BACKUP" ] || return 0

  if [ "$NP_ACTIVE" = 'backup' ]; then
    NP_ACTIVE=main
    NP_BASE_URL=$PANEL_URL
    log "已连续 $NP_FAIL_COUNT 次取不到配置，切回主地址：$PANEL_URL"
  else
    NP_ACTIVE=backup
    NP_BASE_URL=$PANEL_URL_BACKUP
    log "已连续 $NP_FAIL_COUNT 次取不到配置，切到备用地址：$PANEL_URL_BACKUP"
  fi
  printf '%s\n' "$NP_ACTIVE" > "$STATE_DIR/.panel-active" 2>/dev/null
  # 下一轮用短间隔试新地址，别让它等到退避上限才验证。
  # 用文件而不是变量：np_next_sleep 跑在 $( ) 子 shell 里，变量改了传不回来，
  # 只看变量会让标记永远为真、每一轮都用 60 秒（--once 模式下也得靠文件跨进程）。
  printf '1\n' > "$STATE_DIR/.just-switched" 2>/dev/null
}

# 下一轮等待秒数：连续失败时指数退避，成功则回到 INTERVAL
np_next_sleep() {
  # 面板停用了这台服务器：1 小时问一次「有没有重新启用」就够了。
  # 放在最前面 —— 停用期间的退避曲线、orphan 间隔都没有意义，
  # 唯一要做的事就是低频轮询状态。
  if [ "${NP_DISABLED:-0}" = '1' ]; then
    printf '%s' "$DISABLED_INTERVAL"
    return 0
  fi
  if [ "$NP_ORPHAN" = '1' ]; then
    printf '%s' "$ORPHAN_INTERVAL"
    return 0
  fi
  if [ -f "$STATE_DIR/.just-switched" ]; then
    # 标记只消费一次：这一轮用短间隔验证新地址，之后重新回到退避曲线
    rm -f "$STATE_DIR/.just-switched" 2>/dev/null
    printf '%s' "$INTERVAL"
    return 0
  fi
  if [ "$NP_FAIL_COUNT" -le 0 ]; then
    printf '%s' "$INTERVAL"
    return 0
  fi
  _w=$INTERVAL
  _i=1
  while [ "$_i" -lt "$NP_FAIL_COUNT" ] && [ "$_w" -lt "$BACKOFF_MAX" ]; do
    _w=$((_w * 2))
    _i=$((_i + 1))
  done
  [ "$_w" -gt "$BACKOFF_MAX" ] && _w=$BACKOFF_MAX
  printf '%s' "$_w"
}

# ------------------------------- HTTP 客户端 --------------------------------
# 优先 curl，退回 busybox 自带的 wget —— 两者都不装才算真的缺依赖

if command -v curl >/dev/null 2>&1; then
  HTTP=curl
elif command -v wget >/dev/null 2>&1; then
  HTTP=wget
else
  HTTP=''
fi

http_get() {
  _u=$1
  _h=${2:-}
  _t=${3:-$HTTP_TIMEOUT}
  [ -n "$HTTP" ] || return 1
  if [ "$HTTP" = 'curl' ]; then
    if [ -n "$_h" ]; then
      curl -fsS -m "$_t" -H "$_h" "$_u" 2>/dev/null
    else
      curl -fsS -m "$_t" "$_u" 2>/dev/null
    fi
  else
    if [ -n "$_h" ]; then
      wget -q -T "$_t" -O - --header="$_h" "$_u" 2>/dev/null
    else
      wget -q -T "$_t" -O - "$_u" 2>/dev/null
    fi
  fi
}

# 带状态码的 GET：body 落到第三个参数指定的文件，stdout 只留 HTTP 状态码。
#
# 为什么不能直接用 http_get：curl -f 遇到 4xx 直接失败并丢掉 body，
# 于是「面板明确回 401：这个 token 我已经不认了」被抹平成「连不上」——
# 面板上删了服务器 / 节点之后，agent 就永远只剩一句「✗ 无法连接面板」，
# 既不知道自己在面板上已经不存在了，也没法做出任何反应。
#
# 拿不到状态码时返回 000：连不上、DNS 失败、面板没起、只有 wget 且撞上 4xx，
# 全归到这一类 —— 调用方必须把它当「暂时状态」，绝不能当成「我被删了」。
http_probe() {
  _u=$1
  _h=${2:-}
  _o=$3
  : > "$_o" 2>/dev/null
  [ -n "$HTTP" ] || { printf '000'; return 0; }
  if [ "$HTTP" = 'curl' ]; then
    # -w '%{http_code}' 在连不上时输出 000、退出码非 0，两种都按 000 处理
    if [ -n "$_h" ]; then
      _code=$(curl -sS -m "$HTTP_TIMEOUT" -o "$_o" -w '%{http_code}' -H "$_h" "$_u" 2>/dev/null) || _code=000
    else
      _code=$(curl -sS -m "$HTTP_TIMEOUT" -o "$_o" -w '%{http_code}' "$_u" 2>/dev/null) || _code=000
    fi
    case "$_code" in '' | *[!0-9]*) _code=000 ;; esac
    printf '%s' "$_code"
  else
    # wget 分支拿不到状态码（4xx 也只是一句失败），只能区分「成功 / 没成功」，
    # 401 的判定在只有 wget 的机器上会退化成旧行为，不影响正常取包
    if [ -n "$_h" ]; then
      wget -q -T "$HTTP_TIMEOUT" -O "$_o" --header="$_h" "$_u" 2>/dev/null && printf '200' || printf '000'
    else
      wget -q -T "$HTTP_TIMEOUT" -O "$_o" "$_u" 2>/dev/null && printf '200' || printf '000'
    fi
  fi
}

# 第三个参数是可选的额外请求头（"Key: value" 形式）。
# 0.1.8 起对面板的请求把 token 放进 Authorization 头；URL 里仍保留一份 query token
# （双发过渡）：面板升级后、本机 agent 自更新完成前，老面板只认 query，双发保证不掉线。
# 计划 0.2.0 移除 query 里的 token —— 那会落进反代 access log 和 shell history，泄露面大得多。
http_post() {
  _u=$1
  _f=$2
  _h=${3:-}
  [ -n "$HTTP" ] || return 1
  if [ "$HTTP" = 'curl' ]; then
    if [ -n "$_h" ]; then
      curl -fsS -m "$HTTP_TIMEOUT" -X POST -H 'Content-Type: text/plain' -H "$_h" --data-binary "@$_f" "$_u" 2>/dev/null
    else
      curl -fsS -m "$HTTP_TIMEOUT" -X POST -H 'Content-Type: text/plain' --data-binary "@$_f" "$_u" 2>/dev/null
    fi
  else
    if [ -n "$_h" ]; then
      wget -q -T "$HTTP_TIMEOUT" -O - --header='Content-Type: text/plain' --header="$_h" --post-file="$_f" "$_u" 2>/dev/null
    else
      wget -q -T "$HTTP_TIMEOUT" -O - --header='Content-Type: text/plain' --post-file="$_f" "$_u" 2>/dev/null
    fi
  fi
}

# 回执 / 其它结构化上报走 JSON；和 http_post 的唯一区别是 Content-Type
http_post_json() {
  _u=$1
  _f=$2
  _h=${3:-}
  [ -n "$HTTP" ] || return 1
  if [ "$HTTP" = 'curl' ]; then
    if [ -n "$_h" ]; then
      curl -fsS -m "$HTTP_TIMEOUT" -X POST -H 'Content-Type: application/json' -H "$_h" --data-binary "@$_f" "$_u" 2>/dev/null
    else
      curl -fsS -m "$HTTP_TIMEOUT" -X POST -H 'Content-Type: application/json' --data-binary "@$_f" "$_u" 2>/dev/null
    fi
  else
    if [ -n "$_h" ]; then
      wget -q -T "$HTTP_TIMEOUT" -O - --header='Content-Type: application/json' --header="$_h" --post-file="$_f" "$_u" 2>/dev/null
    else
      wget -q -T "$HTTP_TIMEOUT" -O - --header='Content-Type: application/json' --post-file="$_f" "$_u" 2>/dev/null
    fi
  fi
}

# 下载到文件。二进制不能用 $(...) 接（NUL 与换行会被吃掉），所以单独一个函数
http_download() {
  _u=$1
  _out=$2
  [ -n "$HTTP" ] || return 1
  if [ "$HTTP" = 'curl' ]; then
    curl -fsSL -m 300 -o "$_out" "$_u" 2>/dev/null
  else
    wget -q -T 300 -O "$_out" "$_u" 2>/dev/null
  fi
}

# --------------------------------- 公网 IP ----------------------------------
# 结果缓存 5 分钟写进文件，cron 模式也不会每分钟去问三次

public_ip() {
  _now=$(date +%s)
  if [ -f "$STATE_DIR/.ip" ]; then
    _ts=$(sed -n '1p' "$STATE_DIR/.ip" 2>/dev/null)
    _ip=$(sed -n '2p' "$STATE_DIR/.ip" 2>/dev/null)
    case "$_ts" in ''|*[!0-9]*) _ts=0 ;; esac
    if [ -n "$_ip" ] && [ $((_now - _ts)) -lt 300 ]; then
      printf '%s' "$_ip"
      return 0
    fi
  fi

  for _u in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com https://ip.sb; do
    # 探测源给短超时：一个源卡住不该拖垮整轮
    _ip=$(http_get "$_u" '' 4 | tr -d ' \r\n')
    case "$_ip" in
      '') continue ;;
      *[!0-9a-fA-F.:]*) continue ;;
    esac
    printf '%s\n%s\n' "$_now" "$_ip" > "$STATE_DIR/.ip" 2>/dev/null
    printf '%s' "$_ip"
    return 0
  done
  printf '%s' "$_ip"
}

# -------------------------------- 证书 --------------------------------------

# CN 只允许主机名字符（含 IP 字面量）。
#
# 面板保存节点时已经按主机名卡过一遍，这里再挡一次是因为 agent 的输入不完全受
# 面板控制：手改过的 state.env、旧面板下发的清单、被替换的配置文件都算输入。
# 而 CN 会被写进 openssl 的配置文件（`CN=$_cn` 那一行），带换行就能插进别的配置段，
# 带 ../ 则是 root 权限下往任意路径写文件。
cn_ok() {
  case "$1" in
    '' | *[!][A-Za-z0-9._:-]*) return 1 ;;
  esac
  return 0
}

# 自签证书：文件已存在就跳过，所以每轮调用都是安全的
ensure_self_cert() {
  _cn=$1
  _crt=$2
  _key=$3
  [ -n "$_crt" ] && [ -n "$_key" ] || return 0
  if ! cn_ok "$_cn"; then
    log "! 自签证书 CN 非法，已跳过：$_cn（只允许域名或 IP）"
    return 1
  fi
  [ -f "$_crt" ] && [ -f "$_key" ] && return 0
  if ! command -v openssl >/dev/null 2>&1; then
    log "! 缺少 openssl，无法为 $_cn 生成自签证书（apk add openssl / apt install openssl）"
    return 1
  fi
  mkdir -p "$(dirname "$_crt")" 2>/dev/null
  _cfg="$RUN_DIR/selfsign.$$.cnf"
  cat > "$_cfg" <<EOF
[req]
distinguished_name=dn
x509_extensions=v3
prompt=no
[dn]
CN=$_cn
[v3]
subjectAltName=DNS:$_cn
EOF
  # 用配置文件而不是 -addext，兼容 CentOS 7 自带的 openssl 1.0.2
  if openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
      -keyout "$_key" -out "$_crt" -config "$_cfg" >/dev/null 2>&1; then
    chmod 600 "$_crt" "$_key" 2>/dev/null
    log "已生成自签证书：$_crt（CN=$_cn，客户端需关闭证书校验）"
  else
    log "! 自签证书生成失败：$_cn"
  fi
  rm -f "$_cfg" 2>/dev/null
}

# 自签证书的 SHA-256 指纹（64 位无冒号小写 hex）。
# Xray-core v25 起 allowInsecure 被整个移除（配置里出现即加载失败），新核心连自签
# 节点的正解是 pinnedPeerCertSha256 —— 但指纹只有本机知道（证书就在这生成的），
# 所以每轮算好放进回执，面板转手写进订阅的 pcs 参数。
# 输出形如「sha256 Fingerprint=AA:BB:…」：取 = 之后、去冒号、转小写；
# -fingerprint -sha256 在 openssl 1.0.2（CentOS 7）就已支持。
self_cert_fp() {
  openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null \
    | sed -n 's/^.*=//p' | tr -d ': \r\n' | tr 'A-F' 'a-f'
}

# 每轮重算指纹清单（幂等）。证书十年才换一次，正常情况下这份文件永远不变，
# send_receipt 的去重签名会把它带上：指纹一变（证书重签）回执立即重发。
collect_selfcert_fps() {
  _list="$RUN_DIR/selfcerts.list"
  _tmp="$_list.new"
  rm -f "$_tmp" 2>/dev/null
  [ -n "${NP_SELF_CERT_IDS:-}" ] || { rm -f "$_list" 2>/dev/null; return 0; }
  for _item in $NP_SELF_CERT_IDS; do
    _nid=${_item%%:*}
    _crt=${_item#*:}
    [ -n "$_nid" ] && [ -f "$_crt" ] || continue
    _fp=$(self_cert_fp "$_crt")
    _len=${#_fp}
    case "$_fp" in '' | *[!0-9a-f]*) _len=0 ;; esac
    if [ "$_len" -eq 64 ]; then
      printf '%s %s\n' "$_nid" "$_fp" >> "$_tmp" 2>/dev/null
    else
      log "! 自签证书指纹计算失败：$_crt（openssl 不可用或证书损坏）"
    fi
  done
  # 指纹清单变化才记日志：本函数每轮 tick 都跑（apply_services 的 changed/same
  # 两个分支都会到这），无条件打会每 60 秒刷一条。首轮与证书重签后各打一条，
  # 平时静默；全量 hex 进日志，排查时直接与面板节点指纹、订阅 pcs / pinSHA256 比对
  _old=$(cat "$_list" 2>/dev/null)
  _new=$(cat "$_tmp" 2>/dev/null)
  if [ "$_old" != "$_new" ] && [ -n "$_new" ]; then
    while read -r _line; do
      [ -n "$_line" ] || continue
      log "自签证书指纹：${_line%% *}=${_line#* }"
    done < "$_tmp"
  fi
  mv -f "$_tmp" "$_list" 2>/dev/null
}

# ACME：acme.sh 是纯 shell，正好符合「不装运行时」的诉求；失败不影响其它节点
ACME_SH=${ACME_SH:-${HOME:-/root}/.acme.sh/acme.sh}

# 机器上没有 acme.sh 时自动安装。get.acme.sh 只是个 1KB 引导脚本：它自己再从
# raw.githubusercontent.com 拉 acme.sh 主体 —— 那个域名在不少机房被 SNI 阻断
# （get.acme.sh 在 Cloudflare 上反而通；线上案例：wget get.acme.sh 返回 200，
# agent 里 7 秒后安装失败）。所以加一条 github.com 源码归档兜底：github.com
# 可达性通常没问题（部署 hysteria 二进制就是从它 releases 下的）。
# 两条路都失败就冷静 30 分钟再试，错误信息带手动安装指引。
# $1 = CA 账号邮箱（官方安装命令统一带 email=…；acme.sh 默认 CA ZeroSSL 的账号注册
# 强制 email，不传的话装得上也签不出来 —— 0.1.12 对照官方文档补的参数）
acme_install() {
  _email=${1:-}
  [ -f "$ACME_SH" ] && return 0

  _f="$STATE_DIR/.acme-install-fail"
  if [ -f "$_f" ]; then
    _ts=$(sed -n '1p' "$_f" 2>/dev/null)
    case "$_ts" in '' | *[!0-9]*) _ts=0 ;; esac
    if [ $(( $(date +%s) - _ts )) -lt 1800 ]; then
      return 1
    fi
  fi

  log "本机没有 acme.sh，自动安装（在线安装 → GitHub 归档兜底）"

  # 方式一：官方在线安装（引导脚本内部从 raw.githubusercontent.com 拉主体）
  _tmp="$RUN_DIR/acme-install.$$.sh"
  if http_download "${ACME_INSTALL_URL:-https://get.acme.sh}" "$_tmp" && [ -s "$_tmp" ]; then
    if sh "$_tmp" ${_email:+email="$_email"} >> "$LOG_DIR/agent.log" 2>&1 && [ -f "$ACME_SH" ]; then
      rm -f "$_tmp" "$_f" 2>/dev/null
      log "✓ 已安装 acme.sh"
      return 0
    fi
  fi
  rm -f "$_tmp" 2>/dev/null

  # 方式二：github.com 源码归档直接解压安装（归档顶层目录名不固定，find 定位入口）
  _t="$RUN_DIR/acme.$$.tar.gz"
  _d="$RUN_DIR/acme.$$.dir"
  if http_download "${ACME_ARCHIVE_URL:-https://github.com/acmesh-official/acme.sh/archive/refs/heads/master.tar.gz}" "$_t" && [ -s "$_t" ]; then
    mkdir -p "$_d" 2>/dev/null
    if tar -xzf "$_t" -C "$_d" 2>>"$LOG_DIR/agent.log"; then
      _entry=$(find "$_d" -type f -name acme.sh 2>/dev/null | sed -n '1p')
      if [ -n "$_entry" ] && sh "$_entry" --install --home "${ACME_SH%/acme.sh}" ${_email:+-m "$_email"} >>"$LOG_DIR/agent.log" 2>&1 && [ -f "$ACME_SH" ]; then
        rm -rf "$_d" "$_t" 2>/dev/null
        rm -f "$_f" 2>/dev/null
        log "✓ 已安装 acme.sh（GitHub 归档）"
        return 0
      fi
    fi
  fi
  rm -rf "$_d" "$_t" 2>/dev/null

  printf '%s\n' "$(date +%s)" > "$_f" 2>/dev/null
  log "! acme.sh 安装失败：在线安装与 GitHub 归档都没走通（详情见 $LOG_DIR/agent.log）"
  log "  手动安装：curl https://get.acme.sh | sh -s -- email=你的邮箱（中国大陆网络另见 acme.sh wiki「Install in China」）"
  return 1
}

# 把 acme.sh 目录里的证书导出到固定路径。
#
# --reloadcmd 不能省：acme.sh 续期只换磁盘上的文件，不重载服务的话
# Xray 进程内存里还是旧证书 —— 面板一路绿灯，客户端第 90 天报证书过期。
# detect_reload_cmd 定义在文件后面，但 shell 函数是调用时才解析的，这里能拿到。
acme_install_cert() {
  _cn=$1
  _crt=$2
  _key=$3
  _reload=$(detect_reload_cmd)
  if [ -n "$_reload" ]; then
    "$ACME_SH" --install-cert -d "$_cn" --fullchain-file "$_crt" --key-file "$_key" --reloadcmd "$_reload" >>"$LOG_DIR/agent.log" 2>&1
  else
    "$ACME_SH" --install-cert -d "$_cn" --fullchain-file "$_crt" --key-file "$_key" >>"$LOG_DIR/agent.log" 2>&1
  fi
}

ensure_acme_cert() {
  _cn=$1
  _crt=$2
  _key=$3
  [ -n "$_crt" ] || return 0
  if ! cn_ok "$_cn"; then
    log "! ACME 证书 CN 非法，已跳过：$_cn（只允许域名或 IP）"
    return 1
  fi
  [ -f "$_crt" ] && return 0

  # CA 账号邮箱：agent.env 可指定 ACME_EMAIL，缺省 admin@<证书域名>。
  # ZeroSSL / Let's Encrypt 注册账号都要邮箱（到期/失败通知用，格式合法即可）
  _email=${ACME_EMAIL:-admin@$_cn}

  if ! acme_install "$_email"; then
    RC_OK=0
    RC_ERR="${RC_ERR}${RC_ERR:+；}ACME 证书未就绪：acme.sh 安装失败（$_cn）"
    return 1
  fi

  mkdir -p "$(dirname "$_crt")" 2>/dev/null
  if [ -d "${ACME_SH%/acme.sh}/${_cn}_ecc" ]; then
    if acme_install_cert "$_cn" "$_crt" "$_key"; then
      log "ACME 证书已安装：$_cn"
      return 0
    fi
    log "! ACME 证书安装失败：$_cn（详情见 $LOG_DIR/agent.log）"
    RC_OK=0
    RC_ERR="${RC_ERR}${RC_ERR:+；}ACME 证书安装失败：$_cn"
    return 1
  fi

  # Let's Encrypt 对失败验证限速（5 次/小时/账号+域名）：盲目每分钟重签很快被锁，
  # 失败后冷静 30 分钟。期间照常回执「证书未就绪」，面板上能看到明确状态而不是红灯猜谜
  _f="$STATE_DIR/.acme-issue-fail"
  if [ -f "$_f" ]; then
    _ts=$(sed -n '1p' "$_f" 2>/dev/null)
    case "$_ts" in '' | *[!0-9]*) _ts=0 ;; esac
    if [ $(( $(date +%s) - _ts )) -lt 1800 ]; then
      RC_OK=0
      RC_ERR="${RC_ERR}${RC_ERR:+；}ACME 证书未就绪：$_cn 签发失败（30 分钟冷静期，详情见 $LOG_DIR/agent.log）"
      return 1
    fi
  fi

  log "申请 ACME 证书：$_cn（需要 80 端口可用且域名已解析到本机）"
  # --server letsencrypt：acme.sh 缺省 CA 是 ZeroSSL（免费层政策不透明）；
  # LE 的限速规则公开清晰 —— 失败验证 5 次/小时，正好对上上面的 30 分钟冷静期。
  # --accountemail：账号自动注册时带上邮箱（账号已存在时 acme.sh 会忽略它）
  if "$ACME_SH" --issue -d "$_cn" --standalone --keylength ec-256 --server letsencrypt --accountemail "$_email" >>"$LOG_DIR/agent.log" 2>&1; then
    if acme_install_cert "$_cn" "$_crt" "$_key"; then
      log "ACME 证书就绪：$_crt"
      rm -f "$_f" 2>/dev/null
      return 0
    fi
    log "! ACME 证书安装失败：$_cn（详情见 $LOG_DIR/agent.log）"
    RC_OK=0
    RC_ERR="${RC_ERR}${RC_ERR:+；}ACME 证书安装失败：$_cn"
    return 1
  fi
  log "! ACME 申请失败：$_cn（检查域名解析与 80 端口，详情见 $LOG_DIR/agent.log）"
  printf '%s\n' "$(date +%s)" > "$_f" 2>/dev/null
  RC_OK=0
  RC_ERR="${RC_ERR}${RC_ERR:+；}ACME 证书申请失败：$_cn（域名需解析到本机且 80 端口可用）"
  return 1
}

# ------------------------------ 服务收敛 ------------------------------------

xray_bin() {
  _b=$(command -v "$XRAY_ALIAS" 2>/dev/null)
  [ -n "$_b" ] || _b="/usr/local/bin/$XRAY_ALIAS"
  # 兜底官方名：机器上手工装过官方 xray、agent.env 又没写 XRAY_ALIAS 的场景
  [ -x "$_b" ] || _b=$(command -v xray 2>/dev/null)
  [ -n "$_b" ] || _b=/usr/local/bin/xray
  printf '%s' "$_b"
}

# ------------------------------ 节点内核（0.2.0） ----------------------------
# 一台机器只跑一个内核，xray 与 netcore（= sing-box 的伪装代号）分支全靠这三个函数：
# 二进制/服务名/配置路径共用 XRAY_* 变量（部署布局同构），行为差异只在下面几处。

# 生效内核：state.env 的 NP_KERNEL（面板权威、每轮覆盖）优先于 agent.env 的初始值
kernel_id() {
  case "${NP_KERNEL:-$KERNEL}" in
    netcore) printf 'netcore' ;;
    *) printf 'xray' ;;
  esac
}

# 日志与回执文案里的人话名称（netcore 机器直接说 sing-box，帮人少猜一层代号）
kernel_label() {
  if [ "$(kernel_id)" = 'netcore' ]; then printf 'sing-box'; else printf 'Xray'; fi
}

# 统计查询客户端：netcore 机器用部署时附装的 Xray CLI —— sing-box 的 v2ray_api
# 兼容 Xray StatsService（gRPC），但它自己没有 statsquery 子命令，**绝不能回落到
# 内核二进制**：api statsquery 打在 sing-box 上必然失败且被 2>/dev/null 吞掉，
# usedBytes 永不增长、配额形同不存在还没人知道（0.2.0 首版就是这么静默失效的）。
# Xray 机器直接用内核二进制，行为与 0.1.x 完全一致
stats_cli() {
  if [ -n "${STATS_BIN:-}" ] && [ -x "$STATS_BIN" ]; then printf '%s' "$STATS_BIN"; return 0; fi
  if [ "$(kernel_id)" = 'netcore' ]; then return 1; fi
  xray_bin
}

# agent.env 没写 RELOAD_CMD 时现猜一个：服务名不一定叫 xray
# （xray-core / x-ui 都见过；0.1.9 起还可能是伪装名 webcore）
detect_reload_cmd() {
  if command -v systemctl >/dev/null 2>&1; then
    for _u in "$XRAY_ALIAS" xray xray-core x-ui; do
      if systemctl list-unit-files 2>/dev/null | grep -q "^$_u\.service"; then
        printf 'systemctl restart %s' "$_u"
        return 0
      fi
    done
  fi
  if command -v rc-service >/dev/null 2>&1; then
    if [ -x "/etc/init.d/$XRAY_ALIAS" ]; then
      printf 'rc-service %s restart' "$XRAY_ALIAS"
    else
      printf 'rc-service xray restart'
    fi
    return 0
  fi
  printf ''
}

# 重载内核进程前先自检，坏配置绝不顶掉线上正在跑的
reload_xray() {
  _bin=$(xray_bin)
  if [ -x "$_bin" ] && [ -f "$XRAY_CONFIG" ]; then
    # 自检命令按内核分叉：Xray 是 `-test -config`，sing-box 是 `check -c`。
    # 都只做语法/语义校验不触碰运行中进程，语义一致
    if [ "$(kernel_id)" = 'netcore' ]; then
      "$_bin" check -c "$XRAY_CONFIG" >/dev/null 2>&1 && _check_ok=1 || _check_ok=0
    else
      "$_bin" -test -config "$XRAY_CONFIG" >/dev/null 2>&1 && _check_ok=1 || _check_ok=0
    fi
    if [ "${_check_ok:-0}" != '1' ]; then
      log "✗ $(kernel_label) 配置自检未通过，放弃重载（线上配置保持不变）"
      RC_XRAY=fail
      RC_ERR="$(kernel_label) 配置自检未通过，已放弃重载"
      RC_OK=0
      return 1
    fi
  fi

  _cmd=${RELOAD_CMD:-}
  [ -n "$_cmd" ] || _cmd=$(detect_reload_cmd)
  if [ -z "$_cmd" ]; then
    # 没有可用的重载命令 = 配置已落盘但需要人工重启。这不算「失败」：
    # 把整轮标记成失败会让面板显示红标，掩盖真正的问题（配置自检不过 / 重载报错）
    if command -v systemctl >/dev/null 2>&1 || command -v rc-service >/dev/null 2>&1; then
      # 有服务管理器却没找到 xray 单元：机器装了 systemd，但服务不叫 xray / xray-core / x-ui
      log "! 有服务管理器但没找到 xray 服务单元，跳过重载（配置已写入 $XRAY_CONFIG）"
      log "  把实际的重载命令写进 $ENV_FILE 的 RELOAD_CMD（如 systemctl restart 你的服务名）"
    else
      log "! 本机没有 systemd / OpenRC，跳过 Xray 重载（配置已写入 $XRAY_CONFIG，需手动重启）"
    fi
    RC_XRAY=skip
    return 1
  fi

  # 服务管理器吐的错误一起打出来：只说「重载失败」等于让人去猜
  _err=$(sh -c "$_cmd" 2>&1)
  if [ $? -eq 0 ]; then
    log "✓ $(kernel_label) 已重载"
    RC_XRAY=ok
    NP_JUST_RESTARTED=1
    return 0
  fi
  log "✗ $(kernel_label) 重载失败：$_cmd"
  [ -n "$_err" ] && printf '%s\n' "$_err" | sed -n '1,3p' | sed 's/^/    /'
  log "  服务名不是 xray 时（x-ui / xray-core 等），把 RELOAD_CMD 写进 $ENV_FILE 再重启 agent"
  RC_XRAY=fail
  RC_OK=0
  if [ -n "$_err" ]; then
    RC_ERR="$(kernel_label) 重载失败：$_cmd — $(printf '%s' "$_err" | sed -n '1p')"
  else
    RC_ERR="$(kernel_label) 重载失败：$_cmd"
  fi
  return 1
}

# --------------------------- Xray 存活自愈 -----------------------------------
# 为什么需要这一段：reload_xray 只在「配置内容变了」的时候执行。
# 一旦机器重启过（xray 服务没 enable）、或进程被 OOM / 手动 kill 掉，
# 磁盘上的配置和面板完全一致 → 每轮都判定「没变化」→ 永远不会再重启 Xray，
# 端口就一直空着。而面板只看配置 hash，会一直显示「已同步」，只能靠 lsof 才发现。
# 所以这里补一条兜底：配置没变也要确认 Xray 在跑，没跑就拉起来。

# 从 RELOAD_CMD 里取服务名（systemctl restart xray → xray）
xray_unit() {
  _cmd=${RELOAD_CMD:-}
  [ -n "$_cmd" ] || _cmd=$(detect_reload_cmd)
  case "$_cmd" in
    'systemctl restart '*) printf '%s' "${_cmd#systemctl restart }" ;;
    'rc-service '*) printf '%s' "${_cmd#rc-service }" | sed 's/[[:space:]]*restart$//' ;;
    *) printf '' ;;
  esac
}

xray_running() {
  _u=$(xray_unit)
  if [ -n "$_u" ]; then
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$_u" 2>/dev/null; then
      return 0
    fi
    if command -v rc-service >/dev/null 2>&1 && rc-service "$_u" status >/dev/null 2>&1; then
      return 0
    fi
  fi
  # 没有服务单元（手动 nohup 起的 / 容器里）时退回看进程。
  # 伪装名与官方名都试：XRAY_ALIAS 缺省就是 xray，第二个探测只对
  # 「手工装了官方 xray 却在 env 里配了别名」这类混搭生效
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x "$XRAY_ALIAS" >/dev/null 2>&1 && return 0
    pgrep -x xray >/dev/null 2>&1 && return 0
  fi
  return 1
}

# $1=单元名：服务是否真的在跑。
# systemctl start 的返回码在 Type=simple 下只代表 fork 成功，进程完全可以一秒后崩掉，
# 所以「起来了」必须另外确认一次，不能拿 start 的返回码当结论。
unit_active() {
  [ -n "$1" ] || return 1
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet "$1" 2>/dev/null && return 0
  fi
  if command -v rc-service >/dev/null 2>&1; then
    rc-service "$1" status >/dev/null 2>&1 && return 0
  fi
  return 1
}

# $1=单元名：这台机器上「看该服务日志」的正确命令。
# Alpine 没有 journalctl，写死它等于让人去执行一条不存在的命令。
unit_log_hint() {
  # 默认值不要写 "$_u"：set -u 下那个变量可能还没赋值，取一次就直接退出了
  _un=${1:-xray}
  if command -v systemctl >/dev/null 2>&1; then
    printf 'journalctl -u %s -n 50 --no-pager' "$_un"
  elif command -v logread >/dev/null 2>&1; then
    printf 'logread | grep -i %s | tail -n 50' "$_un"
  else
    printf 'tail -n 50 /var/log/messages'
  fi
}

# $1=单元名：该单元实际读取的配置文件路径（抠 ExecStart / command_args 里的 -config）。
# 用来发现「agent 写 A、服务读 B」——重装时布局判定从官方名翻到伪装名，
# 就会出现这种错位：进程拿旧配置反复崩，日志却只显示「已启动/未运行」来回跳。
unit_config_path() {
  [ -n "$1" ] || return 0
  if command -v systemctl >/dev/null 2>&1; then
    systemctl show -p ExecStart --value "$1" 2>/dev/null \
      | grep -oE '\-config [^ ;]+' | head -1 | awk '{print $2}'
  elif [ -f "/etc/init.d/$1" ]; then
    sed -n 's/.*-config \([^ "]*\).*/\1/p' "/etc/init.d/$1" 2>/dev/null | head -1
  fi
}

xray_ensure() {
  # 本机没有 Xray 节点（纯 Hysteria2 / 空节点）：没有需要重载的对象。
  # 这里必须落一个值 —— 留空会被回执兜底成 skip，面板于是永远显示「待重载」
  if ! [ "${NP_XRAY_NODES:-0}" -gt 0 ] 2>/dev/null; then
    RC_XRAY=${RC_XRAY:-ok}
    return 0
  fi

  if xray_running; then
    rm -f "$STATE_DIR/.xray-fail" 2>/dev/null
    # 本来就在跑：配置没变（或这一轮刚重载过）都说明线上已经是这份配置。
    # 以前这里直接 return，RC_XRAY 留空 → 回执写 skip → 面板误报「待重载」。
    # skip 的含义是「配置落盘了但没重启」，没重启这件事没发生过就不能这么说
    RC_XRAY=${RC_XRAY:-ok}
    return 0
  fi

  # 拉不起来时（多半是根本没装 Xray）不要每 60 秒往日志里灌一遍：
  # 5 分钟内只报状态、不再重试，过了冷静期再试一次
  _xf="$STATE_DIR/.xray-fail"
  if [ -f "$_xf" ]; then
    _ts=$(sed -n '1p' "$_xf" 2>/dev/null)
    _msg=$(sed -n '2p' "$_xf" 2>/dev/null)
    case "$_ts" in '' | *[!0-9]*) _ts=0 ;; esac
    _now=$(date +%s)
    if [ $((_now - _ts)) -lt 300 ]; then
      RC_XRAY=fail
      RC_OK=0
      RC_ERR=${_msg:-"$(kernel_label) 未运行"}
      return 1
    fi
  fi

  _u=$(xray_unit)
  if [ -z "$_u" ]; then
    log "! $(kernel_label) 未运行，且没有可用的服务管理器：配置在 $XRAY_CONFIG，需要手动启动"
    RC_XRAY=fail
    RC_OK=0
    RC_ERR="$(kernel_label) 未运行，且本机没有可用的服务管理器"
    printf '%s\n%s\n' "$(date +%s)" "$RC_ERR" > "$_xf" 2>/dev/null
    return 1
  fi

  log "! $(kernel_label) 未运行（$_u 不是 active），尝试拉起"

  # 配置路径错位：agent 写的和单元读的不是同一个文件。这时进程会用旧配置启动，
  # 崩掉之后 start 依然返回 0，看起来就像「拉起来了但端口不监听」。
  _unit_cfg=$(unit_config_path "$_u")
  if [ -n "$_unit_cfg" ] && [ "$_unit_cfg" != "$XRAY_CONFIG" ]; then
    log "! 配置路径不一致：agent 写 $XRAY_CONFIG，但 $_u 读 $_unit_cfg"
    log "  多半是重装时布局判定从官方名翻到了伪装名（或反过来），重跑一次部署命令即可对齐"
  fi

  if command -v systemctl >/dev/null 2>&1; then
    # 顺手 enable：否则下次重启又是同样的坑，而且没人会发现
    systemctl enable "$_u" >/dev/null 2>&1
    _err=$(systemctl start "$_u" 2>&1)
  else
    _err=$(rc-service "$_u" start 2>&1)
  fi
  _rc=$?

  # start 返回 0 不等于进程活着（Type=simple 只要 fork 成功就算启动）。
  # 以前这里直接报「✓ 已启动」并清掉失败标记，于是下一轮又「未运行」、又「已启动」，
  # 每 60 秒循环一次，日志里永远看不到真实原因 —— 必须先等一拍再确认。
  if [ "$_rc" -eq 0 ]; then
    sleep 1
    if unit_active "$_u"; then
      log "✓ $(kernel_label) 已启动"
      rm -f "$_xf" 2>/dev/null
      RC_XRAY=ok
      NP_JUST_RESTARTED=1
      return 0
    fi
    log "✗ $_u 启动后立刻退出（start 返回 0 只代表 fork 成功）"
    if command -v systemctl >/dev/null 2>&1; then
      systemctl status "$_u" --no-pager -n 8 2>&1 | sed -n '1,14p' | sed 's/^/    /'
    else
      rc-service "$_u" status 2>&1 | sed -n '1,8p' | sed 's/^/    /'
    fi
    log "  完整日志：$(unit_log_hint "$_u")"
    RC_ERR="$_u 启动后立即退出：配置错误或端口被占，见上面的日志"
    log "✗ $RC_ERR"
    RC_XRAY=fail
    RC_OK=0
    printf '%s\n%s\n' "$(date +%s)" "$RC_ERR" > "$_xf" 2>/dev/null
    return 1
  fi

  case "$_err" in
    *'not found'* | *'not-found'* | *'No such file'*)
      # 最容易踩的一种：机器上根本没有内核本体，装个节点却从来没装过服务。
      # 0.1.5 起部署脚本会自己装内核，所以这里直接给出能一键修好的动作
      RC_ERR="未找到 $_u 服务：本机没有安装 $(kernel_label)。到面板「服务器 / 节点」页复制部署命令重跑一次（会自动安装内核），或手工装好后把 RELOAD_CMD 写进 $ENV_FILE"
      log "  修复：重跑面板上的部署命令即可自动安装 $(kernel_label)（已有安装不会被覆盖）"
      ;;
    *)
      RC_ERR="$(kernel_label) 启动失败：$_u — $(printf '%s' "$_err" | sed -n '1p')"
      ;;
  esac
  log "✗ $RC_ERR"
  [ -n "$_err" ] && printf '%s\n' "$_err" | sed -n '1,3p' | sed 's/^/    /'
  RC_XRAY=fail
  RC_OK=0
  printf '%s\n%s\n' "$(date +%s)" "$RC_ERR" > "$_xf" 2>/dev/null
  return 1
}

# ----------------------------- 端口监听自检 ---------------------------------
# 面板在 state.env 里下发「这台机器应该监听的端口」（NP_LISTEN_PORTS=tcp:42000 udp:8443）。
# 配置落盘 ≠ 端口在听：进程崩了、配置被别的程序占着、Xray 起在别的配置文件上，
# 都会让面板显示「已同步」而实际连不上。这里抓一次本机监听表核对。

SOCK_LIST=''
sock_list() {
  [ -n "$SOCK_LIST" ] && { printf '%s\n' "$SOCK_LIST"; return 0; }
  # SOCK_CMD 是给「既没有 ss 也没有 netstat」的机器（以及测试）留的把手：
  # 只要输出「协议 本地地址」两列即可，例如 `ss -lntu | tail -n +2`
  if [ -n "${SOCK_CMD:-}" ]; then
    SOCK_LIST=$(sh -c "$SOCK_CMD" 2>/dev/null)
  elif command -v ss >/dev/null 2>&1; then
    SOCK_LIST=$(ss -lntu 2>/dev/null | sed -n '2,$p')
  elif command -v netstat >/dev/null 2>&1; then
    SOCK_LIST=$(netstat -lntu 2>/dev/null | sed -n '3,$p')
  fi
  printf '%s\n' "$SOCK_LIST"
}

# $1=协议(tcp/udp) $2=端口
port_bound() {
  sock_list | awk -v proto="$1" -v p="$2" '
    {
      if (tolower($1) !~ "^" proto) next
      # 整行匹配「:端口」且后面不是数字，避免 4200 误命中 42000
      if ($0 ~ (":" p "([^0-9]|$)")) { found = 1; exit }
    }
    END { exit(found ? 0 : 1) }'
}

probe_ports() {
  # 停用的机器不报端口异常：面板上已经明确「这台先不管」，再喊端口没监听没有意义
  [ "${NP_DISABLED:-0}" = '1' ] && return 0
  [ -n "${NP_LISTEN_PORTS:-}" ] || return 0
  BAD_PORTS=''
  for _item in $NP_LISTEN_PORTS; do
    _proto=${_item%%:*}
    _port=${_item#*:}
    case "$_port" in '' | *[!0-9]*) continue ;; esac
    port_bound "$_proto" "$_port" && continue
    BAD_PORTS="${BAD_PORTS}${BAD_PORTS:+,}${_proto}:${_port}"
  done
  [ -n "$BAD_PORTS" ] || return 0

  log "! 端口未在监听：$BAD_PORTS（配置已落盘，但服务没把它监听起来）"
  if [ "$RELAY_ONLY" = '1' ]; then
    # 中转机没有 xray/hysteria，排查方向只有 gost 与 agent 日志
    if command -v systemctl >/dev/null 2>&1; then
      log "  排查：systemctl list-units 'gost-relay-*'；journalctl -u 'gost-relay-*' -n 50 --no-pager"
    else
      log "  排查：rc-service --list 2>/dev/null | grep relay；logread | grep -i gost | tail -n 50"
    fi
    log "  本机日志：tail -n 50 $LOG_DIR/agent.log"
  else
    # 进程名按实际别名找：伪装机器上跑的是 webcore / streamd，
    # grep xray 永远匹配不到，等于给了一条查不出东西的命令
    _hy_n=$(basename "${HY_BIN:-hysteria}" 2>/dev/null)
    log "  排查：ss -lntup 2>/dev/null || netstat -lntup"
    log "  确认进程：pgrep -a -x '${XRAY_ALIAS:-xray}' 或 pgrep -a -x '${_hy_n}'"
    log "  服务日志：$(unit_log_hint "$(xray_unit)")"
  fi
  RC_OK=0
  if [ "$RELAY_ONLY" = '1' ]; then
    RC_ERR="${RC_ERR}${RC_ERR:+；}转发端口未监听：$BAD_PORTS（多半是 gost 没启动，见 agent.log）"
  else
    RC_ERR="${RC_ERR}${RC_ERR:+；}端口未监听：$BAD_PORTS"
  fi
  return 1
}

# --------------------------- 端口跳跃（NAT 转发） ----------------------------
# Hysteria2 的端口跳跃不是「监听一段端口」：进程只 bind 一个端口，客户端在范围里
# 轮换目标端口，中间靠 NAT 规则把范围内所有端口改写成那个监听端口。
#
# 为什么由 agent 建规则，而不是在 yaml 里写 listen: :40000-40499（hysteria 2.8.0+
# 的内置能力）：
#   1. 内置方案要求二进制够新，而本 agent 只在「文件不存在」时安装 hysteria，
#      老机器上可能是 2.12.3 之前的版本 —— 那几版会把转发规则同时挂到 OUTPUT 链，
#      误伤同机出站 UDP（官方 2.12.3 才修）。
#   2. 内置规则的清理跟着进程退出走，kill -9 / OOM 之后表还在，下次启动
#      `nft add table` 撞名直接失败，表现为「配置没错但实例起不来」。
#   3. 一张表、每条规则带 counter，面板能看出客户端到底在不在跳。
#
# 规则只挂 prerouting：本机自己连本机节点走 output 通路，不在覆盖范围内（也不需要）。

HOP_TABLE=nodepanel_hyhop
HOP_CHAIN=NODEPANEL_HYHOP
# 留环境变量入口：测试里 export HOP_BACKEND=none 就能走降级分支，
# 而不必在跑测试的机器上真去改防火墙（SOCK_CMD 也是同一个套路）。
# HOP_BACKEND=missing 是另一个把手：「假装本机两个都没有，但仍然允许自动安装」——
# 跑测试的机器上常常真的有 iptables，不给这个把手就永远测不到安装分支。
HOP_BACKEND=${HOP_BACKEND:-}
# v6 判定结果缓存：hop_apply / hop_present / hop_teardown 每轮都会问一次
HOP_V6_NEED=''

# HOP_BACKEND 是不是被**固定**成了某个后端。none 也算固定（明确不要装），
# 只有空和 missing 表示「按探测结果走」。
hop_backend_fixed() {
  case "$HOP_BACKEND" in
    '' | missing) return 1 ;;
    *) return 0 ;;
  esac
}

hop_backend() {
  case "$HOP_BACKEND" in
    # missing：测试把手 —— **假装本机什么都没有**。不能只是「允许安装」然后照常探测：
    # CI 的 runner 上真的有 nft，但容器里没有 NET_ADMIN，探测会拿到一个「命令在、
    # 用不了」的后端，安装分支永远走不到。装上之后 hop_install_backend 会把它清空，
    # 让后续流程按真实探测走。
    missing) printf '%s\n' none; return 0 ;;
    '') : ;;
    *) printf '%s\n' "$HOP_BACKEND"; return 0 ;;
  esac
  if command -v nft >/dev/null 2>&1; then
    HOP_BACKEND=nft
  elif command -v iptables >/dev/null 2>&1; then
    HOP_BACKEND=iptables
  else
    HOP_BACKEND=none
  fi
  printf '%s\n' "$HOP_BACKEND"
}

# 缺后端时自己装一个。
#
# 动机：Alpine 的 minirootfs、各种 slim 镜像里常常既没有 nft 也没有 iptables，
# 而端口跳跃是唯一「少一个包就整段失效」的功能 —— 订阅已经把范围发下去了，客户端
# 跳到范围内任何端口都不可达，实例本身却活得好好的。为一个开关让运维登机器装包
# 不值得，agent 自己补上（与 hy_install 同一个思路）。
#
# 装不上就冷静 30 分钟：没有包管理器、离线、只读 rootfs 都会失败，每分钟撞一次
# 没有意义，只会把包管理器的报错刷满日志。
hop_install_allowed() {
  _f="$STATE_DIR/.hop-pkg-fail"
  [ -f "$_f" ] || return 0
  _ts=$(sed -n '1p' "$_f" 2>/dev/null)
  case "$_ts" in '' | *[!0-9]*) _ts=0 ;; esac
  [ $(( $(date +%s) - _ts )) -ge 1800 ]
}

# 带超时地跑一条命令。包管理器在断网 / 源不可达时会卡几分钟，而 agent 是 60 秒
# 一轮的循环 —— 卡住等于整机停更（配置不再收敛、流量不再上报）。没有 timeout
# 命令（极简 busybox）就直接跑，失败有 30 分钟退避兜底。
hop_run() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 180 "$@"
  else
    "$@"
  fi
}

# 用系统包管理器装一个包。返回 0 只代表「命令跑成功了」，能不能用要 hop_probe 再探。
hop_pkg_add() {
  if command -v apk >/dev/null 2>&1; then
    # --no-cache：Alpine 默认要写 /var/cache/apk 索引，容器里常常是只读或没空间
    hop_run apk add --no-cache "$1" >/dev/null 2>&1
  elif command -v apt-get >/dev/null 2>&1; then
    # 用 env 而不是 `VAR=val hop_run …`：POSIX 没规定赋值前缀对**函数调用**生效，
    # dash 下会被当成给 hop_run 的临时变量，apt-get 根本收不到
    hop_run env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$1" >/dev/null 2>&1
  elif command -v dnf >/dev/null 2>&1; then
    hop_run dnf install -y -q "$1" >/dev/null 2>&1
  elif command -v yum >/dev/null 2>&1; then
    hop_run yum install -y -q "$1" >/dev/null 2>&1
  elif command -v zypper >/dev/null 2>&1; then
    hop_run zypper -q install -y "$1" >/dev/null 2>&1
  elif command -v pacman >/dev/null 2>&1; then
    hop_run pacman -Sy --noconfirm "$1" >/dev/null 2>&1
  else
    return 1
  fi
}

# 后端能不能**真的用**。装上包 ≠ 能用：容器里内核可能没有 nf_tables / nf_nat，
# 命令存在但一跑就报「table nat is incompatible」之类。把「命令存在」当「装好了」
# 会让后面整段规则下发失败，还以为是配置写错了。
#
# $1 = 包名（nftables / iptables），探**这个包自带的工具**。不能用 hop_backend()
# 的探测结果：nft 装上了但内核不认时它仍返回 nft，拿它去探 iptables 会永远失败，
# 日志也会把原因指到 iptables 头上。
hop_probe() {
  case "$1" in
    nftables) nft list tables >/dev/null 2>&1 ;;
    iptables) iptables -t nat -S >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

# 装一个能用的后端。返回 0 = 现在有了。
#
# 顺序 nftables → iptables：nft 是整表原子替换，规则形状比 iptables 干净；
# 而且 Alpine 的 iptables 是 legacy 版，nat 表还要额外依赖 nf_nat 模块。
hop_install_backend() {
  # HOP_BACKEND 被显式指定（运维手动指定后端 / 测试把手）时不要越过它去装包
  hop_backend_fixed && return 1
  [ "$HOP_AUTO_INSTALL" = '1' ] || return 1
  hop_install_allowed || return 1
  for _pkg in nftables iptables; do
    log "本机没有 nft/iptables，尝试自动安装 $_pkg"
    if ! hop_pkg_add "$_pkg"; then
      log "! 装 $_pkg 失败：没有可用的包管理器，或包源不可达"
      continue
    fi
    if hop_probe "$_pkg"; then
      # 清掉测试把手，让后面的流程按真实探测走（刚装上的工具现在能被找到）
      HOP_BACKEND=''
      rm -f "$STATE_DIR/.hop-pkg-fail" 2>/dev/null
      log "✓ 已安装 $_pkg（端口跳跃后端：$(hop_backend)）"
      return 0
    fi
    log "! $_pkg 装上了但跑不起来：内核缺 netfilter 模块，或本机没有 NET_ADMIN"
  done
  printf '%s\n' "$(date +%s)" > "$STATE_DIR/.hop-pkg-fail" 2>/dev/null
  log "! 装不上能用的后端：容器里常见（没有 CAP_NET_ADMIN / 内核没开 nf_tables）"
  log "  30 分钟内不再尝试自动安装"
  return 1
}

# 要不要同时装 v6 规则。
#
# iptables 的 nat 表对 IPv6 流量是**完全不可见**的 —— 内核是两套独立的协议栈，
# 各有一张 nat 表。只往 iptables 写规则时，v6 客户端跳到范围内任何端口都不会命中：
# counter 恒 0，而面板显示「x/x 段已装」、实例也活得好好的，是最难自己发现的一类故障。
# 实际踩过的形态：tcpdump 能看到范围内（如 40037/40055）的入站包，ip6tables 的 PREROUTING 一片空白。
#
# 判据只看「这台机器有没有全局 v6 地址」：没有 v6 就不会有 v6 客户端过来，不必强求，
# 免得把纯 v4 的机器全标红。HOP_V6=1/0 是测试把手，强制走某一侧。
hop_need_v6() {
  if [ -z "$HOP_V6_NEED" ]; then
    case "${HOP_V6:-}" in
      1) HOP_V6_NEED=1 ;;
      0) HOP_V6_NEED=0 ;;
      *)
        if ip -6 addr show scope global 2>/dev/null | grep -q 'inet6'; then
          HOP_V6_NEED=1
        else
          HOP_V6_NEED=0
        fi
        ;;
    esac
  fi
  [ "$HOP_V6_NEED" = '1' ]
}

hop_present() {
  case "$(hop_backend)" in
    nft) nft list table inet "$HOP_TABLE" >/dev/null 2>&1 ;;
    iptables)
      iptables -t nat -S "$HOP_CHAIN" >/dev/null 2>&1 || return 1
      # 半装（v4 在、v6 不在）不算就绪：否则「spec 相同 且 表还在」会命中幂等跳过，
      # 把漏掉的 v6 规则一直当成装好的，重启后也不会自愈
      if hop_need_v6 && ! ip6tables -t nat -S "$HOP_CHAIN" >/dev/null 2>&1; then
        return 1
      fi
      ;;
    *) return 1 ;;
  esac
}

hop_teardown() {
  case "$(hop_backend)" in
    nft) nft delete table inet "$HOP_TABLE" 2>/dev/null ;;
    iptables)
      # v4/v6 是两张独立的表，关功能时两套都得拆 —— 只拆 v4 会让 v6 那半截
      # 继续把端口劫持到已经不存在的实例上。ip6tables 不存在时命令失败即跳过
      for _hop_t in iptables ip6tables; do
        $_hop_t -t nat -D PREROUTING -j "$HOP_CHAIN" 2>/dev/null
        $_hop_t -t nat -F "$HOP_CHAIN" 2>/dev/null
        $_hop_t -t nat -X "$HOP_CHAIN" 2>/dev/null
      done
      ;;
  esac
  rm -f "$STATE_DIR/hyhop.spec" 2>/dev/null
}

# 范围里只允许数字、连字符、逗号。面板侧已经校验过，这里是挡「手改 state.env」
# 和旧面板下发脏数据的兜底 —— 拼进 nft/iptables 命令行的东西不能有别的字符
hop_spec_ok() {
  case "$1" in '' | *[!0-9,-]*) return 1 ;; esac
  return 0
}

# NP_HY_HOP = "node-x:443:40000-40499 node-y:8443:41000-41099,42000"
#             实例   监听端口  客户端轮换范围
hop_apply() {
  _spec="${NP_HY_HOP:-}"

  # 没有节点开跳跃：把上一版留下的规则清掉（关掉功能要真的把端口还回去）
  if [ -z "$_spec" ]; then
    if hop_present; then
      hop_teardown
      log "已移除端口跳跃规则（面板上已无节点开启）"
    fi
    RC_HOP=''
    return 0
  fi

  if [ "$(hop_backend)" = 'none' ]; then
    # 最小化系统（Alpine minirootfs、各种 slim 镜像）两个都没有，先自己补一个。
    # 装上了就继续走下面的正常流程 —— 规则还没装，幂等判断会自然放行
    if ! hop_install_backend; then
      _why='本机没有 nft/iptables'
      if hop_backend_fixed; then
        : # 后端被显式固定成 none，不是安装失败
      elif [ "$HOP_AUTO_INSTALL" != '1' ]; then
        _why="$_why（自动安装已关闭）"
      else
        _why="$_why，自动安装也没成功"
      fi
      log "! 端口跳跃需要 nft 或 iptables，本机都没有；节点仍可用单端口连接"
      log "  手动安装：apk add nftables（Alpine）/ apt install -y nftables（Debian/Ubuntu）"
      RC_ERR="${RC_ERR}${RC_ERR:+；}端口跳跃未生效：${_why}；装一个 nftables 后重试"
      RC_OK=0
      return 1
    fi
  fi

  _total=$(printf '%s' "$_spec" | tr ' ' '\n' | grep -c '[0-9]' 2>/dev/null)
  case "$_total" in '' | *[!0-9]*) _total=0 ;; esac

  # 没变化且规则还在就跳过：每轮重下防火墙规则费 CPU，替换瞬间还会丢几个包。
  # 只比 spec 不够 —— 机器重启后规则没了而 state 文件还在，所以还要探一次真实存在性
  if [ "$(cat "$STATE_DIR/hyhop.spec" 2>/dev/null)" = "$_spec" ] && hop_present; then
    RC_HOP="${_total}/${_total}"
    return 0
  fi

  _ok=0
  if [ "$(hop_backend)" = 'nft' ]; then
    _rules=''
    for _item in $_spec; do
      case "$_item" in *:*:*) : ;; *) continue ;; esac
      _port=${_item#*:}
      _port=${_port%%:*}
      _range=${_item##*:}
      hop_spec_ok "$_range" || { log "! 跳跃范围不合法，已跳过：$_item"; continue; }
      # nft 的匿名集合**必须**用逗号分隔元素：{ 40000-40499, 41000-41099 }。
      # 只写空格（{ 40000-40499 41000-41099 }）是 syntax error —— 而 nft -f 是
      # 整文件原子的，一条写错整张表都不落地，多段范围会全部失效。所以只把
      # 逗号补成「逗号+空格」用于可读，不能丢掉逗号本身。
      _rules="${_rules}    udp dport { $(printf '%s' "$_range" | sed 's/,/, /g') } counter redirect to :${_port}
"
    done

    _f="$STATE_DIR/hyhop.nft"
    {
      printf 'table inet %s {\n' "$HOP_TABLE"
      printf '  chain prerouting {\n'
      printf '    type nat hook prerouting priority dstnat; policy accept;\n'
      printf '%s' "$_rules"
      printf '  }\n}\n'
    } > "$_f" 2>/dev/null

    # 整表替换。**先 -c 预检，过了才动旧表**：nft -f 是整文件原子的，一条写错
    # 整张表都不落地，而表此时已经被删掉了 —— 等于「新配置写错」连带把同机其它
    # 正常节点的跳跃规则一起打掉，全机退化成单端口。语法检查失败时保留上一版，
    # 只把原因写进回执（0.1.29 的多段分隔符 bug 就是这么全灭的）
    if _chk=$(nft -c -f "$_f" 2>&1); then
      nft delete table inet "$HOP_TABLE" 2>/dev/null
      if _out=$(nft -f "$_f" 2>&1); then
        _ok=$_total
      else
        _why=$(printf '%s' "$_out" | sed -n '1p' | cut -c1-160)
        log "! 端口跳跃规则下发失败：$_why"
        RC_ERR="${RC_ERR}${RC_ERR:+；}端口跳跃规则下发失败：${_why:-见 agent 日志}"
        RC_OK=0
      fi
    else
      _why=$(printf '%s' "$_chk" | sed -n '1p' | cut -c1-160)
      log "! 端口跳跃规则语法检查未通过，已保留上一版规则：$_why"
      RC_ERR="${RC_ERR}${RC_ERR:+；}端口跳跃规则语法错误：${_why:-见 agent 日志}"
      RC_OK=0
    fi
  else
    _needs_v6=0
    if hop_need_v6; then _needs_v6=1; fi
    iptables -t nat -N "$HOP_CHAIN" 2>/dev/null
    iptables -t nat -F "$HOP_CHAIN" 2>/dev/null
    # 插到最前面：docker、云厂商镜像有时会在 PREROUTING 里塞 ACCEPT，
    # 追加到末尾会被它们提前放行掉
    iptables -t nat -C PREROUTING -j "$HOP_CHAIN" 2>/dev/null \
      || iptables -t nat -I PREROUTING 1 -j "$HOP_CHAIN" 2>/dev/null

    # 同一份规则镜像进 ip6tables。v4 的 nat 表看不到 v6 包，只写一半时
    # v6 客户端一条都命中不了，而回执照样是 x/y —— 必须两套一起装才叫装上
    _v6_ready=0
    if [ "$_needs_v6" = '1' ]; then
      ip6tables -t nat -N "$HOP_CHAIN" 2>/dev/null
      if ip6tables -t nat -F "$HOP_CHAIN" 2>/dev/null; then
        _v6_ready=1
        ip6tables -t nat -C PREROUTING -j "$HOP_CHAIN" 2>/dev/null \
          || ip6tables -t nat -I PREROUTING 1 -j "$HOP_CHAIN" 2>/dev/null
      else
        log "! 端口跳跃的 IPv6 规则装不上：ip6tables 的 nat 表不可用"
        RC_ERR="${RC_ERR}${RC_ERR:+；}端口跳跃的 IPv6 规则未生效：ip6tables 的 nat 表不可用（modprobe nf_nat_ipv6，或改装带 nft 的系统）"
        RC_OK=0
      fi
    fi

    _v4_bad=0
    _v6_bad=0
    for _item in $_spec; do
      case "$_item" in *:*:*) : ;; *) continue ;; esac
      _port=${_item#*:}
      _port=${_port%%:*}
      _range=${_item##*:}
      hop_spec_ok "$_range" || continue
      # iptables 的 --dport 只认单段，逗号组合要拆成多条
      _seg_v4=1
      _seg_v6=1
      for _seg in $(printf '%s' "$_range" | tr ',' ' '); do
        _dport=$(printf '%s' "$_seg" | tr '-' ':')
        iptables -t nat -A "$HOP_CHAIN" -p udp --dport "$_dport" -j REDIRECT --to-ports "$_port" 2>/dev/null \
          || _seg_v4=0
        if [ "$_v6_ready" = '1' ]; then
          ip6tables -t nat -A "$HOP_CHAIN" -p udp --dport "$_dport" -j REDIRECT --to-ports "$_port" 2>/dev/null \
            || _seg_v6=0
        fi
      done
      [ "$_seg_v4" = '1' ] || _v4_bad=1
      [ "$_seg_v6" = '1' ] || _v6_bad=1
      # 需要 v6 却没装上 v6 的段不能算「已装」：宁可回执 0/4，
      # 也不能让面板显示 4/4 而 v6 客户端全断
      _seg_ok=1
      [ "$_seg_v4" = '1' ] || _seg_ok=0
      if [ "$_needs_v6" = '1' ] && { [ "$_v6_ready" != '1' ] || [ "$_seg_v6" != '1' ]; }; then
        _seg_ok=0
      fi
      [ "$_seg_ok" = '1' ] && _ok=$((_ok + 1))
    done
    if [ "$_ok" != "$_total" ]; then
      # v6 那条已经写清原因时别再补这条，否则方向会被指到权限上
      if [ "$_v4_bad" = '1' ] || [ "$_needs_v6" != '1' ]; then
        RC_ERR="${RC_ERR}${RC_ERR:+；}端口跳跃规则只装上 ${_ok}/${_total} 段（检查 root 权限与内核 netfilter）"
      elif [ "$_v6_bad" = '1' ]; then
        RC_ERR="${RC_ERR}${RC_ERR:+；}端口跳跃的 IPv6 规则只装上 ${_ok}/${_total} 段"
      fi
      RC_OK=0
    fi
  fi

  # spec 只在**全部装上**时才落盘。失败也写的话，下一轮「spec 相同 且 表还在」
  # 会命中幂等跳过，直接回报 ${_total}/${_total} —— 把上一版残留规则谎报成新配置已生效
  if [ "$_ok" = "$_total" ]; then
    printf '%s\n' "$_spec" > "$STATE_DIR/hyhop.spec" 2>/dev/null
  fi
  RC_HOP="${_ok}/${_total}"
  if [ "$_ok" = "$_total" ]; then
    log "✓ 端口跳跃规则已生效：${_total} 段（$(hop_backend)）"
  else
    log "! 端口跳跃规则只装上 ${_ok}/${_total} 段"
  fi
}

hy_pidfile() { printf '%s/%s.pid' "$RUN_DIR" "$1"; }


hy_stop() {
  _pidfile=$(hy_pidfile "$1")
  [ -f "$_pidfile" ] || return 0
  _pid=$(cat "$_pidfile" 2>/dev/null)
  if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null; then
    kill "$_pid" 2>/dev/null
    _i=0
    while [ "$_i" -lt 15 ] && kill -0 "$_pid" 2>/dev/null; do
      sleep 0.2 2>/dev/null || sleep 1
      _i=$((_i + 1))
    done
    kill -9 "$_pid" 2>/dev/null
  fi
  rm -f "$_pidfile"
}

# --------------------------- Hysteria2 二进制自愈 ---------------------------
# 部署脚本只在「生成脚本那一刻已经有 Hysteria2 节点」时装二进制，而面板推荐的流程是
# 先部署机器、后加节点 —— 那种情况下 needHysteria 是 0，机器上永远没有 hysteria，
# 节点就只会一直「端口未监听」。这里让 agent 自己补上，装不上就冷静 30 分钟再试，
# 免得每分钟往 GitHub 撞一次。

hy_install_allowed() {
  _f="$STATE_DIR/.hysteria-install-fail"
  [ -f "$_f" ] || return 0
  _ts=$(sed -n '1p' "$_f" 2>/dev/null)
  case "$_ts" in '' | *[!0-9]*) _ts=0 ;; esac
  [ $(( $(date +%s) - _ts )) -ge 1800 ]
}

hy_install() {
  [ -x "$HYSTERIA_BIN" ] && return 0
  if [ "$HYSTERIA_AUTO_INSTALL" != '1' ]; then
    log "! 未找到 hysteria（$HYSTERIA_BIN），已禁用自动安装（HYSTERIA_AUTO_INSTALL=0）"
    log "  手动装：https://v2.hysteria.network/zh/docs/getting-started/Installation/"
    return 1
  fi
  hy_install_allowed || return 1

  case "$(uname -m)" in
    x86_64 | amd64) _arch=amd64 ;;
    aarch64 | arm64) _arch=arm64 ;;
    armv7l | armv7) _arch=arm ;;
    i386 | i686) _arch=386 ;;
    *)
      log "! 不支持的架构 $(uname -m)，无法自动安装 hysteria"
      return 1
      ;;
  esac

  _url="https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-$_arch"
  _tmp="$HYSTERIA_BIN.tmp.$$"
  log "本机没有 hysteria，尝试自动安装（$_url）"
  if http_download "$_url" "$_tmp" && [ -s "$_tmp" ]; then
    chmod 755 "$_tmp" 2>/dev/null
    # 下下来先跑一下：架构不对或文件被截断时，装上去也只会让 hy_ensure 反复失败
    if "$_tmp" version >/dev/null 2>&1; then
      mv -f "$_tmp" "$HYSTERIA_BIN" 2>/dev/null || cp -f "$_tmp" "$HYSTERIA_BIN" 2>/dev/null
      rm -f "$_tmp" "$STATE_DIR/.hysteria-install-fail" 2>/dev/null
      log "✓ 已安装 hysteria $("$HYSTERIA_BIN" version 2>/dev/null | sed -n '1p')"
      return 0
    fi
    log "! 下载到的 hysteria 跑不起来（架构不匹配或文件损坏）"
  else
    log "! hysteria 下载失败（本机可能连不上 GitHub）"
  fi

  rm -f "$_tmp" 2>/dev/null
  printf '%s\n' "$(date +%s)" > "$STATE_DIR/.hysteria-install-fail" 2>/dev/null
  log "  30 分钟内不再重试；也可以回面板复制一次部署命令重跑，或手动装："
  log "  https://v2.hysteria.network/zh/docs/getting-started/Installation/"
  return 1
}

hy_ensure() {
  _inst=$1
  _cfg="$HYSTERIA_DIR/$_inst.yaml"
  [ -f "$_cfg" ] || return 0

  _pidfile=$(hy_pidfile "$_inst")
  if [ -f "$_pidfile" ]; then
    _pid=$(cat "$_pidfile" 2>/dev/null)
    if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null; then
      return 0
    fi
  fi

  # yaml 引用的证书还不存在（ACME 签发中 / 失败）就先别拉起：起来也是秒退，
  # 60 秒一轮的崩溃循环只会刷屏，还把「证书为什么没有」这个真正的线索淹掉
  _cert=$(sed -n 's/^[[:space:]]*cert:[[:space:]]*//p' "$_cfg" 2>/dev/null | sed -n '1p')
  # 值可能带引号：面板的 yaml 序列化遇到某些字符会写成 `cert: "/etc/..."`。
  # 这里必须剥掉再判断 —— 否则 [ -f ] 比的是「带引号字面量」这个文件名，
  # 证书明明在磁盘上也判不存在，hysteria 永远起不来（0.1.34 踩过）。
  # 用参数展开而不是再起一个 sed：hy_ensure 每轮都会跑，能省就省。
  _cert=${_cert#\"}; _cert=${_cert%\"}
  _cert=${_cert#\'}; _cert=${_cert%\'}
  if [ -n "$_cert" ] && [ ! -f "$_cert" ]; then
    log "! 证书未就绪（$_cert），暂不启动 $_inst；ACME 节点请确认域名解析与 80 端口"
    RC_ERR="${RC_ERR}${RC_ERR:+；}证书未就绪：$_cert"
    RC_OK=0
    return 1
  fi

  if [ ! -x "$HYSTERIA_BIN" ]; then
    if ! hy_install; then
      log "! 未找到 hysteria（$HYSTERIA_BIN），跳过 $_inst"
      return 1
    fi
  fi

  mkdir -p "$RUN_DIR" "$LOG_DIR" 2>/dev/null
  _log="$LOG_DIR/$_inst.log"
  # 简单滚动：超过 5MB 就清空，避免小硬盘被日志吃满
  if [ -f "$_log" ]; then
    _size=$(wc -c < "$_log" 2>/dev/null || echo 0)
    [ "$_size" -gt "$LOG_MAX" ] && : > "$_log"
  fi

  # 启动前端口预检（0.2.3.1）：占着本实例端口的若是**升级残留的旧 hysteria 进程**
  # （pid 文件在 RUN_DIR/目录迁移或 agent.env 跨版本后断链，hy_ensure 看不到旧
  # pid），直接清掉再拉起 —— 否则新实例 bind 失败进入每轮崩溃循环，而旧实例还在
  # 用旧配置服务（配置漂移，面板与机器对不上）。实测场景：升级后 FATAL
  # 「listen udp :24578: bind: address already in use」且节点还在跑（旧实例活着）。
  # 只清 hysteria 家族进程（streamd/hysteria），撞端口的别的服务不动、只记日志
  # 端口提取用 grep -oE 而不是 sed：js-yaml 对「:24578」这种冒号开头的值会加引号
  # （实测输出 listen: ":24578"），0.2.4 的 sed 正则在引号处匹配失败、_lport 恒空、
  # 预检静默跳过 —— grep '^listen:' 先锁行再抽数字段，对带引号 / 不带引号都鲁棒
  _lport=$(grep '^listen:' "$_cfg" 2>/dev/null | grep -oE '[0-9]+' | head -n 1)
  if [ -n "$_lport" ]; then
    _holders=$(ss -lunp 2>/dev/null | grep ":$_lport " || netstat -lunp 2>/dev/null | grep ":$_lport " || true)
    for _hp in $(printf '%s\n' "$_holders" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u); do
      [ -n "$_hp" ] || continue
      _hn=$(ps -p "$_hp" -o comm= 2>/dev/null || true)
      case "$_hn" in
        hysteria | streamd | *hysteria*)
          kill "$_hp" 2>/dev/null && log "  · 清理升级残留的旧 hysteria 进程（pid=$_hp 占 $_lport/udp），重新拉起"
          ;;
        *)
          [ -n "$_hn" ] && log "  ! $_lport/udp 被其他进程占用（$_hn pid=$_hp），不自动处理"
          ;;
      esac
    done
  fi

  nohup "$HYSTERIA_BIN" server -c "$_cfg" >> "$_log" 2>&1 &
  echo $! > "$_pidfile"
  log "已启动 Hysteria2 实例 $_inst"
  # 「已启动」只说明 nohup 派生成功。hysteria 遇到 YAML 非法、证书读不了、
  # 端口被占会启动即退，留给 verify_started_hy 统一核对并把死因翻出来
  NP_STARTED_HY="${NP_STARTED_HY}${NP_STARTED_HY:+ }$_inst"
  NP_JUST_RESTARTED=1
}

# $1 = 需要重启的实例名（空格分隔，可为空）
hy_sync() {
  _restart=" ${1:-} "

  # 1. 面板已经不认的实例：停掉并删配置
  for _f in "$HYSTERIA_DIR"/node-*.yaml; do
    [ -f "$_f" ] || continue
    _inst=$(basename "$_f" .yaml)
    case " ${NP_HY2_LIST:-} " in
      *" $_inst:"*) : ;;
      *)
        hy_stop "$_inst"
        rm -f "$_f" "$LOG_DIR/$_inst.log" 2>/dev/null
        log "已移除 Hysteria2 实例 $_inst"
        ;;
    esac
  done

  # 2. 配置变过的先停，再统一确保在跑（没跑的就拉起来）
  _ok=0
  _total=0
  for _item in ${NP_HY2_LIST:-}; do
    _inst=${_item%%:*}
    _total=$((_total + 1))
    case "$_restart" in
      *" $_inst "*) hy_stop "$_inst" ;;
    esac
    if hy_ensure "$_inst"; then
      _ok=$((_ok + 1))
    else
      RC_HY_FAIL="${RC_HY_FAIL:-}${RC_HY_FAIL:+、}${_inst}"
      RC_OK=0
    fi
  done
  [ "$_total" -gt 0 ] && RC_HY="$_ok/$_total"
}

# 一轮存活核对：死进程的 pid 文件顺手清掉；死因（实例日志里的 FATAL 行）带进
# agent 日志。端口被占（bind: address already in use）是特例 —— 占用者多半是
# **升级残留的旧实例**（pid 文件在 RUN_DIR/agent.env 跨版本后断链，hy_stop/hy_ensure
# 都管不到它），按端口清掉这个家族进程后当轮重拉一次，不再等下一轮 60s；
# 重拉仍失败才进回执失败。其余死因照旧直接报。
verify_hy_round() {
  for _inst in ${NP_STARTED_HY:-}; do
    _pidfile=$(hy_pidfile "$_inst")
    _pid=$(cat "$_pidfile" 2>/dev/null)
    if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null; then
      continue
    fi
    rm -f "$_pidfile" 2>/dev/null
    _why=$(grep 'FATAL' "$LOG_DIR/$_inst.log" 2>/dev/null | tail -n 1 | cut -c1-200)
    if [ -n "$_why" ]; then
      log "! Hysteria2 实例 $_inst 启动后立即退出：$_why"
    else
      log "! Hysteria2 实例 $_inst 启动后立即退出（$LOG_DIR/$_inst.log 未见 FATAL 记录）"
    fi
    log "  完整日志：tail -50 $LOG_DIR/$_inst.log"
    case "$_why" in
      *"address already in use"*)
        _lport=$(printf '%s' "$_why" | sed -n 's/.*listen udp :\([0-9][0-9]*\).*/\1/p')
        if [ -n "$_lport" ]; then
          _holders=$(ss -lunp 2>/dev/null | grep ":$_lport " || netstat -lunp 2>/dev/null | grep ":$_lport " || true)
          for _hp in $(printf '%s\n' "$_holders" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u); do
            [ -n "$_hp" ] || continue
            _hn=$(ps -p "$_hp" -o comm= 2>/dev/null || true)
            case "$_hn" in
              hysteria | streamd | *hysteria*)
                kill "$_hp" 2>/dev/null && log "  · 清理占用 $_lport/udp 的旧 hysteria 进程（pid=$_hp）"
                ;;
              *)
                [ -n "$_hn" ] && log "  · $_lport/udp 被其他进程占用（$_hn pid=$_hp），不自动处理"
                ;;
            esac
          done
          # 第一遍：清完占用者就重拉一轮再核对，不急着进回执失败
          if [ "${1:-1}" = '1' ]; then
            NP_HY_REBIND="${NP_HY_REBIND:-} $_inst"
            continue
          fi
        fi
        ;;
    esac
    RC_HY_FAIL="${RC_HY_FAIL:-}${RC_HY_FAIL:+、}${_inst}"
    RC_ERR="${RC_ERR}${RC_ERR:+；}Hysteria2 启动即退出：${_inst}${_why:+（$_why）}"
    RC_OK=0
  done
}

verify_started_hy() {
  NP_HY_REBIND=''
  verify_hy_round 1
  if [ -n "$NP_HY_REBIND" ]; then
    for _inst in $NP_HY_REBIND; do hy_ensure "$_inst"; done
    verify_hy_round 2
    NP_HY_REBIND=''
  fi
  NP_STARTED_HY=''
}

# ------------------------------- 配置包 -------------------------------------

fetch_bundle() {
  # 第一个参数是 body 的落盘位置：状态码从 stdout 回，内容进文件，
  # 这样 4xx 的响应体也不会被 curl -f 丢掉
  _url="$NP_BASE_URL/api/agent/bundle?token=$AGENT_TOKEN&v=$VERSION&hash=${NP_HASH:-}"
  _ip=''
  [ "$REPORT_IP" = '1' ] && _ip=$(public_ip)
  [ -n "$_ip" ] && _url="$_url&ip=$_ip"
  http_probe "$_url" "Authorization: Bearer $AGENT_TOKEN" "$1"
}

# 401 = 面板上已经没有这个 token（服务器 / 节点记录被删，或 token 被重置）。
# 这是唯一可信的「我被摘掉了」信号；连不上（000）绝不能算。
#
# 判定之后不做「自杀」：systemd 的 Restart=always 会把进程再拉起来、
# KillMode=process 又让自停命令和停止信号互相打架，cron 模式下更是没法安全摘掉
# 自己那行 crontab；更要紧的是，面板从备份恢复 / 换域名时 token 会短暂对不上，
# 那会把一整片活节点误停。所以这里只做两件不伤人的事：
#   1) 日志从每轮一条收敛成一条（带恢复与卸载的出路）
#   2) 轮询降到 ORPHAN_INTERVAL，面板记录恢复后自己回来，不用登机器
# 第一个参数是最小记录间隔（秒），后面是日志正文。
# 去重不能只靠内存变量：--once（cron）模式下每轮都是新进程
orphan_log() {
  _gap=$1
  shift
  _now=$(date +%s)
  _last=$(cat "$STATE_DIR/.orphan.log" 2>/dev/null)
  case "$_last" in '' | *[!0-9]*) _last=0 ;; esac
  [ $((_now - _last)) -ge "$_gap" ] || return 0
  printf '%s\n' "$_now" > "$STATE_DIR/.orphan.log" 2>/dev/null
  log "$@"
}

orphan_note() {
  _now=$(date +%s)
  # .orphan 存两列：401 起点、是否已跨过宽限期（1 = 已经降级过）
  _first=''
  _tripped=''
  # 2>/dev/null 必须写在 < 前面：重定向按从左到右处理，文件不存在时
  # 先报错的那条已经打到 stderr 了，后面的 2>/dev/null 根本来不及生效
  read _first _tripped 2>/dev/null < "$STATE_DIR/.orphan"
  case "$_first" in
    '' | *[!0-9]*)
      _first=$_now
      printf '%s 0\n' "$_first" > "$STATE_DIR/.orphan" 2>/dev/null
      ;;
  esac
  _age=$((_now - _first))

  if [ "$_age" -ge "$ORPHAN_GRACE" ]; then
    NP_ORPHAN=1
    if [ "$_tripped" != '1' ]; then
      # 跨过宽限期的这一轮必须立刻说清楚（后面转成一天一条）
      printf '%s 1\n' "$_first" > "$STATE_DIR/.orphan" 2>/dev/null
      # 两行合成一次 log：日志按「一次记录」去重，分两次调会把第二行吃掉
      orphan_log 0 "✗ 面板持续不认这台机器（HTTP 401，已 $((_age / 60)) 分钟）：服务器 / 节点记录可能已被删除
  已转为每 ${ORPHAN_INTERVAL}s 低频重试（面板恢复后自动回来）；要彻底摘掉：sh $STATE_DIR/uninstall.sh"
    else
      orphan_log 86400 "✗ 面板仍不认这台机器（HTTP 401，已 $((_age / 3600)) 小时）：记录可能已被删除；卸载：sh $STATE_DIR/uninstall.sh"
    fi
  else
    orphan_log 3600 "✗ 面板不认这台机器（HTTP 401）：token 失效或记录已删除；$((ORPHAN_GRACE / 60)) 分钟后转低频重试"
  fi

  RC_ERR="面板不认这台机器（HTTP 401）"
  return 1
}

# 拿回 200 就说明 token 又是有效的（重新部署 / 面板恢复），把宽限期从头算
orphan_clear() {
  NP_ORPHAN=0
  [ -f "$STATE_DIR/.orphan" ] || return 0
  rm -f "$STATE_DIR/.orphan" "$STATE_DIR/.orphan.log" 2>/dev/null
  log "✓ 面板恢复认可这台机器，轮询间隔回到 ${INTERVAL}s"
}

# 返回 0 = 应用了配置，1 = 没变化或失败
apply_bundle() {
  CURRENT_ACTION=apply
  _body="$RUN_DIR/bundle.body.$$"
  NP_HTTP_CODE=$(fetch_bundle "$_body")
  _out=$(cat "$_body" 2>/dev/null)
  rm -f "$_body" 2>/dev/null
  LAST_FETCH_OK=0

  case "$NP_HTTP_CODE" in
    401)
      orphan_note
      return 1
      ;;
    000 | '')
      # 暂时状态：网络断了、DNS 挂了、面板没起、反代在重启。
      # 记成网络失败（np_advance_link 据此计失败次数并切换主备），
      # 但不在这里退避 —— 等待时长由主循环统一算，重试节奏只在一处控制。
      NP_LINK_FAIL=1
      log "✗ 无法连接面板：$NP_BASE_URL"
      RC_ERR="无法连接面板 $NP_BASE_URL"
      return 1
      ;;
  esac

  if [ -z "$_out" ]; then
    NP_LINK_FAIL=1
    log "✗ 面板返回空内容（HTTP $NP_HTTP_CODE）：$NP_BASE_URL"
    RC_ERR="面板返回空内容（HTTP $NP_HTTP_CODE）"
    return 1
  fi
  # 能拿到内容就说明通道是通的，回执才有意义
  LAST_FETCH_OK=1
  orphan_clear

  case "$_out" in
    '#UNCHANGED'*) return 1 ;;
    '#ERROR'*)
      log "✗ 面板拒绝：${_out#\#ERROR }"
      LAST_FETCH_OK=0
      RC_OK=0
      RC_ERR="面板拒绝配置：${_out#\#ERROR }"
      return 1
      ;;
  esac

  _tmp="$RUN_DIR/bundle.$$.sh"
  printf '%s\n' "$_out" > "$_tmp" || return 1
  # 语法预检：反代、CDN、本机代理都可能返回 **HTTP 200 的错误页**（HTML / 纯文本），
  # 直接 sh 执行会喷出「syntax error near unexpected token」并报「配置包执行失败」，
  # 看起来像面板生成的包坏了，实际是链路中间有人插了一页。这里拦一道，
  # 报「返回内容不是脚本」，并把开头几个字记下来方便一眼认出是什么页面。
  if ! sh -n "$_tmp" 2>/dev/null; then
    _head=$(printf '%s' "$_out" | tr '\n' ' ' | cut -c1-120)
    log "✗ 面板返回的内容不是脚本（可能是代理/反代的错误页）：$NP_BASE_URL"
    log "  开头：${_head:-（空）}"
    RC_ERR="面板返回内容不是脚本（HTTP $NP_HTTP_CODE）"
    # 算链路失败：换备用地址很可能就能拿到真包，交给主备切换去试
    NP_LINK_FAIL=1
    LAST_FETCH_OK=0
    rm -f "$_tmp"
    return 1
  fi
  _blog="$RUN_DIR/bundle.$$.log"
  if sh "$_tmp" > "$_blog" 2>&1; then
    cat "$_blog" >> "$LOG_DIR/agent.log" 2>/dev/null
    rm -f "$_tmp" "$_blog"
    # state.env 给下一轮用；changed.env 记录这一轮哪些文件真的变了，决定要不要重载服务
    # 必须先判存在：`.` 是 POSIX 特殊内建，源一个不存在的文件在 dash / busybox ash
    # 里会让**整个非交互 shell 直接退出**（2>/dev/null 只吞掉了报错）。配置包把
    # 状态文件写到别的目录时，agent 就是在这里静默猝死的，OpenRC 只会显示 crashed
    [ -f "$STATE_DIR/state.env" ] && . "$STATE_DIR/state.env" 2>/dev/null
    [ -f "$STATE_DIR/changed.env" ] && . "$STATE_DIR/changed.env" 2>/dev/null
    # 变更项写进日志：事后对时间线时，「这轮到底改了什么」比「更新了」有用得多
    _what=''
    if [ "${NP_CHANGED_XRAY:-0}" = '1' ]; then
      if [ "$(kernel_id)" = 'netcore' ]; then _what='sing-box'; else _what='Xray'; fi
    fi
    [ -n "${NP_CHANGED_HY:-}" ] && _what="${_what}${_what:+、}Hysteria2${NP_CHANGED_HY}"
    log "✓ 配置已更新（hash ${NP_HASH:-?}，变更：${_what:-无}）"
    CURRENT_ACTION=tick
    return 0
  fi

  # 失败原因不能只写「详见 agent.log」：面板上看到的必须是「iptables 没装 / gost 起不来」
  # 这种能直接行动的信息，否则规则会永远停在「等待同步」
  _why=$(tail -n 3 "$_blog" 2>/dev/null | tr '\n' ' ' | cut -c1-300)
  cat "$_blog" >> "$LOG_DIR/agent.log" 2>/dev/null
  log "✗ 配置包执行失败：${_why:-详见 $LOG_DIR/agent.log}"
  rm -f "$_tmp" "$_blog"
  LAST_FETCH_OK=1
  RC_OK=0
  RC_ERR="配置包执行失败：${_why:-详见 $LOG_DIR/agent.log}"
  CURRENT_ACTION=tick
  return 1
}

# 逐条应用一份证书清单（$1 = 处理函数名，清单由 stdin 提供）。
#
# 清单格式是「一条一行，字段用 | 分隔」（面板侧 lib/agentBundle.js 生成）。
# 但 agent 的输入不完全受面板控制：**回滚面板版本**时，老面板下发的还是
# 「空格分隔的一整行」。那种情况下 IFS='|' 只能拆出 3 段，第 3 段会把后面所有
# 记录的路径一起吞掉 —— openssl 于是把证书覆盖成新的一对、私钥写到怪路径，
# 而这两个文件此后都存在，ensure_*_cert 直接跳过，**证书永久不配对**，
# 得人工删文件才恢复。所以这里认「一条记录只应有 3 段」：第 3 段里还出现 |
# 就说明这一行挤了多条，退回按空白拆词（与旧 agent 行为一致）。
#
# 用 heredoc 而不是 `printf | while`：管道里的 while 跑在子 shell，
# ensure_acme_cert 设置的 RC_OK / RC_ERR 会随子 shell 一起丢掉，
# 回执就变成「一切正常」，面板上看不出证书没签下来。
apply_cert_list() {
  _handler=$1
  while IFS='|' read -r _cn _crt _key; do
    [ -n "$_cn" ] || continue
    case "$_key" in
      *'|'*)
        _line="$_cn|$_crt|$_key"
        for _rec in $_line; do
          _rest=${_rec#*|}
          "$_handler" "${_rec%%|*}" "${_rest%%|*}" "${_rest#*|}"
        done
        continue
        ;;
    esac
    "$_handler" "$_cn" "$_crt" "$_key"
  done
}

apply_services() {
  # 停用时这里**不能跳过**：配置包里已经没有节点了，必须应用一次才能把 Xray 的入站
  # 和 Hysteria2 实例真正关掉 —— 那正是「停用」要做的事。跳过的话节点会一直跑着。
  # 之后每轮（1 小时一次）配置没变，只会走「进程还在不在」的检查，不会反复重载。
  #
  # 中转机没有节点域资源：证书 / Xray / Hysteria2 / hop 全部跳过，
  # 只做端口自检（转发规则由 bundle 里的收敛脚本在 apply_bundle 阶段执行）
  if [ "$RELAY_ONLY" = '1' ]; then
    [ "$NP_JUST_RESTARTED" = '1' ] && sleep 1 2>/dev/null
    probe_ports
    return 0
  fi

  # 证书先就位，否则 Xray 起来会因为找不到证书而失败
  apply_cert_list ensure_self_cert <<NP_SELF_CERTS_EOF
${NP_SELF_CERTS:-}
NP_SELF_CERTS_EOF
  apply_cert_list ensure_acme_cert <<NP_ACME_CERTS_EOF
${NP_ACME_CERTS:-}
NP_ACME_CERTS_EOF
  # 自签证书就位后立刻算指纹：首轮生成的证书当轮回执就能把指纹带给面板，
  # 面板订阅从 allowInsecure 切到 pcs 不用等第二轮
  collect_selfcert_fps

  if [ "$1" = 'changed' ]; then
    [ "${NP_CHANGED_XRAY:-0}" = '1' ] && reload_xray
    hy_sync "${NP_CHANGED_HY:-}"
    # 用完即清，避免下一轮把实例又重启一遍
    printf "NP_CHANGED_XRAY=0\nNP_CHANGED_HY=''\n" > "$STATE_DIR/changed.env" 2>/dev/null
  else
    hy_sync ''
  fi

  # 配置没变也要收敛：Xray 崩了 / 开机没自启时把它拉起来（否则端口永久空着）
  xray_ensure

  # 端口跳跃的转发表同样每轮核一次：机器重启后规则会没（nft 表不持久），
  # 但 state 文件还在 —— 只比 state 会让「重启后跳跃静默失效」
  hop_apply

  # 等服务把端口 bind 上再自检；每轮都跑一次 ss，开销可以忽略
  [ "$NP_JUST_RESTARTED" = '1' ] && sleep 1 2>/dev/null
  verify_started_hy
  probe_ports
}

# ------------------------------- 流量采集 -----------------------------------
# 中间格式统一成「email uplink|downlink 字节数」，最后用一段 awk 汇总

# 把 },{ 拆成一行一条记录（busybox sed 也认这个写法）
split_records() {
  sed 's/},{/}\
{/g'
}

collect_xray() {
  [ "${NP_XRAY_NODES:-0}" -gt 0 ] 2>/dev/null || return 0
  _bin=$(stats_cli)
  if [ ! -x "$_bin" ]; then
    # netcore 机器缺统计客户端时绝不能静默：usedBytes 不增长 = 配额失效，必须让回执可见
    if [ "$(kernel_id)" = 'netcore' ]; then
      RC_OK=0
      RC_ERR='sing-box 机器缺少统计客户端（np-statsq）：本机无按用户流量计量，配额不生效。重跑部署命令安装，或按面板说明配置自编译 sing-box 发行源'
      log "! $RC_ERR"
    fi
    return 0
  fi

  "$_bin" api statsquery --server="${NP_STATS:-127.0.0.1:10085}" -pattern 'user>>>' -reset 2>/dev/null \
    | tr -d ' \r\n\t' \
    | split_records \
    | awk '
      {
        if (!match($0, /"name":"[^"]*"/)) next
        nm = substr($0, RSTART + 8, RLENGTH - 9)
        if (!match($0, /"value":[0-9]+/)) next
        val = substr($0, RSTART + 8, RLENGTH - 8) + 0
        if (val <= 0) next
        n = split(nm, p, ">>>")
        # 用户 counter 分段：Xray 与 sing-box 的 v2ray_api 都沿用 V2Ray 4 段规范
        #   user>>>email>>>traffic>>>(uplink|downlink)
        # 3 段分支是上线前的兼容保险，自构建包真机实测确认 4 段后可删
        if (p[1] != "user") next
        if (n == 4 && p[3] == "traffic") seg = p[4]
        else if (n == 3) seg = p[3]
        else next
        if (seg == "uplink") print p[2], "uplink", val
        else if (seg == "downlink") print p[2], "downlink", val
      }'
}

# 节点维度用量：Xray 每个入站都带 tag `node-<节点ID>`，入站计数器正好就是该节点的总流量。
# 注意入站总数 ≠ 用户总和（可能有未认证流量），所以它只用于「哪台节点在跑量」的报表，
# 不参与用户额度计算。
collect_xray_nodes() {
  [ "${NP_XRAY_NODES:-0}" -gt 0 ] 2>/dev/null || return 0
  _bin=$(stats_cli)
  # 与 collect_xray 同一条降级路：netcore 缺统计客户端时错误要可见，不能静默归零
  if [ ! -x "$_bin" ]; then
    if [ "$(kernel_id)" = 'netcore' ] && [ -z "$RC_ERR" ]; then
      RC_OK=0
      RC_ERR='sing-box 机器缺少统计客户端（np-statsq）：本机无按用户流量计量，配额不生效。重跑部署命令安装，或按面板说明配置自编译 sing-box 发行源'
      log "! $RC_ERR"
    fi
    return 0
  fi

  "$_bin" api statsquery --server="${NP_STATS:-127.0.0.1:10085}" -pattern 'inbound>>>' -reset 2>/dev/null \
    | tr -d ' \r\n\t' \
    | split_records \
    | awk '
      {
        if (!match($0, /"name":"[^"]*"/)) next
        nm = substr($0, RSTART + 8, RLENGTH - 9)
        if (!match($0, /"value":[0-9]+/)) next
        val = substr($0, RSTART + 8, RLENGTH - 8) + 0
        if (val <= 0) next
        n = split(nm, p, ">>>")
        # 入站 counter 分段与用户 counter 同理：Xray 与 sing-box 的 v2ray_api 都沿用
        # V2Ray 4 段规范（user>>>email>>>traffic>>>方向），3 段分支是兼容保险
        if (p[1] != "inbound") next
        if (n == 4 && p[3] == "traffic") seg = p[4]
        else if (n == 3) seg = p[3]
        else next
        if (seg == "uplink") print p[2], "uplink", val
        else if (seg == "downlink") print p[2], "downlink", val
      }' \
    | awk '
      { up[$1] += ($2 == "uplink" ? $3 : 0); down[$1] += ($2 == "downlink" ? $3 : 0); seen[$1] = 1 }
      END {
        for (t in seen) {
          # 只认自家入站（node-<id>），api / metrics 之类的内部入站直接跳过
          if (t !~ /^node-/) continue
          id = substr(t, 6)
          if (id == "") continue
          printf "node:%s %d %d\n", id, up[t], down[t]
        }
      }'
}

collect_hysteria() {
  for _item in ${NP_HY2_LIST:-}; do
    _inst=${_item%%:*}
    _rest=${_item#*:}
    _port=${_rest%%:*}
    _secret=${_rest#*:}
    _resp=$(http_get "http://127.0.0.1:$_port/traffic?clear=1" "Authorization: $_secret" 5)
    [ -n "$_resp" ] || continue
    _rows="$RUN_DIR/hy.$$.rows"
    printf '%s' "$_resp" \
      | tr -d ' \r\n\t' \
      | sed 's/},"/}\
"/g' \
      | awk '
        {
          i = index($0, "\":{\"tx\"")
          if (i < 3) next
          # 记录形如 {"u<id>":{"tx":1,"rx":2}：取第一个引号到 :{"tx" 之间，再去掉引号
          email = substr($0, 2, i - 2)
          gsub(/"/, "", email)
          if (email == "") next
          rest = substr($0, i)
          tx = 0; rx = 0
          if (match(rest, /"tx":[0-9]+/)) tx = substr(rest, RSTART + 5, RLENGTH - 5) + 0
          if (match(rest, /"rx":[0-9]+/)) rx = substr(rest, RSTART + 5, RLENGTH - 5) + 0
          if (tx > 0) print email, "uplink", tx
          if (rx > 0) print email, "downlink", rx
        }' > "$_rows" 2>/dev/null
    cat "$_rows" 2>/dev/null
    # 一个 Hysteria2 实例就是一个节点：把该实例下所有用户的流量求和即为节点用量
    awk -v nid="${_inst#node-}" '
      { up += ($2 == "uplink" ? $3 : 0); down += ($2 == "downlink" ? $3 : 0) }
      END { if (up + down > 0) printf "node:%s %d %d\n", nid, up, down }
    ' "$_rows" 2>/dev/null
    rm -f "$_rows"
  done
}

collect_stats() {
  _raw="$RUN_DIR/stats.$$.raw"
  : > "$_raw"
  collect_xray >> "$_raw" 2>/dev/null
  collect_xray_nodes >> "$_raw" 2>/dev/null
  collect_hysteria >> "$_raw" 2>/dev/null

  # 用户行与节点行分开汇总：email up down / node:<id> up down
  # 注意 node: 行（collect_xray_nodes / collect_hysteria 输出）已是最终格式「key up down」，
  # 而 email 行是中间格式「email uplink|downlink 字节」—— 分支处理不能混
  awk '
    {
      if ($1 ~ /^node:/) {
        nup[$1] += $2 + 0; ndown[$1] += $3 + 0; nseen[$1] = 1
      } else {
        up[$1] += ($2 == "uplink" ? $3 : 0); down[$1] += ($2 == "downlink" ? $3 : 0); seen[$1] = 1
      }
    }
    END {
      for (e in seen) printf "%s %d %d\n", e, up[e], down[e]
      for (t in nseen) printf "%s %d %d\n", t, nup[t], ndown[t]
    }
  ' "$_raw" > "$RUN_DIR/stats.agg" 2>/dev/null
  rm -f "$_raw"
}

# ------------------------------ 流量对账（v2） -------------------------------
# 0.1.16 起（面板下发 NP_REPORT_V2=1 时启用）：本轮增量先并入磁盘上的累计值，
# 上报改发「累计值 + 单调递增序号 + 实例代数 gen」，服务端拿差值入账 ——
# 丢一轮上报只是让这部分量晚一轮到账，不再像纯增量模式那样丢一次就永久丢量。
# 序号每次尝试上报都 +1 并先落盘：HTTP 超时重传由服务端按序号挡住。
# gen 与 totals 同生命周期：重装（STATE_DIR 被删）后重新生成，面板看到新 gen
# 就知道「这台机器的计数器从头开始了」—— 只建基线不入账，两个方向都不会错账
# （旧 seq 比面板水位小会被当重复丢弃；删记录重接入会把全量历史重算一遍）。

gen_of() {
  cat "$STATE_DIR/totals.gen" 2>/dev/null
}

gen_make() {
  # 8 字节随机 hex；/dev/urandom 不可用时回退 时间戳-PID（同一台机器上仍唯一）
  _g=$(head -c 8 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')
  case "$_g" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) _g="$(date +%s 2>/dev/null)-$$" ;;
  esac
  printf '%s\n' "$_g" > "$STATE_DIR/totals.gen" 2>/dev/null
  printf '%s' "$_g"
}

merge_totals() {
  _totals="$STATE_DIR/totals"
  # 累计文件首轮还不存在：先建空文件，否则下面的 awk 两文件里第一个打不开，
  # gawk/busybox 直接 fatal 退出（还被 2>/dev/null 吞掉），totals 永远建不起来
  if [ ! -f "$_totals" ]; then
    : > "$_totals" 2>/dev/null || return 0
    gen_make > /dev/null
  fi
  : > "$_totals.new" 2>/dev/null || return 0
  # 第一文件是旧累计，第二文件是本轮增量（都已是「key up down」最终格式）
  awk '
    function add(k, u, d) { up[k] += u; down[k] += d; seen[k] = 1 }
    NR == FNR { add($1, $2 + 0, $3 + 0); next }
    { add($1, $2 + 0, $3 + 0) }
    END { for (k in seen) printf "%s %d %d\n", k, up[k] + 0, down[k] + 0 }
  ' "$_totals" "$RUN_DIR/stats.agg" > "$_totals.new" 2>/dev/null
  if [ -s "$_totals.new" ] || [ -s "$_totals" ]; then
    mv "$_totals.new" "$_totals" 2>/dev/null || rm -f "$_totals.new" 2>/dev/null
  else
    rm -f "$_totals.new" 2>/dev/null
  fi
  : > "$RUN_DIR/stats.agg"
}

report_v2() {
  _totals="$STATE_DIR/totals"
  [ -s "$_totals" ] || return 0

  _seq=$(cat "$STATE_DIR/.seq" 2>/dev/null)
  case "$_seq" in '' | *[!0-9]*) _seq=0 ;; esac
  _seq=$((_seq + 1))
  printf '%s\n' "$_seq" > "$STATE_DIR/.seq" 2>/dev/null

  # gen 丢了（手删）就补一个：面板会把它当新代数建基线，丢的只是 60 秒的量
  _gen=$(gen_of)
  [ -n "$_gen" ] || _gen=$(gen_make)

  _ip=''
  [ "$REPORT_IP" = '1' ] && _ip=$(public_ip)
  _url="$NP_BASE_URL/api/agent/report?token=$AGENT_TOKEN&v=$VERSION"
  [ -n "$_ip" ] && _url="$_url&ip=$_ip"

  _f="$RUN_DIR/report.$$.json"
  {
    printf '{"v2":1,"seq":%d,"gen":"%s","totals":[' "$_seq" "$_gen"
    awk 'BEGIN { ORS = "" } $1 !~ /^node:/ { printf "%s[\"%s\",%d,%d]", sep, $1, $2, $3; sep = "," }' "$_totals"
    printf '],"nodes":['
    awk 'BEGIN { ORS = "" } $1 ~ /^node:/ { printf "%s[\"%s\",%d,%d]", sep, substr($1, 6), $2, $3; sep = "," }' "$_totals"
    printf ']}\n'
  } > "$_f" 2>/dev/null

  if http_post_json "$_url" "$_f" "Authorization: Bearer $AGENT_TOKEN" >/dev/null; then
    log "↑ 已上报累计流量（序号 $_seq）"
  else
    log "✗ 流量上报失败（累计值已保留，下一轮自动补报）"
  fi
  rm -f "$_f"
}

report() {
  # 孤儿模式（面板持续回 401）：上报必然失败，静默跳过 —— v2 的累计值完好保留在
  # totals 里，面板记录恢复 / 重新部署后按 gen 建基线自动接上；每 60 秒一条
  # 「✗ 流量上报失败」只会把降频后的日志又刷成噪音
  if [ "$NP_ORPHAN" = '1' ]; then
    if [ "$NP_REPORT_V2" = '1' ]; then
      merge_totals
    fi
    return 0
  fi

  # v1（旧面板）：纯增量上报，成功才清零 —— 丢一轮就永久丢，v2 的动因就是它
  if [ "$NP_REPORT_V2" = '1' ]; then
    merge_totals
    report_v2
    return
  fi

  [ -s "$RUN_DIR/stats.agg" ] || return 0
  _url="$NP_BASE_URL/api/agent/report?token=$AGENT_TOKEN&v=$VERSION"
  _ip=''
  [ "$REPORT_IP" = '1' ] && _ip=$(public_ip)
  [ -n "$_ip" ] && _url="$_url&ip=$_ip"

  _res=$(http_post "$_url" "$RUN_DIR/stats.agg" "Authorization: Bearer $AGENT_TOKEN")
  if [ -n "$_res" ]; then
    log "↑ 已上报 $(wc -l < "$RUN_DIR/stats.agg" 2>/dev/null | tr -d ' ') 位用户流量"
    : > "$RUN_DIR/stats.agg"
  else
    log "✗ 流量上报失败（增量数据丢失，下一轮重新采集）"
  fi
}

# -------------------------------- 同步回执 ----------------------------------
# 「配置发出去了」不等于「配置生效了」。每轮把本机的实际结果报回面板：
# 应用到的 hash + 服务重载成败 + 失败原文，面板据此显示「已同步 / 待同步 / 同步失败」。
#
# 只在结果变化、或距上次超过 10 分钟时才发 —— 否则每台机器每分钟都多一个请求，
# 面板上的「最近回执时间」也没必要精确到秒。

receipt_escape() {
  sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/ /g' | tr -d '\r' | tr '\n' ' ' | cut -c1-400
}

# 入口流量采集（中转机）：读 iptables 计数器，按规则 ID 汇总入站字节。
#   np-relay:<id>        iptables DNAT 规则（PREROUTING）
#   np-relay-count:<id>  gost 规则的计数规则（自定义链 NP_RELAY_COUNT）
# 输出 id bytes 到 relay-traffic.txt；面板按「本次原值 - 上次原值」累计。
# 注意：只统计客户端 → 入口机方向；回程由 conntrack 反向 NAT，不进 PREROUTING。
collect_relay_traffic() {
  [ "$RELAY_ONLY" = '1' ] || return 0
  # iptables 可能装在 /usr/sbin，而 agent 的 PATH 不一定包含
  export PATH="$PATH:/usr/sbin:/sbin"
  if ! command -v iptables >/dev/null 2>&1; then
    # gost 转发不依赖 iptables，但流量统计依赖它的计数链；只提示一次，装好后自动恢复
    if [ ! -f "$STATE_DIR/.traffic-no-iptables" ]; then
      log "! 中转流量统计需要 iptables，但本机未安装：计数链无法读取；装好后会自动恢复"
      : > "$STATE_DIR/.traffic-no-iptables" 2>/dev/null
    fi
    return 0
  fi
  rm -f "$STATE_DIR/.traffic-no-iptables" 2>/dev/null
  mkdir -p "$RUN_DIR" 2>/dev/null
  {
    iptables -t nat -L PREROUTING -v -n -x 2>/dev/null
    iptables -t nat -L NP_RELAY_COUNT -v -n -x 2>/dev/null
    iptables -t mangle -L NP_RELAY_BACK -v -n -x 2>/dev/null
  } | awk '
    {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^np-relay-count:/) { id = $i; sub(/^np-relay-count:/, "", id); up[id] += $2; break }
        if ($i ~ /^np-relay-back:/) { id = $i; sub(/^np-relay-back:/, "", id); down[id] += $2; break }
        if ($i ~ /^np-relay:/) { id = $i; sub(/^np-relay:/, "", id); up[id] += $2; break }
      }
    }
    END {
      for (id in up) print id, up[id], down[id]
      for (id in down) if (!(id in up)) print id, 0, down[id]
    }
  ' > "$RUN_DIR/relay-traffic.txt" 2>/dev/null || true
  return 0
}

send_receipt() {
  # 签名要写进 state 文件的第二行：先把换行压掉，否则永远读不回原值、每轮都重发。
  # 指纹清单也进签名：证书重签 → 指纹变化 → 回执立即重发，面板订阅里的 pcs 才不会拿着旧指纹
  # 流量总量也进签名：有流量就刷新回执，没流量则不重复发
  # 入口机诊断结果同样进签名：结果一到就优先回执，不等 10 分钟
  _traffic_sum=$(awk '{ s += $2 + $3 } END { print s + 0 }' "$RUN_DIR/relay-traffic.txt" 2>/dev/null)
  _probe_sig=$(tr '\n' ' ' 2>/dev/null < "$STATE_DIR/relay-probe.json")
  _sig="${NP_HASH:-}|$RC_OK|$RC_XRAY|$RC_HY|${RC_HOP:-}|${BAD_PORTS:-}|$(printf '%s' "$RC_ERR" | tr '\n' ' ')|$(tr '\n' ' ' 2>/dev/null < "$RUN_DIR/selfcerts.list")|${_traffic_sum:-0}|$(printf '%s' "$_probe_sig" | cut -c1-200)"
  _last=''
  _ts=0
  if [ -f "$STATE_DIR/.receipt" ]; then
    _ts=$(sed -n '1p' "$STATE_DIR/.receipt" 2>/dev/null)
    _last=$(sed -n '2p' "$STATE_DIR/.receipt" 2>/dev/null)
  fi
  case "$_ts" in '' | *[!0-9]*) _ts=0 ;; esac
  _now=$(date +%s)
  if [ "$_last" = "$_sig" ] && [ $((_now - _ts)) -lt 600 ]; then
    return 0
  fi

  _err=$(printf '%s' "$RC_ERR" | receipt_escape)
  _ok=false
  [ "$RC_OK" = '1' ] && _ok=true
  # 自签证书指纹：nodeId → SHA-256（64 hex）。没有自签节点时整个字段不带
  _extra=''
  if [ -s "$RUN_DIR/selfcerts.list" ]; then
    _extra="\"selfCerts\":{$(awk '{ printf "%s\"%s\":\"%s\"", sep, $1, $2; sep="," }' "$RUN_DIR/selfcerts.list" 2>/dev/null)},"
  fi
  mkdir -p "$RUN_DIR" "$STATE_DIR" 2>/dev/null
  _f="$RUN_DIR/receipt.$$.json"
  _traffic=''
  if [ -s "$RUN_DIR/relay-traffic.txt" ]; then
    _traffic=$(awk '{ printf "%s\"%s\":{\"up\":%s,\"down\":%s}", sep, $1, $2, $3 + 0; sep="," }' "$RUN_DIR/relay-traffic.txt" 2>/dev/null)
  fi
  # 入口机诊断结果：bundle 写好的 JSON 原样带上；没有就用空对象占位
  _probe=''
  if [ -s "$STATE_DIR/relay-probe.json" ]; then
    _probe=$(cat "$STATE_DIR/relay-probe.json" 2>/dev/null)
  fi
  [ -n "$_probe" ] || _probe='{}'
  # 实际生效的内核代号（netcore/xray）：换内核时面板用它判断「机器侧切换完成没有」
  printf '{"hash":"%s","ok":%s,"error":"%s","xray":"%s","hy":"%s","hop":"%s","unbound":"%s","kernel":"%s",%s"nodes":%s,"users":%s,"agentVersion":"%s","traffic":{%s},"probe":%s}\n' \
    "${NP_HASH:-}" "$_ok" "$_err" "${RC_XRAY:-ok}" "${RC_HY:-0/0}" "${RC_HOP:-}" "${BAD_PORTS:-}" \
    "$(kernel_id)" \
    "$_extra" "${NP_NODES:-0}" "${NP_USERS:-0}" "$VERSION" "$_traffic" "$_probe" > "$_f" 2>/dev/null

  if http_post_json "$NP_BASE_URL/api/agent/receipt?token=$AGENT_TOKEN&v=$VERSION" "$_f" "Authorization: Bearer $AGENT_TOKEN" >/dev/null; then
    printf '%s\n%s\n' "$_now" "$_sig" > "$STATE_DIR/.receipt" 2>/dev/null
    # 诊断结果只上报一次：面板收到后会清掉请求标记，下一轮不再重发
    rm -f "$STATE_DIR/relay-probe.json" 2>/dev/null
    if [ "$_ok" = 'true' ]; then
      log "✓ 已回执：配置 ${NP_HASH:-（空）} 已生效"
    else
      log "✗ 已回执：$RC_ERR"
    fi
  else
    log "! 回执上报失败（下一轮再试）"
  fi
  rm -f "$_f"
}

# -------------------------------- 自更新 ------------------------------------
# 面板在配置包的 state.env 里下发 NP_AGENT_VERSION。本机 VERSION 与之不同时，
# 从面板拉一份新脚本 → 语法检查 → 原子替换自身 → exec 重启。
#
# 为什么要做这件事：面板发版后如果 agent 脚本本身也改了，以前只能登每台机器
# 重跑一遍部署命令。有了自更新，升级面板 = 升级全部机器。
#
# 失败计数挂在目标版本上：同一个版本连续失败 3 次就停手，等下一版再试。
# 否则一个坏包会让每台机器每分钟都来拉一次，把面板和日志一起拖垮。

agent_update_mark() {
  printf '%s\n%s\n' "$1" "${2:-0}" > "$STATE_DIR/.agent-update" 2>/dev/null
}

agent_update_fail() {
  # $1 = 目标版本，$2 = 当前已失败次数
  log "✗ agent 自更新到 $1 失败（第 $(( $2 + 1 )) 次）"
  agent_update_mark "$1" "$(( $2 + 1 ))"
}

agent_self_update() {
  CURRENT_ACTION=update
  _want=${NP_AGENT_VERSION:-}
  [ -n "$_want" ] || return 0
  [ "$_want" = "$VERSION" ] && return 0

  _cnt=0
  _last=''
  if [ -f "$STATE_DIR/.agent-update" ]; then
    _last=$(sed -n '1p' "$STATE_DIR/.agent-update" 2>/dev/null)
    _cnt=$(sed -n '2p' "$STATE_DIR/.agent-update" 2>/dev/null)
    case "$_cnt" in '' | *[!0-9]*) _cnt=0 ;; esac
    if [ "$_last" = "$_want" ] && [ "$_cnt" -ge 3 ]; then
      return 0   # 这个版本已经试够次数了，安静等着
    fi
  fi
  [ "$_last" = "$_want" ] || _cnt=0

  log "发现新版本 agent $_want（当前 $VERSION），开始自更新"
  _tmp="$STATE_DIR/agent.sh.new"
  rm -f "$_tmp" 2>/dev/null
  if ! http_get "$NP_BASE_URL/api/agent/script?token=$AGENT_TOKEN&v=$VERSION" "Authorization: Bearer $AGENT_TOKEN" 30 > "$_tmp" 2>/dev/null; then
    agent_update_fail "$_want" "$_cnt"
    return 1
  fi

  # 三道闸：shebang 对、语法过、版本号确实是想要的那个
  if ! head -n 1 "$_tmp" 2>/dev/null | grep -q '^#!'; then
    log "✗ 下载内容不是脚本（可能是错误页），放弃更新"
    agent_update_fail "$_want" "$_cnt"
    rm -f "$_tmp"
    return 1
  fi
  if ! sh -n "$_tmp" 2>/dev/null; then
    log "✗ 新脚本语法检查未通过，保留当前版本"
    agent_update_fail "$_want" "$_cnt"
    rm -f "$_tmp"
    return 1
  fi
  if ! grep -q "^VERSION='$_want'\$" "$_tmp" 2>/dev/null; then
    log "✗ 下载的脚本版本号不是 $_want，放弃更新"
    agent_update_fail "$_want" "$_cnt"
    rm -f "$_tmp"
    return 1
  fi

  chmod 755 "$_tmp" 2>/dev/null
  cp -p "$SELF_PATH" "$SELF_PATH.bak" 2>/dev/null
  if ! mv "$_tmp" "$SELF_PATH" 2>/dev/null; then
    log "✗ 无法写入 $SELF_PATH（权限不足？agent 需要以 root 运行）"
    agent_update_fail "$_want" "$_cnt"
    rm -f "$_tmp"
    return 1
  fi

  rm -f "$STATE_DIR/.agent-update" 2>/dev/null
  log "✓ agent 已更新到 $_want，重启进程"
  log "自更新重启：旧进程退出原因=升级到 $_want（exec 替换进程，不是收到退出信号）"
  # exec 在同一个 PID 上换成新脚本：systemd 看来服务没有中断，
  # 也不会出现「旧进程还在跑、又被拉起一个新进程」的双跑
  exec sh "$SELF_PATH" $RUN_ARGS
}

# --------------------------------- 主循环 -----------------------------------

tick() {
  CURRENT_ACTION=tick
  # 每轮都重新读一次状态，--once 模式下也能拿到上一轮的结果
  if [ -f "$STATE_DIR/state.env" ]; then
    . "$STATE_DIR/state.env" 2>/dev/null
    # 面板下发的备用地址优先于 agent.env 里那份：部署时写的是兜底，
    # 真正要改的时候主地址往往已经断了，只能靠上一轮下发进来的值。
    # 有这一行就以它为准 —— 空值代表面板上清空了，跟着清掉。
    if grep -q '^NP_BACKUP_URL=' "$STATE_DIR/state.env" 2>/dev/null; then
      PANEL_URL_BACKUP=${NP_BACKUP_URL%/}
      NP_BASE_URL=$PANEL_URL
      if [ "$NP_ACTIVE" = 'backup' ] && [ -n "$PANEL_URL_BACKUP" ]; then
        NP_BASE_URL=$PANEL_URL_BACKUP
      fi
    fi
  fi
  [ -f "$STATE_DIR/changed.env" ] && . "$STATE_DIR/changed.env"

  # 回执状态按轮重置，避免上一轮的失败一直挂着
  RC_OK=1
  RC_XRAY=''
  RC_HY=''
  RC_HY_FAIL=''
  RC_HOP=''
  RC_ERR=''
  BAD_PORTS=''
  NP_JUST_RESTARTED=0
  NP_STARTED_HY=''
  SOCK_LIST=''
  LAST_FETCH_OK=0
  NP_LINK_FAIL=0

  if apply_bundle; then
    if [ "${NP_DISABLED:-0}" = '1' ]; then
      log "已停用（节点已停止下发，端口应已关闭）：$(np_next_sleep)s 后再查一次"
    fi
    apply_services changed
    if [ "$RELAY_ONLY" = '1' ]; then
      log "面板在线 · ${NP_SCOPE:-未知} · ${NP_RELAY_RULES:-0} 条转发规则"
    else
      log "面板在线 · ${NP_SCOPE:-未知} · ${NP_NODES:-0} 个节点 / ${NP_USERS:-0} 位可用用户"
    fi
  else
    # 配置没变也要跑：把意外挂掉的 Hysteria2 拉起来
    apply_services same
  fi

  # 中转机每轮都采流量：配置未变化时 apply_bundle 返回 1（#UNCHANGED），
  # 以前只在「配置变化」那一轮采集，结果 iptables 计数器一直在涨、面板永远显示「未使用」
  if [ "$RELAY_ONLY" = '1' ]; then
    collect_relay_traffic
  fi

  # 只有和面板通上话才回执：离线时上报必然失败，没必要每分钟重试一次
  [ "$LAST_FETCH_OK" = '1' ] && send_receipt

  # 中转机没有用户流量可采：collect_stats/report 会只发空数据，直接跳过
  if [ "$RELAY_ONLY" != '1' ]; then
    collect_stats
    report
  fi

  # 自更新放最后：这一轮的配置与流量都已经处理完，重启不会丢数据
  agent_self_update
  CURRENT_ACTION=idle
}

# --------------------------------- 卸载 -------------------------------------
# 面板上的「卸载命令」是面板现场生成的脚本，必须联网才能取到
# （curl …/api/servers/<id>/uninstall?token=…）。面板被删、换域名、token 失效时
# 这条路就断了，机器上会留一个永远在喊「无法连接面板」的孤儿 agent。
#
# 0.1.16 起把同一套清理逻辑做成本地入口：部署脚本会写一份
# $STATE_DIR/uninstall.sh 转发到这里，断网也能一条命令摘干净。
# 清理顺序和面板那份完全一致 —— 先停服务（Restart=always 会把进程再拉回来），
# 再删文件；Xray 只动「确实带 StatsService 的那份配置」，不误删管理员自己的。
np_uninstall() {
  _purge=0
  for _arg in "$@"; do
    case "$_arg" in
      --purge | -p) _purge=1 ;;
      -h | --help)
        echo "用法：sh $STATE_DIR/uninstall.sh [--purge]"
        echo "  默认     停掉并清理 agent、Hysteria2 实例、Xray 配置与自签证书（配置会先备份）"
        echo "  --purge  连 $LOG_DIR 与配置备份一起删掉"
        return 0
        ;;
      --uninstall | __np_uninstall) ;;
      *) echo "! 忽略未知参数：$_arg" ;;
    esac
  done

  if [ "$(id -u 2>/dev/null)" != '0' ]; then
    echo "✗ 请用 root 执行（需要删除 $STATE_DIR、/etc 与注销系统服务）"
    return 1
  fi

  _bak="$XRAY_CONFIG.nodepanel.bak"

  # 中转机：只清转发规则，不碰 Xray / Hysteria2（那两样本来就没装，
  # 同机可能存在管理员自己的服务，误删代价太高）
  if [ "$RELAY_ONLY" = '1' ]; then
    echo "→ 清理中转转发（gost / iptables）"
    for _u in /etc/systemd/system/gost-relay-*.service; do
      [ -f "$_u" ] || continue
      _name=$(basename "$_u")
      systemctl disable --now "$_name" >/dev/null 2>&1 || true
      rm -f "$_u"
      echo "  ✓ 已移除 $_name"
    done
    # Alpine / OpenRC：服务脚本在 /etc/init.d，必须单独清
    for _f in /etc/init.d/gost-relay-*; do
      [ -f "$_f" ] || continue
      _name=$(basename "$_f")
      rc-service "$_name" stop >/dev/null 2>&1 || true
      rc-update del "$_name" default >/dev/null 2>&1 || true
      rm -f "$_f" "/run/$_name.pid"
      echo "  ✓ 已移除 $_name（OpenRC）"
    done
    rm -f /etc/gost/relay-*.env 2>/dev/null
    systemctl daemon-reload >/dev/null 2>&1 || true
    if command -v iptables >/dev/null 2>&1; then
      for _chain in PREROUTING POSTROUTING NP_RELAY_COUNT; do
        iptables -t nat -S "$_chain" 2>/dev/null | grep -F 'np-relay' | sed "s/^-A $_chain //" | while IFS= read -r _r; do
          [ -n "$_r" ] || continue
          iptables -t nat -D "$_chain" $_r 2>/dev/null || true
        done
      done
      # filter 表的 FORWARD 放行（DNAT 之后还要过 FORWARD）
      iptables -S FORWARD 2>/dev/null | grep -F 'np-relay' | sed 's/^-A FORWARD //' | while IFS= read -r _r; do
        [ -n "$_r" ] || continue
        iptables -D FORWARD $_r 2>/dev/null || true
      done
      iptables -t nat -D PREROUTING -j NP_RELAY_COUNT 2>/dev/null || true
      iptables -t nat -X NP_RELAY_COUNT 2>/dev/null || true
      echo "  ✓ 已清理带 np-relay 标签的 NAT / FORWARD 规则"
    fi
  fi

  echo "→ 停止并注销 nodepanel-agent"

  if [ -f /etc/systemd/system/nodepanel-agent.service ]; then
    if command -v systemctl >/dev/null 2>&1; then
      systemctl stop nodepanel-agent >/dev/null 2>&1
      systemctl disable nodepanel-agent >/dev/null 2>&1
    fi
    rm -f /etc/systemd/system/nodepanel-agent.service
    if command -v systemctl >/dev/null 2>&1; then systemctl daemon-reload >/dev/null 2>&1; fi
    echo "  ✓ 已移除 systemd 服务"
  fi

  if [ -f /etc/init.d/nodepanel-agent ]; then
    if command -v rc-service >/dev/null 2>&1; then rc-service nodepanel-agent stop >/dev/null 2>&1; fi
    if command -v rc-update >/dev/null 2>&1; then rc-update del nodepanel-agent default >/dev/null 2>&1; fi
    rm -f /etc/init.d/nodepanel-agent
    echo "  ✓ 已移除 OpenRC 服务"
  fi

  if command -v crontab >/dev/null 2>&1; then
    if crontab -l 2>/dev/null | grep -q 'nodepanel/agent.sh'; then
      crontab -l 2>/dev/null | grep -v 'nodepanel/agent.sh' | crontab - 2>/dev/null
      echo "  ✓ 已移除 crontab 定时任务"
    fi
  fi

  # 兜底：手工 nohup 起来的进程。本脚本是从 /tmp 的副本跑的，不会误杀自己
  if command -v pkill >/dev/null 2>&1; then
    if pkill -f "$STATE_DIR/agent.sh" 2>/dev/null; then
      echo "  ✓ 已结束残留的 agent 进程"
    fi
  fi

  if [ "$RELAY_ONLY" != '1' ]; then
  echo "→ 停止由 agent 托管的 Hysteria2 实例"
  for _pidfile in "$RUN_DIR"/*.pid; do
    [ -f "$_pidfile" ] || continue
    _pid=$(cat "$_pidfile" 2>/dev/null)
    if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null; then
      kill "$_pid" 2>/dev/null
      _i=0
      while [ "$_i" -lt 15 ] && kill -0 "$_pid" 2>/dev/null; do
        sleep 0.2 2>/dev/null || sleep 1
        _i=$((_i + 1))
      done
      kill -9 "$_pid" 2>/dev/null
      echo "  ✓ 已停止 $(basename "$_pidfile" .pid)"
    fi
    rm -f "$_pidfile"
  done

  if ls "$HYSTERIA_DIR"/node-*.yaml >/dev/null 2>&1; then
    rm -f "$HYSTERIA_DIR"/node-*.yaml
    echo "  ✓ 已删除 agent 下发的 Hysteria2 配置（$HYSTERIA_DIR/node-*.yaml）"
  fi

  # pid 文件丢了（手删 / 机器重启）时按命令行兜底，只匹配 agent 自己下发的实例
  if command -v pkill >/dev/null 2>&1; then
    if pkill -f "$HYSTERIA_BIN server -c $HYSTERIA_DIR/node-" 2>/dev/null \
       || pkill -f '/usr/local/bin/streamd server -c /etc/streamd/node-' 2>/dev/null \
       || pkill -f 'hysteria server -c /etc/hysteria/node-' 2>/dev/null; then
      echo "  ✓ 已结束残留的 Hysteria2 实例"
    fi
  fi
fi  # RELAY_ONLY=1 时跳过 Hysteria2 清理

  echo "→ 删除 agent 文件与运行时目录"
  rm -rf "$STATE_DIR" "$RUN_DIR"
  echo "  ✓ 已删除 $STATE_DIR 与 $RUN_DIR"

  if [ -d /etc/nodepanel ]; then
    rm -rf /etc/nodepanel
    echo "  ✓ 已删除自签证书目录 /etc/nodepanel"
  fi

  if [ "$RELAY_ONLY" != '1' ]; then
  echo "→ 停掉 $(kernel_label) 并清理面板生成的配置"
  # 服务名不一定是 xray：伪装名 / xray-core / x-ui 都见过
  _unit=''
  if command -v systemctl >/dev/null 2>&1; then
    for _u in "$XRAY_ALIAS" xray xray-core x-ui; do
      if systemctl list-unit-files 2>/dev/null | grep -q "^$_u\.service"; then
        _unit=$_u
        break
      fi
    done
  fi
  if [ -z "$_unit" ] && [ -f "/etc/init.d/$XRAY_ALIAS" ]; then _unit=$XRAY_ALIAS; fi
  if [ -z "$_unit" ] && [ -f /etc/init.d/xray ]; then _unit=xray; fi

  # 只动「确实是面板写的」那份配置：面板生成的 Xray 配置一定带 StatsService，
  # sing-box 配置（0.2.0 netcore 内核）带 v2ray_api。机器上原有的、管理员自己的
  # 配置一律不碰 —— 卸载命令不该误删别人的服务
  if [ ! -f "$XRAY_CONFIG" ]; then
    echo "  · 没有 $XRAY_CONFIG（这台机器可能还没部署过节点），跳过"
  elif ! grep -q -e 'StatsService' -e 'v2ray_api' "$XRAY_CONFIG" 2>/dev/null; then
    echo "  · $XRAY_CONFIG 不是面板生成的（没有 StatsService / v2ray_api），内核与配置都保留"
  else
    if [ -n "$_unit" ]; then
      if command -v systemctl >/dev/null 2>&1; then
        systemctl stop "$_unit" >/dev/null 2>&1
        systemctl disable "$_unit" >/dev/null 2>&1
      elif command -v rc-service >/dev/null 2>&1; then
        rc-service "$_unit" stop >/dev/null 2>&1
        command -v rc-update >/dev/null 2>&1 && rc-update del "$_unit" default >/dev/null 2>&1
      fi
      echo "  ✓ 已停止并取消开机自启 $_unit"

      # 伪装名单元是面板装的：卸载时连单元文件一起删，否则残留的 disabled 单元
      # 会让换内核部署被卡住（0.2.0 的 sing-box 安装分支检测到已有 Xray 单元直接拒绝）。
      # 官方名（xray / xray-core / x-ui）可能是管理员自己的安装，维持现状不删
      if [ "$XRAY_ALIAS" != 'xray' ]; then
        if command -v systemctl >/dev/null 2>&1 && [ -f "/etc/systemd/system/$XRAY_ALIAS.service" ]; then
          rm -f "/etc/systemd/system/$XRAY_ALIAS.service"
          systemctl daemon-reload >/dev/null 2>&1
          echo "  ✓ 已删除面板注册的单元文件 /etc/systemd/system/$XRAY_ALIAS.service"
        fi
        if [ -f "/etc/init.d/$XRAY_ALIAS" ]; then
          rm -f "/etc/init.d/$XRAY_ALIAS"
          echo "  ✓ 已删除面板注册的服务脚本 /etc/init.d/$XRAY_ALIAS"
        fi
      fi
    fi

    if cp -f "$XRAY_CONFIG" "$_bak" 2>/dev/null; then
      echo "  ✓ 已备份 Xray 配置到 $_bak"
    fi
    rm -f "$XRAY_CONFIG"
    echo "  ✓ 已移除面板生成的 $XRAY_CONFIG"

    # 没有服务单元时（手工 nohup 起的），按进程名收尾 —— 否则端口会一直被占着
    if [ -z "$_unit" ] && command -v pkill >/dev/null 2>&1; then
      if pkill -x "$XRAY_ALIAS" 2>/dev/null || pkill -x xray 2>/dev/null; then
        echo "  ✓ 已结束手工启动的 Xray 进程"
      fi
    fi
  fi
fi  # RELAY_ONLY=1 时跳过 Xray 清理

  if [ "$_purge" = '1' ]; then
    echo "→ 深度清理（--purge）"
    rm -rf "$LOG_DIR"
    echo "  ✓ 已删除日志目录 $LOG_DIR"
    rm -f "$_bak"
    echo "  ✓ 已删除配置备份 $_bak"
  else
    echo ""
    echo "· 保留 $LOG_DIR（要一起清掉就加 --purge 重跑）"
    echo "· 保留 $_bak（面板覆盖前的配置备份，不需要可手动删）"
  fi

  if [ -x "/usr/local/bin/$XRAY_ALIAS" ] || [ -x /usr/local/bin/xray ]; then
    echo "· 保留 Xray 二进制与 geo 数据（可能是你自己装的；"
    echo "  确认是面板装的那份，可执行：rm -rf /usr/local/bin/$XRAY_ALIAS /usr/local/share/$XRAY_ALIAS）"
  fi

  # np-statsq 是面板附装的统计客户端（本质是一份 Xray 二进制），--purge 连它一起删；
  # 非 purge 保留并说明 —— 它不是节点内核，机器上有它不代表装了 Xray
  if [ -n "${STATS_BIN:-}" ] && [ -x "$STATS_BIN" ]; then
    if [ "$_purge" = '1' ]; then
      rm -f "$STATS_BIN"
      echo "  ✓ 已删除统计客户端 $STATS_BIN"
    else
      echo "· 保留统计客户端 $STATS_BIN（--purge 连它一起删）"
    fi
  fi

  echo ""
  if [ "$RELAY_ONLY" = '1' ]; then
    echo "✓ 卸载完成：中转机 agent 已注销，转发规则已清理"
  else
    echo "✓ 卸载完成：agent 已注销，节点端口不再监听"
  fi
  echo "  面板里的服务器 / 节点记录还在，重新执行部署命令即可恢复接入。"
  return 0
}

# 卸载模式在函数都定义好之后才执行：它会删掉 $STATE_DIR，
# 所以必须等这个脚本自己全部读完（--uninstall 已经把自己拷到 /tmp 了）
if [ "$NP_MODE" = 'uninstall' ]; then
  np_uninstall "$@"
  _np_rc=$?
  # 从 /tmp 副本跑的话顺手把自己删掉：真正要删的东西已经在 np_uninstall 里处理完了
  case "$SELF_PATH" in /tmp/.nodepanel-uninstall.*) rm -f "$SELF_PATH" 2>/dev/null ;; esac
  exit "$_np_rc"
fi

log "Node Panel Agent $VERSION 启动"
if [ -n "$PANEL_URL_BACKUP" ]; then
  log "面板：$PANEL_URL · 备用 $PANEL_URL_BACKUP（连续 $FAILOVER_AFTER 次取不到配置就切换）"
else
  log "面板：$PANEL_URL · 未配置备用地址"
fi

# 同一台机器上不该有两个 agent 同时在跑：两边用同一个 token 抢同一份配置，
# 一个刚启动服务、另一个因为 hash 不同又 reload，端口会反复断开。
# 而日志里只看到「✗ Xray 未运行 → ✓ 已启动 → ! 端口未在监听」的循环，
# 极难联想到双开，所以这里主动点破。只报警不自愈 —— 杀错进程的代价太大。
np_report_duplicate_agents() {
  [ -d /proc ] || return 0
  command -v pgrep >/dev/null 2>&1 || return 0
  _others=''
  for _p in $(pgrep -f '(agent|logsync)\.sh' 2>/dev/null); do
    [ "$_p" = "$$" ] && continue
    _c=$(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null) || continue
    case "$_c" in
      *'/opt/nodepanel/agent.sh'* | *'/opt/logsync/logsync.sh'* | *'/opt/logsync/agent.sh'*)
        _others="${_others}${_others:+ }$_p"
        ;;
    esac
  done
  [ -n "$_others" ] || return 0
  log "! 同一台机器上还有另一个 agent 在跑（pid $_others）"
  log "  两个 agent 抢同一份配置：一个启动、另一个重载，端口会反复断开"
  log "  停掉旧的：systemctl disable --now nodepanel-agent（没有该单元就用 rc-update del nodepanel-agent）"
  log "  或者重跑一次面板上的部署命令，0.1.54 起会自动停用旧单元"
}
np_report_duplicate_agents

if [ "$RELAY_ONLY" = '1' ]; then
  log "角色：中转机（只同步端口转发规则，不管理 Xray / Hysteria2）"
  log "转发：gost / iptables · 轮询 ${INTERVAL}s"
else
  log "HTTP：${HTTP:-未找到 curl/wget}"
  log "Xray：$XRAY_CONFIG · Hysteria2：$HYSTERIA_DIR"
  # 重载命令是「配置没生效」类问题的第一嫌疑，启动时先把它亮出来。
  # 中转机不做 Xray 重载，这段检测也一并跳过（否则日志会误导成「中转机也在管 Xray」）
  _detect_cmd=$(detect_reload_cmd)
  if [ -n "${RELOAD_CMD:-}" ]; then
    _reload_show=$RELOAD_CMD
  elif [ -n "$_detect_cmd" ]; then
    _reload_show=$_detect_cmd
  elif command -v systemctl >/dev/null 2>&1 || command -v rc-service >/dev/null 2>&1; then
    # 有服务管理器却没匹配到 xray 单元：这台机器的服务名可能不叫 xray / xray-core / x-ui
    _reload_show='未找到 xray 服务单元（配置写入后需手动重启）'
  else
    _reload_show='无服务管理器（配置写入后需手动重启）'
  fi
  log "重载：$_reload_show · 轮询 ${INTERVAL}s"
fi

if [ "${1:-}" = '--once' ]; then
  tick
  # cron 模式每轮都是新进程，主备切换状态必须在这里落盘，否则永远数不到阈值
  np_advance_link "$NP_LINK_FAIL"
  # --once 不 sleep，切换标记不会被 np_next_sleep 消费，留在这里只会让下一次
  # 常驻启动时白等一轮 —— 直接清掉
  rm -f "$STATE_DIR/.just-switched" 2>/dev/null
  exit 0
fi

CURRENT_ACTION=idle

# 退出原因：信号名 + 父进程 + init + 当前动作
# systemd/OpenRC stop、容器销毁会发 TERM；Ctrl-C 是 INT；SIGKILL/OOM 无法捕获
agent_exit_reason() {
  _sig="$1"
  _ppid="${PPID:-?}"
  _pcomm=$(cat "/proc/$_ppid/comm" 2>/dev/null || ps -o comm= -p "$_ppid" 2>/dev/null || echo '?')
  _init=$(cat /proc/1/comm 2>/dev/null || echo '?')
  log "收到退出信号 $_sig，agent 停止：来源 pid=$_ppid comm=$_pcomm；init=$_init；当前动作=${CURRENT_ACTION:-idle}"
  log "  · systemd/OpenRC stop、容器销毁或手动 Ctrl-C 属预期；当前动作=update 表示自更新重启；SIGKILL/OOM 不会留下这条日志"
  exit 0
}
trap 'agent_exit_reason TERM' TERM
trap 'agent_exit_reason INT' INT
while :; do
  tick
  # 网络层失败才计次：401 / #ERROR 说明链路是通的，切备用地址照样不通，
  # 反而会把「面板记录被删」误当成网络故障。
  np_advance_link "${NP_LINK_FAIL:-0}"
  # 等待时长统一由 np_next_sleep 决定：成功 = INTERVAL，
  # 连续失败 = 指数退避（60→120→240…封顶 BACKOFF_MAX），面板不认这台机器
  # （401 宽限期之后）走 ORPHAN_INTERVAL 的低频。
  sleep "$(np_next_sleep)"
done
