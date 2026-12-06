#!/bin/sh
# =====================================================================
#  容器通用版（POSIX sh，不需要 root / systemd / bash）
#  适用：Pterodactyl 面板（KataBump、Altare 等 Node/Python 模板）、
#        Docker 镜像平台（Render/Koyeb/Railway/Altare Docker App 等）、
#        只能填启动命令的平台。
#
#  三种入口，二选一：
#    1) 平台能改启动命令：   sh app.sh
#    2) 只能跑 node：         node index.js   （index.js 会拉起 app.sh）
#    3) 只能跑 python：       python3 main.py （main.py 会拉起 app.sh）
#    4) Docker：             用附带的 Dockerfile 构建
#
#  协议（自动判断，也可用环境变量强制）：
#    - Pterodactyl 分到的端口（SERVER_PORT）：VLESS Reality(TCP) + Hysteria2(UDP) 同端口
#    - PaaS 给的 HTTP 端口（PORT）：VLESS/VMess WS，平台自己的 HTTPS 域名在前面
#    - Argo 隧道（cloudflared）：不依赖端口，任何容器都能用
#
#  常用环境变量（都可不填）：
#    SEED                 随便一串字符；UUID/密钥/路径/密码全从它算出，链接永久不变（推荐）
#    UUID                 固定 UUID（单独指定时优先于 SEED）
#    PORT_MODE            auto | reality | http | off       （默认 auto）
#    PUBLIC_PORT          对外端口（默认取 SERVER_PORT，再取 PORT）
#    HOST                 链接里用的地址（默认自动查公网 IP / 平台域名）
#    REALITY_SNI          Reality 伪装站（默认 www.yahoo.com）
#    REALITY_PRIVATE_KEY  固定 Reality 私钥；REALITY_SID 固定 shortId
#    HY2                  auto | y | n  （auto=Reality 模式下开启）
#    HY2_PASS             固定 hy2 密码；HY2_UP / HY2_DOWN 写进链接的带宽(Mbps)
#    ARGO                 y | n   （默认 y）
#    ARGO_DOMAIN + ARGO_AUTH   固定隧道域名 + token；不填就用临时隧道 trycloudflare
#    ARGO_PROTO           http2 | quic | auto （默认 http2，很多容器封 UDP）
#    CFIP / CFPORT        Argo/WS 节点的优选地址和端口（默认用域名本身 / 443）
#    WSPATH               WS 路径前缀（默认随机，存进状态文件）
#    NAME                 节点名前缀
#    XRAY_VER             26.7.28（默认）| 26.9.9 | latest
#    CF_VER / HY_VER      固定 cloudflared / hysteria 版本（默认 latest，例：CF_VER=2025.8.0 HY_VER=2.6.2）
#    GH_PROXY             GitHub 下载失败时用的加速前缀
#    KEEPALIVE_URL        保活地址；KEEPALIVE=n 关闭（PaaS 模式默认自 ping）
#    DATA_DIR             状态和二进制目录（默认 ./.cache/.s）
#    MEM                  每个进程的 Go 内存软上限（默认 64MiB，小内存机器用）
#    LOG                  1 = 打开日志（默认关，控制台更干净）
# =====================================================================
set -u
umask 077

