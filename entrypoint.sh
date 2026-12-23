#!/bin/sh
# Renders an Xray client config from one or more vless:// links and starts Xray.
set -eu

# Paths can be overridden for tests; the defaults are what the image uses.
CONF="${VLESS_CONF:-/app/vless.conf}"
CFG="${XRAY_CONFIG:-/tmp/config.json}"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/Xray}"

# Runtime options (see README):
#   VLESS_LINK         vless:// link(s), separated by spaces or newlines; used instead of vless.conf.
#   DIRECT             destinations that bypass the tunnel (comma/space separated): example.com,
#                      geosite:NAME, geoip:NAME, an IP or CIDR, full:HOST, keyword:TEXT. Default: none.
#   DIRECT_PROXY       socks5:// or http://[USER:PASS@]HOST:PORT; DIRECT destinations go through this
#                      proxy instead of straight out from the host.
#   LOG_LEVEL          Xray error-log level: debug|info|warning|error|none (default warning).
#                      The access log (every visited destination) is written only for debug/info.
#   PROXY_USER         \ when both are set, the HTTP and SOCKS5 inbounds require this login.
#   PROXY_PASS         /
#   PRINT_CONFIG       1 prints the generated config.json with the UUID, keys and password masked.
#   FAILOVER_STRATEGY  with several links: leastPing (default) | random | roundRobin.
#   PROBE_URL          URL the observatory and the healthcheck request through the tunnel.
#   PROBE_INTERVAL     pause between observatory probe rounds (default 1m).
#   Listening (only needed with network_mode: host, see docker-compose.host.yml):
#   LISTEN_ADDR        address the HTTP/SOCKS5 inbounds listen on (default 0.0.0.0)
#   HTTP_LISTEN_PORT   HTTP proxy port (default 8080)
#   SOCKS_LISTEN_PORT  SOCKS5 proxy port (default 1080)
VLESS_LINK="${VLESS_LINK:-}"
DIRECT="${DIRECT:-}"
DIRECT_PROXY="${DIRECT_PROXY:-}"
LOG_LEVEL="${LOG_LEVEL:-warning}"
PROXY_USER="${PROXY_USER:-}"
PROXY_PASS="${PROXY_PASS:-}"
PRINT_CONFIG="${PRINT_CONFIG:-0}"
FAILOVER_STRATEGY="${FAILOVER_STRATEGY:-leastPing}"
PROBE_URL="${PROBE_URL:-https://www.gstatic.com/generate_204}"
PROBE_INTERVAL="${PROBE_INTERVAL:-1m}"

LISTEN_ADDR="${LISTEN_ADDR:-0.0.0.0}"
HTTP_LISTEN_PORT="${HTTP_LISTEN_PORT:-8080}"
SOCKS_LISTEN_PORT="${SOCKS_LISTEN_PORT:-1080}"

die() { echo "ERR: $*" >&2; exit 23; }

# Escape a value for a JSON string literal (backslash and double quote).
json_str() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

has_cntrl() { case "$1" in *[[:cntrl:]]*) return 0 ;; esac; return 1; }

# Decode %XX escapes (a "+" stays a "+", as in URIs).
pct_decode() {
  case "$1" in
    *%*) printf '%s' "$1" | awk '
      BEGIN { for (i = 0; i < 256; i++) hex[sprintf("%02X", i)] = i }
      {
        s = $0; out = ""
        while (match(s, /%[0-9A-Fa-f][0-9A-Fa-f]/)) {
          out = out substr(s, 1, RSTART - 1) sprintf("%c", hex[toupper(substr(s, RSTART + 1, 2))])
          s = substr(s, RSTART + 3)
        }
        printf "%s", out s
      }' ;;
    *) printf '%s' "$1" ;;
  esac
}

# ---- runtime options ----
for p in "$HTTP_LISTEN_PORT" "$SOCKS_LISTEN_PORT"; do
  case "$p" in ''|*[!0-9]*) die "ports must be numbers 1-65535 (got '$p')" ;; esac
  [ "${#p}" -le 5 ] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ] || die "port $p out of range"
