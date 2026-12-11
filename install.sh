#!/bin/sh
# Helmet Gallery — Ultra-Light OpenWrt Hotspot Installer (Flash-Safe + Boot-Lock + Telemetry)
set -eu

# ==========================================
# Wi-Fi & Guest Settings
# ==========================================
HOTSPOT_SSID="Helmet Gallery"       # শুধু এই একটিই Wi-Fi চালু থাকবে
HOTSPOT_IFACE="br-guest"
# ==========================================

fail(){ echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || fail "Run as root."
[ -r /etc/openwrt_release ] || fail "OpenWrt not detected."
command -v uci >/dev/null 2>&1 || fail "uci missing."

BASE_URL="${HG_SERVER_URL:-}"
ROUTER_KEY="${HG_ROUTER_API_KEY:-}"
FAS_KEY="${OPENNDS_FAS_KEY:-}"

[ -n "$BASE_URL" ] || { printf 'Cloud HTTPS URL (e.g. https://your-app.onrender.com): '; read -r BASE_URL; }
[ -n "$ROUTER_KEY" ] || { printf 'Router API Key (starts with hg_): '; read -r ROUTER_KEY; }
[ -n "$FAS_KEY" ] || { printf 'OPENNDS_FAS_KEY (min 32 chars): '; read -r FAS_KEY; }

BASE_URL="$(printf '%s' "$BASE_URL" | tr -d ' \t\r\n')"
ROUTER_KEY="$(printf '%s' "$ROUTER_KEY" | tr -d ' \t\r\n')"
FAS_KEY="$(printf '%s' "$FAS_KEY" | tr -d ' \t\r\n')"

case "$BASE_URL" in https://*) ;; *) fail "Cloud URL must start https://";; esac
case "$ROUTER_KEY" in hg_*) ;; *) fail "Router API key must start with hg_";; esac
[ "${#FAS_KEY}" -ge 32 ] || fail "FAS key must be at least 32 characters."
case "$FAS_KEY" in *[!A-Za-z0-9_-]*|'') fail "FAS key may contain only A-Z, a-z, 0-9, _ and -.";; esac

echo "[1/7] Checking internet..."
ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1 || fail "No internet on WAN."

echo "[2/7] Installing minimal packages..."
need=""
command -v ndsctl >/dev/null 2>&1 || need="$need opennds"
command -v curl >/dev/null 2>&1 || need="$need curl"
command -v jsonfilter >/dev/null 2>&1 || need="$need jsonfilter"
[ -f /etc/ssl/certs/ca-certificates.crt ] || need="$need ca-bundle"

if [ -n "$need" ]; then
  if command -v apk >/dev/null 2>&1; then
    apk update && apk add $need || fail "Install failed:$need"
  elif command -v opkg >/dev/null 2>&1; then
    opkg update && opkg install $need || fail "Install failed:$need"
  else
    fail "No apk/opkg found"
  fi
fi

# ফ্ল্যাশ মেমোরিতে কমপক্ষে 1500KB ফাঁকা থাকলেই dnsmasq-full ইনস্টল করবে
FREE_KB="$(df -k /overlay 2>/dev/null | awk 'NR==2{print $4}' || echo 0)"
if [ "${FREE_KB:-0}" -ge 1500 ]; then
  if command -v opkg >/dev/null 2>&1 && ! opkg list-installed | grep -q '^dnsmasq-full '; then
    opkg update >/dev/null 2>&1 || true
    rm -f /etc/resolv.conf && printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf
    opkg remove dnsmasq >/dev/null 2>&1 || true
    opkg install dnsmasq-full || true
    ln -sf /tmp/resolv.conf /etc/resolv.conf
  elif command -v apk >/dev/null 2>&1 && ! apk info -e dnsmasq-full >/dev/null 2>&1; then
    apk update >/dev/null 2>&1 || true
    rm -f /etc/resolv.conf && printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf
    apk del dnsmasq >/dev/null 2>&1 || true
    apk add dnsmasq-full || true
    ln -sf /tmp/resolv.conf /etc/resolv.conf
  fi
fi