# ---------------- 基础 ----------------
BASE=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || BASE=$(pwd)
# 面板不能加环境变量时：在同目录放一个 config.env，写 KEY=VALUE（环境变量优先）
for f in "$BASE/config.env" "$(pwd)/config.env"; do
    [ -f "$f" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(printf '%s' "$line" | tr -d '\r')
        case $line in ''|\#*) continue ;; esac
        k=${line%%=*}; v=${line#*=}
        k=$(printf '%s' "$k" | tr -d ' \t'); k=${k#export}
        v=$(printf '%s' "$v" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        case $v in \"*\") v=${v#\"}; v=${v%\"} ;; \'*\') v=${v#\'}; v=${v%\'} ;; esac
        case $k in *[!A-Za-z0-9_]*|'') continue ;; esac
        eval "[ -n \"\${$k:-}\" ]" || export "$k=$v"
    done < "$f"
    break
done
ENV_UUID=${UUID:-}
# ARGO_AUTH 粘贴了整条 "cloudflared service install eyJ..." 命令也能用：只取 token
if [ -n "${ARGO_AUTH:-}" ]; then
    t=$(printf '%s' "$ARGO_AUTH" | grep -oE 'eyJ[A-Za-z0-9_=-]{20,}' | head -n1)
    [ -n "$t" ] && ARGO_AUTH=$t
fi
[ -n "${ARGO_AUTH:-}" ] && [ -z "${ARGO_DOMAIN:-}" ] && printf "%s\n" "!!! 设置了 ARGO_AUTH 但没设 ARGO_DOMAIN，先按临时隧道跑"
D=${DATA_DIR:-$BASE/.cache/.s}
mkdir -p "$D" "$D/www" || { echo "无法创建目录 $D"; exit 1; }
LOGF=/dev/null; [ "${LOG:-0}" = 1 ] && LOGF="$D/run.log"
export GOMEMLIMIT="${MEM:-64MiB}" GOGC="${GOGC:-50}"

X="$D/web"      # xray
C="$D/bot"      # cloudflared
H="$D/sys"      # hysteria
STATE="$D/state"
SUB="$D/sub.txt"

say() { printf '%s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
rand_hex() {   # $1 = 字节数
    if [ -r /dev/urandom ] && have od; then
        od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'
    elif have python3; then python3 -c "import os;print(os.urandom($1).hex())"
    elif have node; then node -e "console.log(require('crypto').randomBytes($1).toString('hex'))"
    else date +%s%N | md5sum 2>/dev/null | cut -c1-$(($1*2)); fi
}
b64() { if have base64; then base64 | tr -d '\n'; elif have python3; then python3 -c "import sys,base64;print(base64.b64encode(sys.stdin.buffer.read()).decode(),end='')"; else node -e "let b=[];process.stdin.on('data',d=>b.push(d)).on('end',()=>process.stdout.write(Buffer.concat(b).toString('base64')))"; fi; }
urlenc() { printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/\//%2F/g' -e 's/?/%3F/g' -e 's/=/%3D/g' -e 's/ /%20/g' -e 's/#/%23/g' -e 's/&/%26/g' -e 's/+/%2B/g'; }

# 下载：curl → wget → python3 → node（很多 node/python 镜像没有 curl）
# GitHub 连不上时用 GH_PROXY=加速前缀 再试一次
dl() { dl1 "$1" "$2" && return 0; [ -n "${GH_PROXY:-}" ] && { say "直连失败，走 GH_PROXY 重试"; dl1 "${GH_PROXY%/}/$1" "$2"; }; }
dl1() {   # $1=url $2=输出文件
    rm -f "$2.part"
    if have curl; then curl -fsSL --retry 2 -m 300 -o "$2.part" "$1"
    elif have wget; then wget -q -T 300 -O "$2.part" "$1"
    elif have python3; then python3 - "$1" "$2.part" <<'PY'
import sys,urllib.request
r=urllib.request.urlopen(urllib.request.Request(sys.argv[1],headers={"User-Agent":"curl/8"}),timeout=300)
open(sys.argv[2],"wb").write(r.read())
PY
    elif have node; then node - "$1" "$2.part" <<'JS'
const https=require('https'),fs=require('fs');
function g(u,n){https.get(u,{headers:{'User-Agent':'curl/8'}},r=>{
 if(r.statusCode>=300&&r.statusCode<400&&r.headers.location&&n<8){r.resume();return g(new URL(r.headers.location,u).href,n+1)}
 if(r.statusCode!==200){console.error('HTTP '+r.statusCode);process.exit(1)}
 r.pipe(fs.createWriteStream(process.argv[3])).on('finish',()=>process.exit(0))}).on('error',e=>{console.error(e.message);process.exit(1)})}
g(process.argv[2],0);
JS
    else say "没有 curl/wget/python3/node，无法下载"; return 1; fi || { rm -f "$2.part"; return 1; }
    [ -s "$2.part" ] && mv -f "$2.part" "$2"
}
# 取网页文本（查公网 IP 用）
fetch() {
    if have curl; then curl -fsS -m 8 "$1"
    elif have wget; then wget -qO- -T 8 "$1"
    elif have python3; then python3 -c "import urllib.request,sys;print(urllib.request.urlopen(sys.argv[1],timeout=8).read().decode().strip())" "$1"
    elif have node; then node -e "require('https').get(process.argv[1],r=>{let s='';r.on('data',d=>s+=d).on('end',()=>console.log(s.trim()))}).on('error',()=>process.exit(1))" "$1"
    else return 1; fi 2>/dev/null
}
# 从 zip 里取出一个文件：unzip → busybox → python3 → node（纯 JS 解压）
unzip_one() {   # $1=zip $2=文件名 $3=输出
    t="$D/.uz"; rm -rf "$t"; mkdir -p "$t"
    if have unzip && unzip -o -q "$1" "$2" -d "$t" 2>/dev/null; then :
    elif have busybox && busybox unzip -o -q "$1" "$2" -d "$t" 2>/dev/null; then :
    elif have python3 && python3 -c "import zipfile,sys;zipfile.ZipFile(sys.argv[1]).extract(sys.argv[2],sys.argv[3])" "$1" "$2" "$t" 2>/dev/null; then :
    elif have node && node - "$1" "$2" "$t/$2" <<'JS'
const fs=require('fs'),zlib=require('zlib');const [z,name,out]=process.argv.slice(2);const b=fs.readFileSync(z);
let e=b.length-22;while(e>=0&&b.readUInt32LE(e)!==0x06054b50)e--;if(e<0)process.exit(1);
let p=b.readUInt32LE(e+16),n=b.readUInt16LE(e+10);
for(let i=0;i<n;i++){const m=b.readUInt16LE(p+10),cs=b.readUInt32LE(p+20),nl=b.readUInt16LE(p+28),xl=b.readUInt16LE(p+30),cl=b.readUInt16LE(p+32),lo=b.readUInt32LE(p+42);
 const f=b.toString('utf8',p+46,p+46+nl);
 if(f===name){const s=lo+30+b.readUInt16LE(lo+26)+b.readUInt16LE(lo+28);const d=b.subarray(s,s+cs);
  fs.writeFileSync(out,m===0?d:zlib.inflateRawSync(d));process.exit(0)}
 p+=46+nl+xl+cl}
process.exit(1);
JS
    then :
    else rm -rf "$t"; return 1; fi
    mv -f "$t/$2" "$3" && rm -rf "$t"
}

# ---------------- 架构 / 下载二进制 ----------------
case $(uname -m) in
    x86_64|amd64) AX=64; AC=amd64 ;;
    aarch64|arm64) AX=arm64-v8a; AC=arm64 ;;
    *) say "不支持的架构：$(uname -m)"; exit 1 ;;
esac

XRAY_VER=${XRAY_VER:-26.7.28}
case $XRAY_VER in 26.7.28|26.9.9|latest) ;; *) say "!!! XRAY_VER=$XRAY_VER 不认识，改用 26.7.28"; XRAY_VER=26.7.28 ;; esac