done
[ "$HTTP_LISTEN_PORT" != "$SOCKS_LISTEN_PORT" ] || die "HTTP and SOCKS5 ports must differ"
case "$LISTEN_ADDR" in
  ''|*[!0-9A-Fa-f.:]*) die "LISTEN_ADDR must be an IP address (got '$LISTEN_ADDR')" ;;
esac
case "$LOG_LEVEL" in
  debug|info) ACCESS_LOG="" ;;            # "" = stdout
  warning|error|none) ACCESS_LOG="none" ;;
  *) die "LOG_LEVEL must be one of debug, info, warning, error, none (got '$LOG_LEVEL')" ;;
esac

case "$FAILOVER_STRATEGY" in
  leastPing|random|roundRobin) ;;
  *) die "FAILOVER_STRATEGY must be one of leastPing, random, roundRobin (got '$FAILOVER_STRATEGY')" ;;
esac
case "$PROBE_INTERVAL" in
  *[0-9]s|*[0-9]m|*[0-9]h) ;;
  *) die "PROBE_INTERVAL must look like 30s, 1m or 1h (got '$PROBE_INTERVAL')" ;;
esac
case "$PROBE_URL" in
  http://?*|https://?*) has_cntrl "$PROBE_URL" && die "PROBE_URL contains control characters" ;;
  *) die "PROBE_URL must be an http:// or https:// URL" ;;
esac

if [ -n "$PROXY_USER" ] || [ -n "$PROXY_PASS" ]; then
  [ -n "$PROXY_USER" ] && [ -n "$PROXY_PASS" ] || die "set both PROXY_USER and PROXY_PASS, or neither"
  case "$PROXY_USER" in *:*) die "PROXY_USER must not contain ':'" ;; esac
  has_cntrl "$PROXY_USER$PROXY_PASS" && die "PROXY_USER/PROXY_PASS must not contain control characters"
  AUTH=on
  ACCOUNTS="[ { \"user\": \"$(json_str "$PROXY_USER")\", \"pass\": \"$(json_str "$PROXY_PASS")\" } ]"
  HTTP_SETTINGS="{ \"accounts\": $ACCOUNTS, \"allowTransparent\": true, \"timeout\": 300 }"
  SOCKS_SETTINGS="{ \"auth\": \"password\", \"accounts\": $ACCOUNTS, \"udp\": true }"
else
  AUTH=off
  HTTP_SETTINGS='{ "allowTransparent": true, "timeout": 300 }'
  SOCKS_SETTINGS='{ "auth": "noauth", "udp": true }'
fi

# ---- DIRECT: destinations that bypass the tunnel ----
# A plain name becomes domain:NAME (the domain and its subdomains; Xray itself would treat it as a
# substring). The PROBE_URL host always stays in the tunnel, otherwise a direct answer would make a
# dead tunnel look healthy.
DIRECT_DOMAINS=""
DIRECT_IPS=""
DIRECT_COUNT=0
set -f
# Split on commas and whitespace on purpose (globbing is off).
# shellcheck disable=SC2046
set -- $(printf '%s' "$DIRECT" | tr ',\r\n\t' '    ')
set +f
for d in "$@"; do
  case "$d" in
    *[!A-Za-z0-9._:/!@-]*) die "DIRECT: bad entry '$d' (write non-Latin domains in punycode, e.g. xn--p1ai)" ;;
    geosite:?*|domain:?*|full:?*|keyword:?*) kind=domain ;;
    geoip:?*) kind=ip ;;
    *[!0-9./]*)
      case "$d" in
        *:*:*) case "$d" in *[!0-9A-Fa-f:./]*) die "DIRECT: bad entry '$d'" ;; esac; kind=ip ;;
        *[:/!@]*) die "DIRECT: bad entry '$d' (use example.com, geosite:NAME, geoip:NAME, an IP or CIDR)" ;;
        *) d="${d#.}"; [ -n "$d" ] || die "DIRECT: empty domain"; d="domain:$d"; kind=domain ;;
      esac ;;
    *.*.*.*) kind=ip ;;
    *) die "DIRECT: bad entry '$d'" ;;
  esac
  if [ "$kind" = domain ]; then DIRECT_DOMAINS="${DIRECT_DOMAINS:+$DIRECT_DOMAINS, }\"$d\""
  else DIRECT_IPS="${DIRECT_IPS:+$DIRECT_IPS, }\"$d\""; fi
  DIRECT_COUNT=$((DIRECT_COUNT + 1))