echo "[3/7] Authenticating with Cloud server..."
PAYLOAD='{"model":"OpenWrt router","firmware":"OpenWrt","uptime":0}'
HTTP="$(curl -sS --connect-timeout 8 --max-time 15 -o /tmp/hg-fas-router.json -w '%{http_code}' -H "Authorization: Bearer $ROUTER_KEY" -H 'Content-Type: application/json' --data-binary "$PAYLOAD" "${BASE_URL%/}/api/router/v1/heartbeat" || true)"
[ "$HTTP" = 200 ] || fail "Router key rejected (HTTP $HTTP)."
ROUTER_ID="$(jsonfilter -i /tmp/hg-fas-router.json -e '@.router.router_id' 2>/dev/null || true)"
rm -f /tmp/hg-fas-router.json
[ -n "$ROUTER_ID" ] || fail "Cloud did not return Router ID."
FAS_HOST="$(printf '%s' "$BASE_URL" | sed -E 's#^https://([^/]+).*$#\1#')"

# জায়গা বাঁচাতে একটিই ব্যাকআপ ফোল্ডার রাখা হবে
BACKUP="/root/hg-backup-latest"
mkdir -p "$BACKUP"
cp -p /etc/config/opennds "$BACKUP/opennds.config"
[ ! -f /etc/config/wireless ] || cp -p /etc/config/wireless "$BACKUP/wireless.config"

echo "[4/7] Setting Single Guest Wi-Fi + LAN 1/2 Portal + LAN 3/4 Direct..."
[ -f /etc/config/wireless ] || { wifi config || true; sleep 1; }

RADIOS="$(uci show wireless 2>/dev/null | sed -n 's/^wireless\.\([^.=]*\)=wifi-device$/\1/p' || true)"
for radio in $RADIOS; do
  uci set wireless."$radio".disabled='0'
  uci set wireless."$radio".country='BD'
  if [ "$radio" = "radio1" ]; then
    uci set wireless."$radio".channel='149'
    uci set wireless."$radio".htmode='VHT80'
  fi
done

# প্রাইভেট/Admin Wi-Fi বন্ধ রাখা (শুধু Guest Wi-Fi চলবে)
for iface in $(uci show wireless 2>/dev/null | sed -n 's/^wireless\.\([^.=]*\)=wifi-iface$/\1/p' || true); do
  if [ "$(uci -q get wireless."$iface".network || echo lan)" = "lan" ]; then
    uci set wireless."$iface".disabled='1'
  fi
done

# LAN 3+4 সরাসরি ইন্টারনেট (br-lan), LAN 1+2 পোর্টাল (br-guest)
for dev in $(uci show network 2>/dev/null | sed -n "s/^network\.\([^.=]*\)\.name='br-lan'$/\1/p" || true); do
  uci -q delete network."$dev".ports || true
  uci add_list network."$dev".ports='lan3'
  uci add_list network."$dev".ports='lan4'
done

uci -q delete network.guest_dev || true
uci set network.guest_dev='device'
uci set network.guest_dev.name="$HOTSPOT_IFACE"
uci set network.guest_dev.type='bridge'
uci set network.guest_dev.bridge_empty='1'
uci add_list network.guest_dev.ports='lan1'
uci add_list network.guest_dev.ports='lan2'

uci -q delete network.guest || true
uci set network.guest='interface'
uci set network.guest.proto='static'
uci set network.guest.device="$HOTSPOT_IFACE"
uci set network.guest.ipaddr='192.168.10.1'
uci set network.guest.netmask='255.255.255.0'
uci commit network

uci -q delete dhcp.guest || true
uci set dhcp.guest='dhcp'
uci set dhcp.guest.interface='guest'
uci set dhcp.guest.start='50'
uci set dhcp.guest.limit='200'
uci set dhcp.guest.leasetime='1h'
uci set dhcp.guest.force='1'
uci set dhcp.guest.ra='disabled'
uci set dhcp.guest.dhcpv6='disabled'
uci commit dhcp