get_xray() {
    if [ -x "$X" ] && [ "$(cat "$D/xv" 2>/dev/null)" = "$XRAY_VER" ]; then return 0; fi
    say "下载核心 ($XRAY_VER, $AX)..."
    if [ "$XRAY_VER" = latest ]; then u="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-$AX.zip"
    else u="https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VER/Xray-linux-$AX.zip"; fi
    dl "$u" "$D/x.zip" && unzip_one "$D/x.zip" xray "$X" || { say "核心下载/解压失败"; return 1; }
    rm -f "$D/x.zip"; chmod 755 "$X"; printf '%s' "$XRAY_VER" > "$D/xv"
}
get_bin() {   # $1=目标 $2=url $3=说明
    [ -x "$1" ] && return 0
    say "下载 $3..."
    dl "$2" "$1" && chmod 755 "$1" || { say "$3 下载失败"; return 1; }
}

# ---------------- 状态（固定参数，重启后链接不变）----------------
st_get() { [ -f "$STATE" ] && sed -n "s/^$1=//p" "$STATE" | head -n1; }
st_set() { { [ -f "$STATE" ] && grep -v "^$1=" "$STATE"; printf '%s=%s\n' "$1" "$2"; } > "$STATE.n"; mv -f "$STATE.n" "$STATE"; }
pick() {   # $1=变量名：环境变量 > 状态文件 > $2 生成命令
    eval "v=\${$1:-}"
    [ -n "$v" ] || v=$(st_get "$1")
    [ -n "$v" ] || v=$(eval "$2")
    st_set "$1" "$v"; eval "$1=\$v"
}

# ---------------- 模式判断 ----------------
PUBLIC_PORT=${PUBLIC_PORT:-${SERVER_PORT:-${PORT:-}}}
PORT_MODE=${PORT_MODE:-auto}
if [ "$PORT_MODE" = auto ]; then
    if [ -z "$PUBLIC_PORT" ]; then PORT_MODE=off
    elif [ -n "${SERVER_PORT:-}" ] || [ -n "${P_SERVER_UUID:-}" ] || [ -n "${P_SERVER_LOCATION:-}" ]; then PORT_MODE=reality
    else PORT_MODE=http; fi