done

# ---- DIRECT_PROXY: another proxy for the DIRECT destinations ----
# The value may hold a password, so the errors do not repeat it.
DIRECT_TAG=direct
DIRECT_OUTBOUND=""
DIRECT_VIA="uses this host's own IP"
if [ -n "$DIRECT_PROXY" ]; then
  [ "$DIRECT_COUNT" -gt 0 ] || die "DIRECT_PROXY is set but DIRECT is empty"
  has_cntrl "$DIRECT_PROXY" && die "DIRECT_PROXY contains control characters"
  case "$DIRECT_PROXY" in
    socks5://*|socks5h://*|socks://*) dp_proto=socks ;;
    http://*) dp_proto=http ;;
    *) die "DIRECT_PROXY must be socks5://[USER:PASS@]HOST:PORT or http://[USER:PASS@]HOST:PORT" ;;
  esac
  dp="${DIRECT_PROXY#*://}"; dp="${dp%/}"
  dp_auth=""
  case "$dp" in
    *@*)
      dp_login="${dp%@*}"; dp="${dp##*@}"
      case "$dp_login" in ?*:?*) ;; *) die "DIRECT_PROXY: the login must be USER:PASS" ;; esac
      dp_user="$(pct_decode "${dp_login%%:*}")"; dp_pass="$(pct_decode "${dp_login#*:}")"
      has_cntrl "$dp_user$dp_pass" && die "DIRECT_PROXY: control characters in the login"
      dp_auth=", \"user\": \"$(json_str "$dp_user")\", \"pass\": \"$(json_str "$dp_pass")\"" ;;
  esac
  case "$dp" in
    \[*\]:*) dp_host="${dp#\[}"; dp_host="${dp_host%%\]*}"; dp_port="${dp##*\]:}" ;;
    *:*:*) die "DIRECT_PROXY: write an IPv6 address as [addr]:port" ;;
    *:*) dp_host="${dp%:*}"; dp_port="${dp##*:}" ;;
    *) die "DIRECT_PROXY: no port after the address" ;;
  esac
  case "$dp_host" in ''|*[!A-Za-z0-9.:_-]*) die "DIRECT_PROXY: bad address" ;; esac
  case "$dp_port" in ''|0*|*[!0-9]*) die "DIRECT_PROXY: bad port" ;; esac
  [ "${#dp_port}" -le 5 ] && [ "$dp_port" -le 65535 ] || die "DIRECT_PROXY: port out of range"
  DIRECT_TAG=direct-proxy
  DIRECT_VIA="through $dp_proto proxy $dp"
  DIRECT_OUTBOUND="    { \"tag\": \"$DIRECT_TAG\", \"protocol\": \"$dp_proto\", \"settings\": { \"address\": \"$dp_host\", \"port\": $dp_port$dp_auth } },
"
fi