for radio in $RADIOS; do
  uci -q delete wireless."guest_${radio}" || true
  uci set wireless."guest_${radio}"='wifi-iface'
  uci set wireless."guest_${radio}".device="$radio"
  uci set wireless."guest_${radio}".network='guest'
  uci set wireless."guest_${radio}".mode='ap'
  uci set wireless."guest_${radio}".ssid="$HOTSPOT_SSID"
  uci set wireless."guest_${radio}".encryption='none'
  uci set wireless."guest_${radio}".isolate='1'
  uci set wireless."guest_${radio}".disabled='0'
done
uci commit wireless

echo "[5/7] Hardening Firewall, IPv6 & Boot-Leak Guard..."
# br-guest কার্নেল লেভেলে IPv6 বন্ধ
printf 'net.ipv6.conf.%s.disable_ipv6=1\n' "$HOTSPOT_IFACE" > /etc/sysctl.d/99-guest-no-ipv6.conf
sysctl -p /etc/sysctl.d/99-guest-no-ipv6.conf >/dev/null 2>&1 || true

uci -q delete firewall.guest || true
uci set firewall.guest='zone'
uci set firewall.guest.name='guest'
uci add_list firewall.guest.network='guest'
uci set firewall.guest.input='REJECT'
uci set firewall.guest.output='ACCEPT'
uci set firewall.guest.forward='REJECT'

uci -q delete firewall.guest_wan || true
uci set firewall.guest_wan='forwarding'
uci set firewall.guest_wan.src='guest'
uci set firewall.guest_wan.dest='wan'

uci -q delete firewall.guest_dns || true
uci set firewall.guest_dns='rule'
uci set firewall.guest_dns.name='Allow-Guest-DNS'
uci set firewall.guest_dns.src='guest'
uci set firewall.guest_dns.dest_port='53'
uci add_list firewall.guest_dns.proto='tcp'
uci add_list firewall.guest_dns.proto='udp'
uci set firewall.guest_dns.target='ACCEPT'

# বাইরের কাস্টম DNS (8.8.8.8 ইত্যাদি) রাউটারে রিডাইরেক্ট করা
uci -q delete firewall.guest_dns_hijack || true
uci set firewall.guest_dns_hijack='redirect'
uci set firewall.guest_dns_hijack.name='Redirect-Guest-DNS'
uci set firewall.guest_dns_hijack.src='guest'
uci set firewall.guest_dns_hijack.src_dport='53'
uci set firewall.guest_dns_hijack.dest_ip='192.168.10.1'
uci set firewall.guest_dns_hijack.dest_port='53'
uci add_list firewall.guest_dns_hijack.proto='tcp'
uci add_list firewall.guest_dns_hijack.proto='udp'
uci set firewall.guest_dns_hijack.target='DNAT'

uci -q delete firewall.guest_dhcp || true
uci set firewall.guest_dhcp='rule'
uci set firewall.guest_dhcp.name='Allow-Guest-DHCP'
uci set firewall.guest_dhcp.src='guest'
uci set firewall.guest_dhcp.dest_port='67'
uci set firewall.guest_dhcp.proto='udp'
uci set firewall.guest_dhcp.family='ipv4'
uci set firewall.guest_dhcp.target='ACCEPT'

uci -q delete firewall.guest_nds || true
uci set firewall.guest_nds='rule'
uci set firewall.guest_nds.name='Allow-Guest-OpenNDS'
uci set firewall.guest_nds.src='guest'
uci set firewall.guest_nds.dest_port='2050'
uci set firewall.guest_nds.proto='tcp'
uci set firewall.guest_nds.family='ipv4'
uci set firewall.guest_nds.target='ACCEPT'
uci commit firewall