fi
[ "$PORT_MODE" != off ] && [ -z "$PUBLIC_PORT" ] && { say "PORT_MODE=$PORT_MODE 但没有端口，改为 off"; PORT_MODE=off; }
HY2=${HY2:-auto}; [ "$HY2" = auto ] && { [ "$PORT_MODE" = reality ] && HY2=y || HY2=n; }
[ "$PORT_MODE" != reality ] && HY2=n
ARGO=${ARGO:-y}
[ "$PORT_MODE" = off ] && [ "$ARGO" != y ] && { say "没有端口又关了 Argo，没东西可跑"; exit 1; }

# ---------------- 准备 ----------------
get_xray || exit 1
CF_VER=${CF_VER:-latest}; HY_VER=${HY_VER:-latest}
if [ "$CF_VER" = latest ]; then CFU="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$AC"
else CFU="https://github.com/cloudflare/cloudflared/releases/download/$CF_VER/cloudflared-linux-$AC"; fi
if [ "$HY_VER" = latest ]; then HYU="https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-$AC"
else HYU="https://github.com/apernet/hysteria/releases/download/app/v${HY_VER#v}/hysteria-linux-$AC"; fi
[ "$ARGO" = y ] && { get_bin "$C" "$CFU" "隧道组件" || ARGO=n; }
[ "$HY2" = y ] && { get_bin "$H" "$HYU" "hy2 组件" || HY2=n; }

gen_uuid() { if [ -r /proc/sys/kernel/random/uuid ]; then cat /proc/sys/kernel/random/uuid; else "$X" uuid; fi; }
# SEED：随便写一个只有你知道的字符串，所有参数都从它算出来，换机器/重置文件链接也不变
sha() {   # $1=文本 -> 64 位十六进制
    if have sha256sum; then printf '%s' "$1" | sha256sum | cut -c1-64
    elif have python3; then python3 -c "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "$1"
    else node -e "console.log(require('crypto').createHash('sha256').update(process.argv[1]).digest('hex'))" "$1"; fi
}
if [ -n "${SEED:-}" ]; then
    h=$(sha "u:$SEED"); : "${UUID:=$(echo "$h" | sed -E 's/^(.{8})(.{4}).(.{3}).(.{3})(.{12}).*/\1-\2-4\3-8\4-\5/')}"
    : "${WSPATH:=$(sha "w:$SEED" | cut -c1-8)}"
    : "${REALITY_SID:=$(sha "s:$SEED" | cut -c1-8)}"
    : "${HY2_PASS:=$(sha "h:$SEED" | cut -c1-24)}"
    : "${SUBPATH:=$(sha "p:$SEED" | cut -c1-16)}"
    if [ -z "${REALITY_PRIVATE_KEY:-}" ]; then
        k=$(sha "k:$SEED")
        if have python3; then REALITY_PRIVATE_KEY=$(python3 -c "import base64,sys;print(base64.urlsafe_b64encode(bytes.fromhex(sys.argv[1])).decode().rstrip('='))" "$k")
        else REALITY_PRIVATE_KEY=$(node -e "console.log(Buffer.from(process.argv[1],'hex').toString('base64url'))" "$k"); fi
    fi
    rm -f "$STATE"
fi
pick UUID gen_uuid
pick WSPATH "rand_hex 4"
pick REALITY_SNI "echo www.yahoo.com"
pick REALITY_SID "rand_hex 4"
pick REALITY_PRIVATE_KEY "\"$X\" x25519 | sed -n 's/^[Pp]rivate[^:]*:[[:space:]]*//p' | head -n1"
PBK=$("$X" x25519 -i "$REALITY_PRIVATE_KEY" | grep -iE '^(public|password)' | head -n1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '[:space:]')
[ "$HY2" = y ] && pick HY2_PASS "rand_hex 12"
pick SUBPATH "rand_hex 8"
NAME=${NAME:-$(st_get NAME)}; [ -n "$NAME" ] || NAME=ct; st_set NAME "$NAME"