# ---- parse one vless:// link into the L_* variables ----
# vless://UUID@HOST:PORT[/]?key=value&...#name ; HOST may be an IPv6 literal in [brackets].
parse_link() {
  link="$1"; n="$2"
  L_NAME=""
  case "$link" in *'#'*) L_NAME="$(pct_decode "${link#*#}")"; link="${link%%#*}" ;; esac
  rest="${link#vless://}"
  query=""
  case "$rest" in *'?'*) query="${rest#*\?}"; rest="${rest%%\?*}" ;; esac
  rest="${rest%/}"

  case "$rest" in *@*) ;; *) die "link $n: no '@' between UUID and server" ;; esac
  L_ID="$(pct_decode "${rest%@*}")"
  hostport="${rest##*@}"
  case "$hostport" in
    \[*\]:*) L_SERVER="${hostport#\[}"; L_SERVER="${L_SERVER%%\]*}"; L_PORT="${hostport##*\]:}" ;;
    \[*) die "link $n: bad IPv6 address, use [addr]:port" ;;
    *:*) L_SERVER="${hostport%:*}"; L_PORT="${hostport##*:}" ;;
    *) die "link $n: no port after the server address" ;;
  esac

  L_SECURITY=""; L_ENC=""; L_PBK=""; L_SNI=""; L_FP=""; L_SID=""; L_SPX=""; L_PQV=""
  L_FLOW=""; L_TYPE=""; L_PATH=""; L_HOST=""; L_MODE=""; L_EXTRA=""; L_HEADER=""
  L_ALPN=""; L_ECH=""; L_PCS=""; L_VCN=""; L_INSECURE=""
  old_ifs="$IFS"; IFS='&'
  # Split the query on "&" on purpose (globbing is off).
  set -f
  # shellcheck disable=SC2086
  set -- $query
  set +f
  IFS="$old_ifs"
  for kv in "$@"; do
    [ -n "$kv" ] || continue
    key="${kv%%=*}"
    case "$kv" in *=*) val="$(pct_decode "${kv#*=}")" ;; *) val="" ;; esac
    case "$key" in
      security) L_SECURITY="$val" ;;
      encryption) L_ENC="$val" ;;
      pbk) L_PBK="$val" ;;
      sni) L_SNI="$val" ;;
      fp) L_FP="$val" ;;
      sid) L_SID="$val" ;;
      spx) L_SPX="$val" ;;
      pqv) L_PQV="$val" ;;
      flow) L_FLOW="$val" ;;
      type) L_TYPE="$val" ;;
      path) L_PATH="$val" ;;
      host) L_HOST="$val" ;;
      mode) L_MODE="$val" ;;
      extra) L_EXTRA="$val" ;;
      headerType) L_HEADER="$val" ;;
      alpn) L_ALPN="$val" ;;
      ech) L_ECH="$val" ;;
      pcs) L_PCS="$val" ;;
      vcn) L_VCN="$val" ;;
      allowInsecure|insecure) L_INSECURE="$val" ;;
    esac
  done

  # ---- validation ----
  has_cntrl "$L_ID$L_SERVER$L_PBK$L_SNI$L_FP$L_SID$L_SPX$L_PQV$L_FLOW$L_PATH$L_HOST$L_MODE$L_ENC$L_EXTRA$L_ALPN$L_ECH$L_PCS$L_VCN" &&
    die "link $n: control characters in the link"
  [ -n "$L_ID" ]     || die "link $n: empty USER_ID"
  [ -n "$L_SERVER" ] || die "link $n: empty SERVER"
  case "$L_SERVER" in *[!A-Za-z0-9.:_-]*) die "link $n: bad server address '$L_SERVER'" ;; esac
  case "$L_PORT" in ''|*[!0-9]*) die "link $n: bad PORT '$L_PORT'" ;; esac
  L_PORT="$(printf '%s' "$L_PORT" | sed 's/^0*//')"   # no octal surprises with a leading 0
  case "$L_PORT" in ?|??|???|????|?????) ;; *) die "link $n: PORT out of range" ;; esac
  [ "$L_PORT" -ge 1 ] && [ "$L_PORT" -le 65535 ] || die "link $n: PORT $L_PORT out of range"
  L_SECURITY="${L_SECURITY:-reality}"
  case "$L_SECURITY" in
    reality)
      [ -n "$L_PBK" ] || die "link $n: empty PUBKEY (pbk)"
      [ -n "$L_SNI" ] || die "link $n: empty SNI"
      # sid may be empty: an empty shortId is valid when the server lists "" in shortIds.
      ;;
    tls)
      [ -n "$L_SNI" ] || L_SNI="$L_SERVER"
      # Xray-core removed allowInsecure; do not silently turn it into a link that cannot connect.
      case "$L_INSECURE" in
        ''|0|false) ;;
        *) [ -n "$L_PCS$L_VCN" ] ||
             die "link $n: allowInsecure is not supported by Xray any more; pin the certificate with pcs=SHA256 instead (see README)" ;;
      esac
      case "$L_ALPN" in *[!A-Za-z0-9/.,-]*) die "link $n: bad alpn '$L_ALPN'" ;; esac
      case "$L_PCS" in *[!0-9A-Fa-f:,]*) die "link $n: pcs must be the certificate's SHA-256 in hex" ;; esac
      ;;
    *) die "link $n: security=$L_SECURITY is not supported (only reality and tls)" ;;
  esac
  case "$L_FLOW" in *[!a-z0-9-]*) die "link $n: bad flow '$L_FLOW'" ;; esac
  [ -n "$L_ENC" ] || L_ENC=none
  [ -n "$L_FP" ]  || L_FP=chrome
  [ -n "$L_SPX" ] || L_SPX=/
  case "${L_TYPE:-tcp}" in
    tcp|raw) L_TYPE=tcp
      case "${L_HEADER:-none}" in none) ;; *) die "link $n: headerType=$L_HEADER is not supported" ;; esac ;;
    xhttp) [ -n "$L_PATH" ] || die "link $n: empty PATH for xhttp transport" ;;
    *) die "link $n: unsupported transport type '$L_TYPE' (supported: tcp, xhttp)" ;;
  esac
  case "$L_EXTRA" in ''|'{'*'}') ;; *) die "link $n: extra must be a JSON object" ;; esac
  has_cntrl "$L_NAME" && L_NAME=""
  return 0
}