# রিবুটের প্রথম ১-২ মিনিট ফ্রি ইন্টারনেট লিক বন্ধের বুট গার্ড
cat > /etc/init.d/guest-boot-lock <<'BOOTLOCK'
#!/bin/sh /etc/rc.common
START=21
STOP=10
start() {
  (
    i=0
    while [ "$i" -lt 90 ]; do
      if ndsctl status >/dev/null 2>&1 && nft list table inet fw4 2>/dev/null | grep -q 'nds'; then
        for h in $(nft -a list chain inet fw4 forward_guest 2>/dev/null | awk '/guest-boot-lock/{print $NF}'); do
          nft delete rule inet fw4 forward_guest handle "$h" 2>/dev/null || true
        done
        exit 0
      fi
      if ! nft list chain inet fw4 forward_guest 2>/dev/null | grep -q 'guest-boot-lock'; then
        nft insert rule inet fw4 forward_guest counter drop comment \"guest-boot-lock\" 2>/dev/null || true
      fi
      i=$((i + 1))
      sleep 2
    done
  ) >/dev/null 2>&1 &
}
BOOTLOCK
chmod 755 /etc/init.d/guest-boot-lock
/etc/init.d/guest-boot-lock enable

/etc/init.d/network reload
/etc/init.d/firewall restart
/etc/init.d/dnsmasq restart
wifi reload || true
sleep 3

echo "[5.5/7] Installing LAN4 boot link recovery..."
# LAN4 is a direct br-lan port. Recover only when its physical carrier is down;
# do not touch br-lan, DHCP, firewall, OpenNDS, LAN3, or the camera's IP settings.
cat > /etc/init.d/lan4-link-recovery <<'LAN4RECOVERY'
#!/bin/sh /etc/rc.common
START=99
STOP=10

start() {
  (
    sleep 15
    IFACE="lan4"
    CARRIER_FILE="/sys/class/net/$IFACE/carrier"
    [ -r "$CARRIER_FILE" ] || {
      logger -t hg-lan4-recovery "lan4 carrier interface not found; skipped"
      exit 0
    }

    attempt=1
    while [ "$attempt" -le 12 ]; do
      carrier="$(cat "$CARRIER_FILE" 2>/dev/null || echo unknown)"
      if [ "$carrier" = "1" ]; then
        logger -t hg-lan4-recovery "lan4 physical link is up"
        exit 0
      fi

      logger -t hg-lan4-recovery "lan4 carrier down; link recovery attempt $attempt/12"
      ip link set dev "$IFACE" down 2>/dev/null || true
      sleep 2
      ip link set dev "$IFACE" up 2>/dev/null || true
      sleep 5
      attempt=$((attempt + 1))
    done

    carrier="$(cat "$CARRIER_FILE" 2>/dev/null || echo unknown)"
    logger -t hg-lan4-recovery "finished; lan4 carrier=$carrier"
  ) >/dev/null 2>&1 &
}
LAN4RECOVERY
chmod 755 /etc/init.d/lan4-link-recovery
/etc/init.d/lan4-link-recovery enable
/etc/init.d/lan4-link-recovery start

echo "[6/7] Installing Lightweight Cloud Connector & Telemetry..."
cat > /etc/helmet-router-connector.conf <<CFG
HG_SERVER_URL='$BASE_URL'
HG_ROUTER_API_KEY='$ROUTER_KEY'
HG_INTERVAL_SECONDS='60'
OPENNDS_FAS_KEY='$FAS_KEY'
HG_ROUTER_ID='$ROUTER_ID'
CFG
chmod 600 /etc/helmet-router-connector.conf

mkdir -p /usr/lib/opennds
cat > /usr/lib/opennds/custombinauth.sh <<'BINAUTH'
#!/bin/sh
logger -t helmet-cloud-binauth "action=${action:-$1} mac=${clientmac:-$2}"
return 0 2>/dev/null || exit 0
BINAUTH
chmod 700 /usr/lib/opennds/custombinauth.sh