# 对外地址
detect_host() {
    for v in "${HOST:-}" "${RENDER_EXTERNAL_HOSTNAME:-}" "${KOYEB_PUBLIC_DOMAIN:-}" "${RAILWAY_PUBLIC_DOMAIN:-}"; do [ -n "$v" ] && { echo "$v"; return; }; done
    [ -n "${FLY_APP_NAME:-}" ] && { echo "$FLY_APP_NAME.fly.dev"; return; }
    ip=$(fetch https://api.ipify.org || fetch https://ipv4.icanhazip.com || fetch https://ifconfig.me/ip)
    [ -n "$ip" ] && { echo "$ip"; return; }
    ip=$(fetch https://api6.ipify.org); [ -n "$ip" ] && echo "[$ip]"
}
HOSTADDR=$(detect_host | sed -e 's#^[a-zA-Z]*://##' -e 's#/.*$##' -e 's/[[:space:]]//g')
case $HOSTADDR in \[*) ;; *:*) HOSTADDR=${HOSTADDR%%:*} ;; esac   # 去掉误填的端口（IPv6 方括号除外）
[ -n "$HOSTADDR" ] || say "!!! 查不到对外地址，链接里的地址是空的，请设置 HOST=你的域名或IP"
if [ "$PORT_MODE" = http ] && [ -z "${HOST:-}" ] && printf '%s' "$HOSTADDR" | grep -qE '^[0-9.]+$|^\['; then
    say "!!! HTTP 模式要用平台给的 HTTPS 域名，请设置 HOST=你的应用域名（现在只查到 IP：$HOSTADDR）"
fi

# ---------------- 内部端口 ----------------
P_FAKE=${P_FAKE:-27180}; P_VL=${P_VL:-27181}; P_VM=${P_VM:-27182}; P_FRONT=${P_FRONT:-27183}
FRONT=""
[ "$PORT_MODE" = http ] && FRONT=$PUBLIC_PORT
[ -z "$FRONT" ] && [ "$ARGO" = y ] && FRONT=$P_FRONT
FRONT_LISTEN=127.0.0.1; [ "$PORT_MODE" = http ] && FRONT_LISTEN=0.0.0.0

# ---------------- 伪装网页（平台健康检查/探测时有正常页面）----------------
cat > "$D/www/index.html" <<'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>Status</title></head>
<body style="font-family:sans-serif;margin:3em"><h2>Service is running</h2><p>All systems operational.</p></body></html>
HTML
start_fake() {
    if have busybox && busybox --list 2>/dev/null | grep -qx httpd; then busybox httpd -f -p "127.0.0.1:$P_FAKE" -h "$D/www"
    elif have python3; then cd "$D/www" && python3 -m http.server "$P_FAKE" --bind 127.0.0.1
    elif have node; then node -e "const fs=require('fs'),path=require('path'),R=process.argv[1];require('http').createServer((q,r)=>{let f=path.join(R,path.basename(decodeURIComponent(q.url.split('?')[0]))||'index.html');if(!fs.existsSync(f)||fs.statSync(f).isDirectory())f=path.join(R,'index.html');r.writeHead(200,{'Content-Type':f.endsWith('.html')?'text/html':'text/plain'});r.end(fs.readFileSync(f))}).listen($P_FAKE,'127.0.0.1')" "$D/www"
    else sleep 2147483647; fi
}

# ---------------- xray 配置（从 stdin 读，不落盘）----------------
xray_conf() {
    LVL=none; [ "${LOG:-0}" = 1 ] && LVL=warning
    IB=""
    if [ "$PORT_MODE" = reality ]; then
        IB="$IB{\"port\":$PUBLIC_PORT,\"listen\":\"0.0.0.0\",\"protocol\":\"vless\",
 \"settings\":{\"clients\":[{\"id\":\"$UUID\",\"flow\":\"xtls-rprx-vision\"}],\"decryption\":\"none\"},
 \"streamSettings\":{\"network\":\"tcp\",\"security\":\"reality\",\"realitySettings\":{\"dest\":\"$REALITY_SNI:443\",
  \"serverNames\":[\"$REALITY_SNI\"],\"privateKey\":\"$REALITY_PRIVATE_KEY\",\"shortIds\":[\"$REALITY_SID\"]}},
 \"sniffing\":{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\"]}},"
    fi
    if [ -n "$FRONT" ]; then
        IB="$IB{\"port\":$FRONT,\"listen\":\"$FRONT_LISTEN\",\"protocol\":\"vless\",
 \"settings\":{\"clients\":[{\"id\":\"$UUID\"}],\"decryption\":\"none\",\"fallbacks\":[
  {\"path\":\"/vl$WSPATH\",\"dest\":$P_VL},{\"path\":\"/vm$WSPATH\",\"dest\":$P_VM},{\"dest\":$P_FAKE}]},
 \"streamSettings\":{\"network\":\"tcp\"}},
{\"port\":$P_VL,\"listen\":\"127.0.0.1\",\"protocol\":\"vless\",\"settings\":{\"clients\":[{\"id\":\"$UUID\"}],\"decryption\":\"none\"},
 \"streamSettings\":{\"network\":\"ws\",\"wsSettings\":{\"path\":\"/vl$WSPATH\"}},\"sniffing\":{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\"]}},
{\"port\":$P_VM,\"listen\":\"127.0.0.1\",\"protocol\":\"vmess\",\"settings\":{\"clients\":[{\"id\":\"$UUID\",\"alterId\":0}]},
 \"streamSettings\":{\"network\":\"ws\",\"wsSettings\":{\"path\":\"/vm$WSPATH\"}},\"sniffing\":{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\"]}},"
    fi
    IB=${IB%,}
    cat <<JSON
{"log":{"loglevel":"$LVL"},
 "dns":{"servers":["https+local://1.1.1.1/dns-query","8.8.8.8"]},
 "inbounds":[$IB],
 "outbounds":[{"protocol":"freedom","tag":"direct","settings":{"domainStrategy":"UseIPv4v6"}},{"protocol":"blackhole","tag":"block"}],
 "routing":{"rules":[{"type":"field","ip":["127.0.0.0/8","10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","169.254.0.0/16","100.64.0.0/10","::1/128","fc00::/7","fe80::/10"],"outboundTag":"block"}]}}
JSON
}

# ---------------- hy2 ----------------
hy2_prep() {
    [ -s "$D/hy.crt" ] && [ -s "$D/hy.key" ] && return 0
    t="$D/.c"; rm -rf "$t"; mkdir -p "$t"
    if have openssl; then
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=www.bing.com" \
            -keyout "$t/k.pem" -out "$t/c.pem" >/dev/null 2>&1
    else
        (cd "$t" && "$X" tls cert --domain=www.bing.com --file="$t/out" >/dev/null 2>&1)
    fi
    for f in "$t"/*; do
        grep -q 'BEGIN CERTIFICATE' "$f" 2>/dev/null && cp "$f" "$D/hy.crt"
        grep -q 'PRIVATE KEY' "$f" 2>/dev/null && cp "$f" "$D/hy.key"
    done
    rm -rf "$t"
    [ -s "$D/hy.crt" ] && [ -s "$D/hy.key" ] || { say "hy2 证书生成失败，跳过 hy2"; return 1; }
    cat > "$D/hy.yaml" <<Y
listen: :$PUBLIC_PORT
tls:
  cert: $D/hy.crt
  key: $D/hy.key
auth:
  type: password
  password: "$HY2_PASS"
quic:
  maxIdleTimeout: 60s
ignoreClientBandwidth: false
masquerade:
  type: proxy
  proxy:
    url: https://www.bing.com
    rewriteHost: true
Y
}

# ---------------- 守护：进程退出就重启 ----------------
loop() {   # $1=名字，其余=命令
    n=$1; shift
    while :; do "$@" >>"$LOGF" 2>&1; sleep 5; done
}
PIDS=""
trap 'trap - INT TERM; kill 0 2>/dev/null; exit 0' INT TERM

# ---------------- 启动 ----------------
if [ -n "$FRONT" ]; then (loop fake start_fake) & PIDS="$PIDS $!"; fi
(while :; do xray_conf | "$X" run -c stdin: >>"$LOGF" 2>&1; sleep 5; done) & PIDS="$PIDS $!"

if [ "$HY2" = y ] && [ -z "${HY2_SKIP:-}" ]; then
    rm -f "$D/hy.yaml"; hy2_prep && { (export HYSTERIA_DISABLE_UPDATE_CHECK=1; loop hy "$H" server -c "$D/hy.yaml") & PIDS="$PIDS $!"; } || HY2=n
fi

ALOG="$D/a.log"
if [ "$ARGO" = y ]; then
    : > "$ALOG"
    AP=${ARGO_PROTO:-http2}
    if [ -n "${ARGO_AUTH:-}" ] && [ -n "${ARGO_DOMAIN:-}" ]; then
        say "固定隧道：请在 CF Zero Trust 里把 $ARGO_DOMAIN 指向 http://localhost:$FRONT"
        # token 走环境变量，不出现在进程参数里
        (export TUNNEL_TOKEN="$ARGO_AUTH"; loop argo "$C" tunnel --no-autoupdate --edge-ip-version auto --protocol "$AP" run) & PIDS="$PIDS $!"
    else
        (while :; do "$C" tunnel --no-autoupdate --edge-ip-version auto --protocol "$AP" --url "http://127.0.0.1:$FRONT" >>"$ALOG" 2>&1; sleep 5; done) & PIDS="$PIDS $!"
    fi
fi

# ---------------- 生成链接 ----------------
argo_domain() {
    if [ -n "${ARGO_AUTH:-}" ] && [ -n "${ARGO_DOMAIN:-}" ]; then echo "$ARGO_DOMAIN"
    else grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' "$ALOG" 2>/dev/null | tail -n1 | sed 's#https://##'; fi
}
ws_links() {   # $1=域名(SNI/Host) $2=连接地址 $3=端口 $4=名字后缀
    pv=$(urlenc "/vl$WSPATH?ed=2560"); pm="/vm$WSPATH?ed=2560"
    printf 'vless://%s@%s:%s?encryption=none&security=tls&sni=%s&host=%s&fp=chrome&type=ws&path=%s#%s\n' \
        "$UUID" "$2" "$3" "$1" "$1" "$pv" "$NAME-$4-vless"
    vm=$(printf '{"v":"2","ps":"%s","add":"%s","port":"%s","id":"%s","aid":"0","scy":"auto","net":"ws","type":"none","host":"%s","path":"%s","tls":"tls","sni":"%s","fp":"chrome"}' \
        "$NAME-$4-vmess" "$2" "$3" "$UUID" "$1" "$pm" "$1" | b64)
    printf 'vmess://%s\n' "$vm"
}
# ---------------- Clash / mihomo 配置 ----------------
yq() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }   # YAML 双引号转义
cy_add() { yq "$1" >> "$D/cy.names"; echo >> "$D/cy.names"; }
cy_ws() {   # $1=域名 $2=连接地址 $3=端口 $4=后缀
    for t in vless vmess; do
        if [ "$t" = vless ]; then pp="/vl$WSPATH"; else pp="/vm$WSPATH"; fi
        printf '  - name: "%s"\n    type: %s\n    server: "%s"\n    port: %s\n    uuid: "%s"\n' "$(yq "$NAME-$4-$t")" "$t" "$2" "$3" "$UUID"
        [ "$t" = vmess ] && printf '    alterId: 0\n    cipher: auto\n'
        printf '    udp: true\n    tls: true\n    servername: "%s"\n    client-fingerprint: chrome\n    network: ws\n    ws-opts:\n      path: "%s"\n      headers:\n        Host: "%s"\n      max-early-data: 2560\n      early-data-header-name: Sec-WebSocket-Protocol\n' "$1" "$(yq "$pp")" "$1"
        cy_add "$NAME-$4-$t"
    done
}
cy_list() { while IFS= read -r n; do [ -n "$n" ] && printf '      - "%s"\n' "$n"; done < "$D/cy.names"; }
make_clash() {   # $1=Argo 域名
    : > "$D/cy.names"
    {
    echo "mixed-port: 7890"
    echo "allow-lan: false"
    echo "mode: rule"
    echo "log-level: info"
    echo "ipv6: true"
    echo "dns:"
    echo "  enable: true"
    echo "  enhanced-mode: fake-ip"
    echo "  nameserver: [https://223.5.5.5/dns-query, https://1.12.12.12/dns-query]"
    echo "proxies:"
    if [ "$PORT_MODE" = reality ]; then
        printf '  - name: "%s"\n    type: vless\n    server: "%s"\n    port: %s\n    uuid: "%s"\n    network: tcp\n    udp: true\n    tls: true\n    flow: xtls-rprx-vision\n    servername: "%s"\n    client-fingerprint: chrome\n    reality-opts:\n      public-key: "%s"\n      short-id: "%s"\n' \
            "$(yq "$NAME-reality")" "$HOSTADDR" "$PUBLIC_PORT" "$UUID" "$REALITY_SNI" "$PBK" "$REALITY_SID"
        cy_add "$NAME-reality"
    fi
    if [ "$HY2" = y ]; then
        printf '  - name: "%s"\n    type: hysteria2\n    server: "%s"\n    port: %s\n    password: "%s"\n    sni: www.bing.com\n    skip-cert-verify: true\n    alpn: [h3]\n    up: "%s Mbps"\n    down: "%s Mbps"\n' \
            "$(yq "$NAME-hy2")" "$HOSTADDR" "$PUBLIC_PORT" "$(yq "$HY2_PASS")" "${HY2_UP:-20}" "${HY2_DOWN:-50}"
        cy_add "$NAME-hy2"
    fi
    [ "$PORT_MODE" = http ] && cy_ws "$HOSTADDR" "$HOSTADDR" 443 paas
    [ "$ARGO" = y ] && [ -n "$1" ] && cy_ws "$1" "${CFIP:-$1}" "${CFPORT:-443}" argo
    if [ ! -s "$D/cy.names" ]; then echo "  []"; fi
    echo "proxy-groups:"
    echo "  - name: 自动选择"
    echo "    type: url-test"
    echo "    url: https://www.gstatic.com/generate_204"
    echo "    interval: 300"
    if [ -s "$D/cy.names" ]; then echo "    proxies:"; cy_list; else echo "    proxies: [DIRECT]"; fi
    echo "  - name: 节点选择"
    echo "    type: select"
    echo "    proxies:"
    echo "      - 自动选择"
    cy_list
    echo "      - DIRECT"
    echo "rules:"
    echo "  - GEOIP,LAN,DIRECT,no-resolve"
    echo "  - GEOSITE,cn,DIRECT"
    echo "  - GEOIP,CN,DIRECT"
    echo "  - MATCH,节点选择"
    } > "$D/clash.yaml.n" && mv -f "$D/clash.yaml.n" "$D/clash.yaml"
    rm -f "$D/cy.names"
    cp -f "$D/clash.yaml" "$D/www/$SUBPATH.yaml"
}
make_links() {
    {
    if [ "$PORT_MODE" = reality ]; then
        printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#%s\n' \
            "$UUID" "$HOSTADDR" "$PUBLIC_PORT" "$REALITY_SNI" "$PBK" "$REALITY_SID" "$NAME-reality"
    fi
    if [ "$HY2" = y ]; then
        printf 'hysteria2://%s@%s:%s/?sni=www.bing.com&insecure=1&alpn=h3#%s\n' "$HY2_PASS" "$HOSTADDR" "$PUBLIC_PORT" "$NAME-hy2"
    fi
    if [ "$PORT_MODE" = http ]; then
        ws_links "$HOSTADDR" "$HOSTADDR" 443 paas
    fi
    if [ "$ARGO" = y ] && [ -n "$1" ]; then
        ws_links "$1" "${CFIP:-$1}" "${CFPORT:-443}" argo
    fi
    } > "$D/links.txt"
    b64 < "$D/links.txt" > "$SUB"
    cp -f "$SUB" "$D/www/$SUBPATH"
    say ""
    say "==================== 节点 ===================="
    cat "$D/links.txt"
    say "----------------------------------------------"
    say "订阅(base64)：$SUB"
    SH=""; [ "$PORT_MODE" = http ] && SH=$HOSTADDR; [ -z "$SH" ] && [ -n "${1:-}" ] && SH=$1
    make_clash "${1:-}"
    say "Clash/mihomo 配置：$D/clash.yaml"
    [ -n "$SH" ] && say "订阅地址：https://$SH/$SUBPATH"
    [ -n "$SH" ] && say "Clash 订阅（FlClash / Clash Verge 填这个）：https://$SH/$SUBPATH.yaml"
    [ "$HY2" = y ] && say "hy2 带宽请在客户端里填（建议 上${HY2_UP:-20}/下${HY2_DOWN:-50} Mbps）"
    say "=============================================="
}

# 等临时隧道拿到域名（最多 60 秒）
AD=""
if [ "$ARGO" = y ]; then
    i=0; while [ $i -lt 30 ]; do AD=$(argo_domain); [ -n "$AD" ] && break; sleep 2; i=$((i+1)); done
    [ -n "$AD" ] || say "Argo 域名还没拿到，稍后会自动补打印"
fi
make_links "$AD"
if [ -z "$ENV_UUID" ] && [ -z "${SEED:-}" ]; then
    say "提示：平台会重置文件的话，加一个环境变量 SEED=随便一串你记得住的字符，参数就固定了，链接不会再变。"
fi

# ---------------- 前台看守：临时隧道换域名时重新打印 ----------------
# 保活：PaaS 模式默认每 4 分钟访问一次自己的域名，防止免费实例休眠；KEEPALIVE_URL 可自定义，KEEPALIVE=n 关闭
KA=${KEEPALIVE_URL:-}
[ -z "$KA" ] && [ "${KEEPALIVE:-y}" = y ] && [ "$PORT_MODE" = http ] && [ -n "$HOSTADDR" ] && KA="https://$HOSTADDR/"
[ "${KEEPALIVE:-y}" = n ] && KA=""
cap() { [ -f "$1" ] && [ "$(wc -c < "$1")" -gt 1048576 ] && : > "$1"; }   # 日志超过 1MB 清空，防止撑爆小磁盘
tick=0
while :; do
    sleep 30
    tick=$((tick+1))
    cap "$ALOG"; [ "$LOGF" != /dev/null ] && cap "$LOGF"
    [ -n "$KA" ] && [ $((tick % 8)) -eq 0 ] && fetch "$KA" >/dev/null 2>&1
    if [ "$ARGO" = y ]; then
        n=$(argo_domain)
        if [ -n "$n" ] && [ "$n" != "$AD" ]; then AD=$n; say "Argo 域名变了，新链接："; make_links "$AD"; fi
    fi
done