# ---- outbound JSON for the parsed link ----
outbound_json() {
  tag="$1"
  user="\"id\": \"$(json_str "$L_ID")\", \"encryption\": \"$(json_str "$L_ENC")\", \"level\": 0"
  [ -z "$L_FLOW" ] || user="$user, \"flow\": \"$L_FLOW\""
  if [ "$L_SECURITY" = tls ]; then
    sec="\"serverName\": \"$(json_str "$L_SNI")\", \"fingerprint\": \"$(json_str "$L_FP")\""
    [ -z "$L_ALPN" ] || sec="$sec, \"alpn\": [ \"$(printf '%s' "$L_ALPN" | sed 's/,/", "/g')\" ]"
    [ -z "$L_ECH" ]  || sec="$sec, \"echConfigList\": \"$(json_str "$L_ECH")\""
    [ -z "$L_PCS" ]  || sec="$sec, \"pinnedPeerCertSha256\": \"$L_PCS\""
    [ -z "$L_VCN" ]  || sec="$sec, \"verifyPeerCertByName\": \"$(json_str "$L_VCN")\""
  else
    sec="\"show\": false, \"publicKey\": \"$(json_str "$L_PBK")\", \"shortId\": \"$(json_str "$L_SID")\", \"spiderX\": \"$(json_str "$L_SPX")\", \"fingerprint\": \"$(json_str "$L_FP")\", \"serverName\": \"$(json_str "$L_SNI")\""
    [ -z "$L_PQV" ] || sec="$sec, \"mldsa65Verify\": \"$(json_str "$L_PQV")\""
  fi
  xhttp=""
  if [ "$L_TYPE" = xhttp ]; then
    xhttp="\"path\": \"$(json_str "$L_PATH")\""
    [ -z "$L_HOST" ]  || xhttp="$xhttp, \"host\": \"$(json_str "$L_HOST")\""
    [ -z "$L_MODE" ]  || xhttp="$xhttp, \"mode\": \"$(json_str "$L_MODE")\""
    [ -z "$L_EXTRA" ] || xhttp="$xhttp, \"extra\": $L_EXTRA"
    xhttp=", \"xhttpSettings\": { $xhttp }"
  fi
  cat <<JSON
    {
      "tag": "$tag",
      "protocol": "vless",
      "settings": {
        "address": "$(json_str "$L_SERVER")", "port": $L_PORT, $user
      },
      "streamSettings": {
        "network": "$L_TYPE",
        "security": "$L_SECURITY",
        "${L_SECURITY}Settings": { $sec }$xhttp
      }
    },
JSON
}