# হার্টবিট + লাইভ ক্লায়েন্ট টেলিমেট্রি (সার্ভার ডাউন হলেও শুধু লগ করে ঘুমাবে, ইন্টারনেট কাটবে না)
cat > /usr/bin/helmet-router-connector <<'CONNECTOR'
#!/bin/sh
set -u
CONFIG=/etc/helmet-router-connector.conf
[ -r "$CONFIG" ] || { logger -t hg-router "Missing connector config"; exit 1; }
. "$CONFIG"
: "${HG_SERVER_URL:?HG_SERVER_URL missing}"
: "${HG_ROUTER_API_KEY:?HG_ROUTER_API_KEY missing}"
TRAFFIC_IFACE="${HG_TRAFFIC_IFACE:-br-guest}"
INTERVAL="${HG_INTERVAL_SECONDS:-60}"
CPU_TOTAL_PREV=""
CPU_IDLE_PREV=""
RX_BYTES_PREV=""
TX_BYTES_PREV=""
PREV_TIME=""
while :; do
  UPTIME="$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)"
  case "$UPTIME" in ''|*[!0-9]*) UPTIME=0 ;; esac
  MEM_TOT="$(awk '/^MemTotal:/{printf "%d",$2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
  MEM_AVL="$(awk '/^MemAvailable:/{printf "%d",$2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
  MEM_USED=$((MEM_TOT - MEM_AVL)); [ "$MEM_USED" -lt 0 ] && MEM_USED=0
  MEM_PCT=0; [ "$MEM_TOT" -gt 0 ] && MEM_PCT=$((MEM_USED * 100 / MEM_TOT))
  CPU_NOW="$(awk '$1=="cpu"{total=0;for(i=2;i<=NF;i++)total+=$i;idle=$5+$6;printf "%.0f %.0f\n",total,idle;exit}' /proc/stat 2>/dev/null)"
  CPU_TOTAL_NOW="$(printf '%s\n' "$CPU_NOW" | awk '{print $1}')"
  CPU_IDLE_NOW="$(printf '%s\n' "$CPU_NOW" | awk '{print $2}')"
  CPU_JSON=null
  if [ -n "$CPU_TOTAL_PREV" ] && [ -n "$CPU_TOTAL_NOW" ]; then
    CPU_JSON="$(awk -v t="$CPU_TOTAL_NOW" -v pt="$CPU_TOTAL_PREV" -v i="$CPU_IDLE_NOW" -v pi="$CPU_IDLE_PREV" 'BEGIN{dt=t-pt;di=i-pi;if(dt>0){v=(dt-di)*100/dt;if(v<0)v=0;if(v>100)v=100;printf "%.1f",v}else printf "null"}')"
  fi
  RX_BYTES="$(cat "/sys/class/net/$TRAFFIC_IFACE/statistics/rx_bytes" 2>/dev/null || echo '')"
  TX_BYTES="$(cat "/sys/class/net/$TRAFFIC_IFACE/statistics/tx_bytes" 2>/dev/null || echo '')"
  NOW="$(date +%s)"
  ELAPSED=0; [ -n "$PREV_TIME" ] && ELAPSED=$((NOW - PREV_TIME))
  DOWNLOAD_JSON=null; UPLOAD_JSON=null
  if [ -n "$RX_BYTES_PREV" ] && [ -n "$TX_BYTES_PREV" ] && [ "$ELAPSED" -gt 0 ] && [ -n "$RX_BYTES" ] && [ -n "$TX_BYTES" ]; then
    # br-guest TX is download to clients; RX is upload from clients.
    DOWNLOAD_JSON="$(awk -v c="$TX_BYTES" -v p="$TX_BYTES_PREV" -v s="$ELAPSED" 'BEGIN{d=c-p;if(d>=0&&s>0)printf "%.3f",d*8/s/1000;else printf "null"}')"
    UPLOAD_JSON="$(awk -v c="$RX_BYTES" -v p="$RX_BYTES_PREV" -v s="$ELAPSED" 'BEGIN{d=c-p;if(d>=0&&s>0)printf "%.3f",d*8/s/1000;else printf "null"}')"
  fi
  CLIENTS="$(ndsctl status 2>/dev/null | awk '
    function to_kb(value, unit, n, u){
      n=value+0; u=tolower(unit)
      if(u ~ /^g/ || u ~ /gbyte/) return n*1048576
      if(u ~ /^m/ || u ~ /mbyte/) return n*1024
      if(u=="b" || u ~ /^byte/) return n/1024
      return n
    }
    function flush(){
      if(mac!=""){
        gsub(/[^A-Za-z0-9._:-]/,"",ctype); gsub(/[^A-Za-z0-9._:-]/,"",st)
        if(cnt>0) printf ","
        printf "{\"ip\":\"%s\",\"mac\":\"%s\",\"client_type\":\"%s\",\"state\":\"%s\",\"session_start\":\"%s\",\"download_kb\":%.3f,\"upload_kb\":%.3f}", ip, mac, ctype, st, session, dkb, ukb
        cnt++
      }
      ip=""; mac=""; ctype=""; st=""; dkb=0; ukb=0; session=""
    }
    BEGIN{printf "["; cnt=0; mac=""}
    /^Client [0-9]+$/{flush(); next}
    /^  Client Type: /{ctype=$3; next}
    /^  IP: /{ip=$2; mac=tolower($4); next}
    /^  State: /{st=$2; next}
    /^  Download this session: /{dkb=to_kb($4,$5); next}
    /^  Upload this session: /{ukb=to_kb($4,$5); next}
    /^====$/{flush(); next}
    END{flush(); printf "]"}
  ')"
  [ -n "$CLIENTS" ] || CLIENTS="[]"
  HB_DATA="$(printf '{"model":"OpenWrt router","firmware":"OpenWrt","uptime":%s}' "$UPTIME")"
  curl -sS --fail --connect-timeout 8 --max-time 15 -o /dev/null -H "Authorization: Bearer $HG_ROUTER_API_KEY" -H 'Content-Type: application/json' --data-binary "$HB_DATA" "${HG_SERVER_URL%/}/api/router/v1/heartbeat" >/dev/null 2>&1 || true
  TEL_DATA="$(printf '{"uptime_seconds":%s,"memory_total_mb":%s,"memory_used_mb":%s,"memory_percent":%s,"cpu_percent":%s,"rx_kbps":%s,"tx_kbps":%s,"clients":%s}' "$UPTIME" "$MEM_TOT" "$MEM_USED" "$MEM_PCT" "$CPU_JSON" "$DOWNLOAD_JSON" "$UPLOAD_JSON" "$CLIENTS")"
  curl -sS --fail --connect-timeout 8 --max-time 15 -o /dev/null -H "Authorization: Bearer $HG_ROUTER_API_KEY" -H 'Content-Type: application/json' --data-binary "$TEL_DATA" "${HG_SERVER_URL%/}/api/router/v1/telemetry" >/dev/null 2>&1 || logger -t hg-router "Telemetry upload failed; router networking remains unchanged"
  CPU_TOTAL_PREV="$CPU_TOTAL_NOW"; CPU_IDLE_PREV="$CPU_IDLE_NOW"
  RX_BYTES_PREV="$RX_BYTES"; TX_BYTES_PREV="$TX_BYTES"; PREV_TIME="$NOW"
  sleep "$INTERVAL"
done
CONNECTOR

cat > /etc/init.d/helmet-router-connector <<'INIT'
#!/bin/sh /etc/rc.common
USE_PROCD=1
START=95
STOP=10
start_service() {
  procd_open_instance
  procd_set_param command /usr/bin/helmet-router-connector
  procd_set_param respawn 3600 5 5
  procd_close_instance
}
INIT
chmod 700 /usr/bin/helmet-router-connector
chmod 755 /etc/init.d/helmet-router-connector
/etc/init.d/helmet-router-connector enable
/etc/init.d/helmet-router-connector restart || /etc/init.d/helmet-router-connector start

# Offline voucher cache: active MACs are kept on persistent router storage.
# The local watcher authorizes cached, unexpired devices even when the cloud FAS is unreachable.
cat > /usr/bin/helmet-router-offline-auth <<'OFFLINEAUTH'
#!/bin/sh
set -u
CONFIG=/etc/helmet-router-connector.conf
CACHE=/etc/helmet-offline-vouchers.db
TMP="/tmp/helmet-offline-vouchers.$$"
[ -r "$CONFIG" ] || exit 1
. "$CONFIG"
: "${HG_SERVER_URL:?HG_SERVER_URL missing}"
: "${HG_ROUTER_API_KEY:?HG_ROUTER_API_KEY missing}"
LAST_SYNC=0