# ---- read the links: VLESS_LINK or every line of vless.conf that starts with vless:// ----
# Other lines (comments, blank lines) are ignored; a "#name" after a link is its display name.
pick_links() { sed -n 's#^[[:space:]]*\(vless://[^[:space:]]*\).*#\1#p'; }
if [ -n "$VLESS_LINK" ]; then
  LINKS="$(printf '%s\n' "$VLESS_LINK" | tr -s '[:space:]' '\n' | pick_links)"
  [ -n "$LINKS" ] || die "VLESS_LINK is set but has no vless:// link"
else
  [ -f "$CONF" ] || die "$CONF not found (mount your vless.conf or set VLESS_LINK)"
  [ -r "$CONF" ] || die "$CONF is not readable by the container user (uid $(id -u)); run: chmod 644 vless.conf"
  LINKS="$(tr -d '\r' < "$CONF" | pick_links)"
  [ -n "$LINKS" ] || die "no vless:// link found in $CONF (put each link on its own line)"
fi

OUTBOUNDS=""
SUMMARY=""
COUNT=0
NL='
'
while IFS= read -r line; do
  [ -n "$line" ] || continue
  COUNT=$((COUNT + 1))
  parse_link "$line" "$COUNT"
  OUTBOUNDS="$OUTBOUNDS$(outbound_json "proxy-$COUNT")$NL"
  SUMMARY="${SUMMARY}  link $COUNT${L_NAME:+ ($L_NAME)}: server=${L_SERVER}:${L_PORT} type=${L_TYPE} security=${L_SECURITY} sni=${L_SNI} fp=${L_FP} flow=${L_FLOW:-none}${NL}"
done <<EOF
$LINKS
EOF

# ---- routing: DIRECT rules first, then one link or, with several links, a balancer ----
IN_TAGS='"http-in", "socks-in"'
if [ "$COUNT" -eq 1 ]; then TARGET='"outboundTag": "proxy-1"'; else TARGET='"balancerTag": "links"'; fi
DIRECT_RULES=""
SOCKS_SNIFFING=""
if [ "$DIRECT_COUNT" -gt 0 ]; then
  probe="${PROBE_URL#*://}"; probe="${probe%%[/?#]*}"; probe="${probe##*@}"
  case "$probe" in \[*) probe="${probe#\[}"; probe="${probe%%\]*}" ;; *) probe="${probe%%:*}" ;; esac
  case "$probe" in
    *:*) match="\"ip\": [ \"$(json_str "$probe")\" ]" ;;
    *[!0-9.]*) match="\"domain\": [ \"full:$(json_str "$probe")\" ]" ;;
    *) match="\"ip\": [ \"$(json_str "$probe")\" ]" ;;
  esac
  DIRECT_RULES="{ \"type\": \"field\", \"inboundTag\": [ $IN_TAGS ], $match, $TARGET },"
  [ -z "$DIRECT_DOMAINS" ] ||
    DIRECT_RULES="$DIRECT_RULES { \"type\": \"field\", \"inboundTag\": [ $IN_TAGS ], \"domain\": [ $DIRECT_DOMAINS ], \"outboundTag\": \"$DIRECT_TAG\" },"
  [ -z "$DIRECT_IPS" ] ||
    DIRECT_RULES="$DIRECT_RULES { \"type\": \"field\", \"inboundTag\": [ $IN_TAGS ], \"ip\": [ $DIRECT_IPS ], \"outboundTag\": \"$DIRECT_TAG\" },"
  # SOCKS5 clients may send an IP they resolved themselves: read the name from the traffic, only for
  # routing (the destination stays as the client asked).
  SOCKS_SNIFFING=',
      "sniffing": { "enabled": true, "destOverride": ["http","tls","quic"], "routeOnly": true }'