sync_snapshot() {
  rm -f "$TMP" "$TMP.valid"
  if ! curl -fsS --connect-timeout 8 --max-time 25 \
    -H "Authorization: Bearer $HG_ROUTER_API_KEY" \
    "${HG_SERVER_URL%/}/api/router/v1/offline-vouchers" -o "$TMP"; then
    rm -f "$TMP"
    logger -t hg-offline-auth "cloud snapshot unavailable; keeping last known cache"
    return 1
  fi

  HEADER="$(sed -n '1p' "$TMP")"
  case "$HEADER" in HG_OFFLINE_VOUCHERS_V1\|[0-9]*) ;; *)
    rm -f "$TMP"
    logger -t hg-offline-auth "invalid snapshot header; keeping last known cache"
    return 1
  esac

  if ! awk -F'|' '
    NR==1 { if ($1!="HG_OFFLINE_VOUCHERS_V1" || $2 !~ /^[0-9]+$/) exit 1; print; next }
    NF==4 && length($1)==17 && $1 !~ /[^0-9a-fA-F:]/ &&
      $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ &&
      $3<=1000000 && $4<=1000000 { print }
  ' "$TMP" > "$TMP.valid"; then
    rm -f "$TMP" "$TMP.valid"
    logger -t hg-offline-auth "snapshot validation failed; keeping last known cache"
    return 1
  fi
  if [ -r "$CACHE" ]; then
    tail -n +2 "$CACHE" | while IFS='|' read -r OLD_MAC OLD_EXPIRY OLD_UPLOAD OLD_DOWNLOAD; do
      [ -n "$OLD_MAC" ] || continue
      if ! awk -F'|' -v mac="$OLD_MAC" 'NR>1 && tolower($1)==tolower(mac){found=1} END{exit !found}' "$TMP.valid"; then
        OLD_STATE="$(ndsctl json "$OLD_MAC" 2>/dev/null || true)"
        case "$OLD_STATE" in *Authenticated*) ndsctl deauth "$OLD_MAC" >/dev/null 2>&1 || true ;; esac
      fi
    done
  fi
  chmod 600 "$TMP.valid"
  mv "$TMP.valid" "$CACHE"
  rm -f "$TMP"
  logger -t hg-offline-auth "active voucher cache refreshed"
  return 0
}

authorize_cached_clients() {
  [ -r "$CACHE" ] || return 0
  NOW="$(date +%s 2>/dev/null || echo 0)"
  case "$NOW" in ''|*[!0-9]*) return 0 ;; esac
  [ "$NOW" -ge 1700000000 ] || return 0

  tail -n +2 "$CACHE" | while IFS='|' read -r MAC EXPIRY UPLOAD DOWNLOAD; do
    [ -n "$MAC" ] || continue
    case "$MAC:$EXPIRY:$UPLOAD:$DOWNLOAD" in
      *[!0-9a-fA-F:]* ) continue ;;
    esac
    [ "${#MAC}" -eq 17 ] || continue
    [ "$EXPIRY" -gt 0 ] 2>/dev/null || continue
    [ "$UPLOAD" -gt 0 ] 2>/dev/null || continue
    [ "$DOWNLOAD" -gt 0 ] 2>/dev/null || continue

    STATE="$(ndsctl json "$MAC" 2>/dev/null || true)"
    if [ "$NOW" -ge "$EXPIRY" ]; then
      [ -n "$STATE" ] && ndsctl deauth "$MAC" >/dev/null 2>&1 || true
      continue
    fi

    REMAINING=$((EXPIRY - NOW))
    MINUTES=$((REMAINING / 60))
    [ "$MINUTES" -ge 1 ] || continue
    # Attempt by MAC even before CPD marks the device preauthenticated.
    # OpenNDS preemptive auth is enabled in the router configuration.
    case "$STATE" in
      *Authenticated*) ;;
      *)
        RESULT="$(ndsctl auth "$MAC,$MINUTES,$UPLOAD,$DOWNLOAD,0,0,b2ZmbGluZV9jYWNoZT0x" 2>/dev/null || true)"
        case "$RESULT" in *Yes*) logger -t hg-offline-auth "offline voucher authorized mac=$MAC minutes=$MINUTES" ;; esac
        ;;
    esac
  done
}