fi
if [ "$COUNT" -eq 1 ]; then
  ROUTING="\"routing\": { \"rules\": [ $DIRECT_RULES { \"type\": \"field\", \"inboundTag\": [ $IN_TAGS ], $TARGET } ] },"
  OBSERVATORY=""
else
  # fallbackTag is the first link, never "direct": with every link down, traffic fails instead of leaking.
  ROUTING="\"routing\": {
    \"rules\": [ $DIRECT_RULES { \"type\": \"field\", \"inboundTag\": [ $IN_TAGS ], $TARGET } ],
    \"balancers\": [ { \"tag\": \"links\", \"selector\": [ \"proxy-\" ], \"fallbackTag\": \"proxy-1\", \"strategy\": { \"type\": \"$FAILOVER_STRATEGY\" } } ]
  },"
  OBSERVATORY="\"observatory\": { \"subjectSelector\": [ \"proxy-\" ], \"probeUrl\": \"$(json_str "$PROBE_URL")\", \"probeInterval\": \"$PROBE_INTERVAL\", \"enableConcurrency\": true },"
fi

# ---- generate config.json ----
cat > "$CFG" <<EOF
{
  "log": { "loglevel": "${LOG_LEVEL}", "access": "${ACCESS_LOG}" },
  "inbounds": [
    {
      "tag": "http-in",
      "port": ${HTTP_LISTEN_PORT},
      "protocol": "http",
      "listen": "${LISTEN_ADDR}",
      "settings": ${HTTP_SETTINGS},
      "sniffing": { "enabled": true, "destOverride": ["http","tls"] }
    },
    {
      "tag": "socks-in",
      "port": ${SOCKS_LISTEN_PORT},
      "protocol": "socks",
      "listen": "${LISTEN_ADDR}",
      "settings": ${SOCKS_SETTINGS}${SOCKS_SNIFFING}
    }
  ],
  ${ROUTING}
  ${OBSERVATORY}
  "outbounds": [
${OUTBOUNDS}${DIRECT_OUTBOUND}    { "protocol": "freedom", "settings": {}, "tag": "direct" }
  ]
}
EOF

# ---- startup summary (no UUID, keys or password) ----
if [ "$COUNT" -eq 1 ]; then
  echo "VLESS-to-HTTP ${APP_VERSION:-dev}: 1 link, auth=${AUTH}, loglevel=${LOG_LEVEL}"
else
  echo "VLESS-to-HTTP ${APP_VERSION:-dev}: ${COUNT} links, failover=${FAILOVER_STRATEGY} (probe ${PROBE_URL} every ${PROBE_INTERVAL}), auth=${AUTH}, loglevel=${LOG_LEVEL}"
fi
printf '%s' "$SUMMARY"
[ "$DIRECT_COUNT" -eq 0 ] || echo "  direct (bypasses the tunnel, $DIRECT_VIA): $DIRECT_COUNT rule(s)"

# ---- optional: print the generated config with secrets masked ----
if [ "$PRINT_CONFIG" = 1 ]; then
  echo "===== GENERATED CONFIG (secrets masked) ====="
  sed -E 's/("(id|encryption|publicKey|shortId|pass|mldsa65Verify)": ")([^"\\]|\\.)+"/\1***"/g' "$CFG"
  echo "============================================="
fi

# ---- start Xray ----
exec "$XRAY_BIN" run -config "$CFG"