while :; do
  NOW="$(date +%s 2>/dev/null || echo 0)"
  if [ "$NOW" -ge 1700000000 ] 2>/dev/null && [ $((NOW - LAST_SYNC)) -ge 15 ]; then
    sync_snapshot || true
    LAST_SYNC="$NOW"
  fi
  if ndsctl status >/dev/null 2>&1; then
    authorize_cached_clients
  fi
  sleep 5
done
OFFLINEAUTH
chmod 700 /usr/bin/helmet-router-offline-auth

cat > /etc/init.d/helmet-router-offline-auth <<'OFFLINEINIT'
#!/bin/sh /etc/rc.common
USE_PROCD=1
START=99
STOP=10
start_service() {
  procd_open_instance
  procd_set_param command /usr/bin/helmet-router-offline-auth
  procd_set_param respawn 3600 5 5
  procd_close_instance
}
OFFLINEINIT
chmod 755 /etc/init.d/helmet-router-offline-auth
/etc/init.d/helmet-router-offline-auth enable
/etc/init.d/helmet-router-offline-auth start

echo "[7/7] Configuring & starting OpenNDS..."
uci -q delete opennds.@opennds[0].themespec_path || true
uci -q delete opennds.@opennds[0].login_option_enabled || true
uci -q delete opennds.@opennds[0].fas_custom_variables_list || true
uci -q delete opennds.@opennds[0].fas_custom_images_list || true

uci set opennds.@opennds[0].enabled='1'
if grep -q "auto_run" /etc/config/opennds 2>/dev/null || opennds -v 2>&1 | grep -qE '1[1-9]\.'; then
  uci set opennds.@opennds[0].auto_run='1'
fi
uci set opennds.@opennds[0].gatewayinterface="$HOTSPOT_IFACE"
uci set opennds.@opennds[0].gatewayname="Helmet Gallery $ROUTER_ID"
uci set opennds.@opennds[0].fwhook_enabled='1'
uci set opennds.@opennds[0].authidletimeout='1440'
uci set opennds.@opennds[0].allow_preemptive_authentication='1'
# FAS level 4 enables the cloud Authmon bridge. On each fresh client FAS request,
# the server can queue a new RHID for that MAC when its USED voucher is still valid.
uci set opennds.@opennds[0].fasport='443'
uci set opennds.@opennds[0].fasremotefqdn="$FAS_HOST"
uci set opennds.@opennds[0].faspath='/nds/fas-hid-https'
uci set opennds.@opennds[0].fas_secure_enabled='4'
uci set opennds.@opennds[0].faskey="$FAS_KEY"

uci -q delete opennds.@opennds[0].users_to_router || true
uci add_list opennds.@opennds[0].users_to_router='allow udp port 53'
uci add_list opennds.@opennds[0].users_to_router='allow udp port 67'

uci -q delete opennds.@opennds[0].walledgarden_fqdn_list || true
uci add_list opennds.@opennds[0].walledgarden_fqdn_list="$FAS_HOST"
uci -q delete opennds.@opennds[0].walledgarden_port_list || true
uci add_list opennds.@opennds[0].walledgarden_port_list='443'

uci -q delete opennds.@opennds[0].fas_custom_parameters_list || true
uci add_list opennds.@opennds[0].fas_custom_parameters_list="router_id=$ROUTER_ID"
uci commit opennds

/etc/init.d/opennds enable
/etc/init.d/opennds restart

echo "================================================="
echo " DONE! Ultra-Light Hotspot Active."
echo " Router ID   : $ROUTER_ID"
echo " Wi-Fi       : $HOTSPOT_SSID (Only Guest Wi-Fi)"
echo " LAN 1 & 2   : Voucher Portal"
echo " LAN 3 & 4   : Direct Internet (No Portal)"
echo " Auto-Reconnect: FAS/Authmon + Local Offline Voucher Cache"
echo " Free Flash  : $(df -h /overlay | awk 'NR==2{print $4}') left"
echo "================================================="