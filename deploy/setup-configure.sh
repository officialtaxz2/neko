# Interactive part of `bash setup.sh --configure`, sourced by setup.sh: asks for
# the address and ports, keeps them in .env and brings the host's Caddyfile in
# line. Uses log, warn, die, env_* and has_file from setup.sh.
# shellcheck shell=bash

CADDYFILE="${CADDYFILE:-/etc/caddy/Caddyfile}"
CADDY_EXAMPLE=deploy/caddy-hls.example
DNS_ELSEWHERE=0    # the domain does not lead to this server (yet)
LOCAL_CADDY=0      # Caddy runs on this host with $CADDYFILE
CADDY_CHANGE=none  # none | reload (file is right already) | write
CADDY_OLD=""       # $CADDYFILE as it was when the change was confirmed
CADDY_NEW=""       # what to write instead

as_root() { if [[ "$EUID" == 0 ]]; then "$@"; else sudo "$@"; fi; }

# ask VARIABLE "Question" DEFAULT
ask() {
  local reply
  read -r -p "  $2${3:+ [$3]}: " reply || die "Aborted."
  printf -v "$1" '%s' "${reply:-$3}"
}

# Enter means no: these questions change or delete existing Caddy entries.
confirm() {
  local reply
  read -r -p "  $1 [y/N]: " reply || die "Aborted."
  [[ "$reply" =~ ^[YyJj] ]]
}

valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (($1 <= 65535)); }

# Local ports in use, one per line. listening_ports t|u
listening_ports() { ss -Hln"$1" | awk '{ n = split($4, a, ":"); print a[n] }' | sort -nu; }

port_owner() {
  local name
  name="$(docker ps --filter "publish=$1" --format '{{.Names}}' | head -n 1)"
  printf '%s' "${name:-another program}"
}

# Does one of these addresses or hostnames lead to this server?
is_this_server() {
  local ip
  for ip in $(getent ahosts "$1" | awk '{ print $1 }' | sort -u); do
    grep -qxF -- "$ip" <<< "$local_ips" && return 0
  done
  return 1
}

check_dns() {
  local host="${1%%:*}" ips
  ips="$(getent ahosts "$host" | awk '{ print $1 }' | sort -u | paste -sd' ' - || true)"
  if [[ -z "$ips" ]]; then
    warn "$host has no DNS record yet. Caddy gets no certificate until it points to this server."
  elif ! is_this_server "$host"; then
    DNS_ELSEWHERE=1
    warn "$host points to $ips, not to this server (${server_ip:-address unknown})."
    warn "Update the DNS record after a move. Behind a CDN or NAT this is expected."
  fi
}

# Asks for everything that depends on the server and saves it to .env.
configure_questions() {
  local cid origin port epr low high used nat="" new_nat="" tcp_ports udp_ports
  local own_low=0 own_high=0 server_ip local_ips

  [[ -t 0 ]] || die "--configure asks questions and needs a terminal."
  command -v ss >/dev/null 2>&1 || die "--configure needs 'ss' (package iproute2)."
  command -v caddy >/dev/null 2>&1 && [[ -f "$CADDYFILE" ]] && LOCAL_CADDY=1

  local_ips="$(ip -o addr show | awk '{ sub("/.*", "", $4); print $4 }')"
  server_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' || true)"
  tcp_ports="$(listening_ports t)"
  udp_ports="$(listening_ports u)"

  # Ports this Neko holds itself are not taken. Only the base file is read:
  # the HLS overlay is not valid before its address is set.
  RUNNING_PORT="$(docker compose -f docker-compose.yaml port neko 8080 2>/dev/null | sed 's/.*://' || true)"
  cid="$(docker compose -f docker-compose.yaml ps -q neko 2>/dev/null | head -n 1 || true)"
  if [[ -n "$cid" ]]; then
    epr="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" | sed -n 's/^NEKO_WEBRTC_EPR=//p')"
    [[ "$epr" =~ ^([0-9]+)-([0-9]+)$ ]] && own_low="${BASH_REMATCH[1]}" own_high="${BASH_REMATCH[2]}"
  fi

  log "Settings for this server; Enter keeps the value in brackets."

  origin="$(env_get NEKO_MEDIA_HLS_ALLOWED_ORIGINS .env)"
  while :; do
    ask DOMAIN "Public domain, e.g. neko.example.com" "${origin#https://}"
    DOMAIN="${DOMAIN,,}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%/}"
    [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z0-9-]*[a-z0-9](:[0-9]+)?$ ]] && break
    warn "'$DOMAIN' is not a domain name (no http://, no path)."
  done
  check_dns "$DOMAIN"

  port="$(env_get NEKO_HTTP_PORT .env)"
  while :; do
    ask port "Local HTTP port, which Caddy forwards to" "${port:-8082}"
    if ! valid_port "$port"; then
      warn "'$port' is not a port number."; port=""
    elif [[ "$port" != "$RUNNING_PORT" ]] && grep -qx "$port" <<< "$tcp_ports"; then
      warn "Port $port is already used by $(port_owner "$port")."
    else
      break
    fi
  done

  epr="$(env_get NEKO_WEBRTC_EPR .env)"
  while :; do
    ask epr "UDP port range for the video (WebRTC)" "${epr:-51000-51100}"
    low="${epr%-*}"; high="${epr#*-}"
    if [[ "$epr" != *-* ]] || ! valid_port "$low" || ! valid_port "$high" || ((low > high)); then
      warn "'$epr' is not a port range like 51000-51100."; epr=""
      continue
    fi
    used="$(awk -v l="$low" -v h="$high" -v ol="$own_low" -v oh="$own_high" \
      '$1 >= l && $1 <= h && !($1 >= ol && $1 <= oh) { print; exit }' <<< "$udp_ports")"
    [[ -z "$used" ]] && break
    warn "UDP port $used in that range is already used by $(port_owner "$used/udp")."
  done

  # Only matters where docker-compose.yaml passes it on; otherwise Neko finds
  # its address itself.
  nat="$(docker compose -f docker-compose.yaml config 2>/dev/null \
    | sed -n 's/^ *NEKO_WEBRTC_NAT1TO1: *//p' | tr -d "\"'" | head -n 1 || true)"
  if [[ -n "$nat" ]]; then
    is_this_server "$nat" \
      || warn "NEKO_WEBRTC_NAT1TO1 is '$nat', this server is ${server_ip:-unknown}. With the old server's address the video stays black."
    if [[ "$nat" == "$(env_get NEKO_WEBRTC_NAT1TO1 .env)" ]]; then
      while :; do
        ask new_nat "Public address for the video (NEKO_WEBRTC_NAT1TO1)" "$nat"
        [[ "$new_nat" =~ ^[A-Za-z0-9.:\ -]+$ ]] && break
        warn "'$new_nat' is not an address."
      done
    else
      warn "It is written directly in docker-compose.yaml; change it there if it is wrong."
    fi
  fi

  env_set NEKO_MEDIA_HLS_ALLOWED_ORIGINS "https://$DOMAIN"
  env_set NEKO_HTTP_PORT "$port"
  env_set NEKO_WEBRTC_EPR "$epr"
  [[ -z "$new_nat" ]] || env_set NEKO_WEBRTC_NAT1TO1 "$new_nat"
  log "Saved to .env: https://$DOMAIN, port $port, UDP $epr${new_nat:+, address $new_nat}"
}

# --------------------------------------------------------------------
# Caddyfile

# Top-level blocks of a Caddyfile, one per line:
#   first line|last line|global, site or snippet|addresses|upstream ports|has log|
#   first line of the comment directly above, or first line
# Ports are those of reverse_proxy on this host; "other" stands for any other
# upstream. Fails on a layout it does not understand.
caddy_blocks() {
  awk '
    function fail() { bad = 1; exit 1 }
    function upstreams(i, t) {
      for (i = 2; i <= n; i++) {
        t = T[i]
        if (t == "{" || t ~ /^[\/@*]/) continue
        sub(/^(https?|h2c):\/\//, "", t)
        if (t ~ /^(127\.0\.0\.1|localhost|\[::1\]|0\.0\.0\.0)?:[0-9]+$/) { sub(/.*:/, "", t); ports = ports " " t }
        else ports = ports " other"
      }
    }
    function handle(i) {
      if (T[1] == "}") {
        if (--depth < 0) fail()
        if (depth == 0) {
          printf "%d|%d|%s|%s|%s|%d|%d\n", start, NR, kind, addr, substr(ports, 2), haslog, lead
          addr = ""; ports = ""; haslog = 0
        }
        return
      }
      if (depth == 0) {
        if (addr == "") { start = first; lead = comment ? comment : first }
        comment = 0
        for (i = 1; i <= n; i++) {
          if (i == n && T[i] == "{") break
          t = T[i]; gsub(/,/, " ", t); addr = addr (addr == "" ? "" : " ") t
        }
        if (T[n] == "{") { depth = 1; kind = addr == "" ? "global" : (addr ~ /^&?\(/ ? "snippet" : "site") }
        else if (T[1] == "import" && addr ~ /^import /) addr = ""
        else if (T[n] !~ /,$/) fail()
        return
      }
      if (T[1] == "reverse_proxy" || T[1] == "to") upstreams()
      if (T[1] == "php_fastcgi" || T[1] == "dynamic") ports = ports " other"
      if (T[1] == "log" && depth == 1) haslog = 1
      if (T[n] == "{") depth++
    }
    {
      gsub(/\r/, "")
      if (heredoc != "") {
        if ($1 == heredoc) heredoc = ""
        next
      }
      L = length($0); i = 1
      while (i <= L) {
        c = substr($0, i, 1)
        if (q != "") {
          if (c == "\\" && q == "\"") { tok = tok substr($0, i, 2); i += 2; continue }
          if (c == q) { q = ""; T[++n] = tok == "{" || tok == "}" ? "quoted brace" : tok } else tok = tok c
          i++; continue
        }
        if (c == " " || c == "\t") { i++; continue }
        if (c == "#") break
        if (n == 0) first = NR
        if (c == "\"" || c == "`") { q = c; tok = ""; i++; continue }
        tok = ""
        while (i <= L && (c = substr($0, i, 1)) != " " && c != "\t") { tok = tok c; i++ }
        T[++n] = tok
      }
      if (q != "") next
      if (n == 0 && depth == 0) comment = $0 ~ /#/ ? (comment ? comment : NR) : 0
      if (n > 0) {
        if (T[n] ~ /^<<[A-Za-z0-9_-]+$/) heredoc = substr(T[n], 3)
        handle()
      }
      n = 0
    }
    END { if (bad || depth != 0 || q != "" || heredoc != "" || addr != "") exit 1 }
  ' <<< "$1"
}

# The site block of the example, for this address and port.
caddy_site() {
  sed -n '/^neko\.example {/,/^}/p' "$CADDY_EXAMPLE" \
    | sed -e "s/^neko\.example /$DOMAIN /" -e "s/127\.0\.0\.1:8082/$CADDY_UPSTREAM/"
}

# The global options of the example without the braces around them.
caddy_log_filter() { sed -n '/^{$/,/^}$/p' "$CADDY_EXAMPLE" | sed '1d;$d'; }

# Works out the new Caddyfile, asks about every existing entry it would touch
# and shows the difference. Writes nothing yet.
caddy_plan() {
  local blocks tcp_ports hls=0 start end kind addrs ports haslog lead text reason
  local address port live first_line="" last_line="" own_ok=0 global_line="" global_ok=0 message
  local -a drop=()
  local filter="" site="" check

  CADDY_UPSTREAM="127.0.0.1:$HTTP_PORT"
  case "$HTTP_BIND" in 127.0.0.1 | localhost | 0.0.0.0) ;; *) CADDY_UPSTREAM="$HTTP_BIND:$HTTP_PORT" ;; esac
  has_file docker-compose.hls.yaml && hls=1

  if [[ "$LOCAL_CADDY" == 0 ]]; then
    warn "No Caddy with $CADDYFILE on this host, so the reverse proxy stays as it is."
    warn "Caddy (https://caddyserver.com/docs/install) needs this entry; see also $CADDY_EXAMPLE:"
    caddy_site
    return 0
  fi

  CADDY_OLD="$(as_root cat "$CADDYFILE")"
  if ! blocks="$(caddy_blocks "$CADDY_OLD")"; then
    warn "$CADDYFILE has a layout this script does not understand, so it stays as it is. It needs this entry:"
    caddy_site
    return 0
  fi
  tcp_ports="$(listening_ports t)"

  # fd 3, because the questions read from the terminal
  while IFS='|' read -r -u 3 start end kind addrs ports haslog lead; do
    [[ -n "$start" ]] || continue
    text="$(sed -n "${start},${end}p" <<< "$CADDY_OLD")"
    if [[ "$kind" == global ]]; then
      global_line="$start"
      [[ "$text" == *api/media/hls* ]] && global_ok=1
      [[ "$global_ok" == 0 && "$haslog" == 1 ]] && global_ok=2
      continue
    fi
    [[ "$kind" == site ]] || continue

    for address in $addrs; do
      address="${address,,}"; address="${address#https://}"; address="${address%/}"; address="${address%:443}"
      [[ "$address" == "${DOMAIN%:443}" ]] || continue
      if [[ "$ports" == "$HTTP_PORT" ]] \
        && { [[ "$hls" == 0 ]] || [[ "$text" == *"header_up -Forwarded"* && "$text" == *"compression off"* ]]; }; then
        own_ok=1
      else
        echo
        log "Caddy already has an entry for $DOMAIN that does not match this setup:"
        printf '%s\n' "$text"
        if confirm "Replace it with the entry for port $HTTP_PORT?"; then
          first_line="$start"; last_line="$end"
        else
          own_ok=1
          warn "Kept it; $DOMAIN may not reach this Neko correctly."
        fi
      fi
      continue 2
    done

    # Entries for another domain: outdated when they lead to this Neko or to
    # a port nobody listens on. Anything with a live target stays.
    reason=""; live=0
    for port in $ports; do
      if [[ "$port" == "$HTTP_PORT" || "$port" == "$RUNNING_PORT" ]]; then
        reason="it also points to this Neko (port $port)"
      elif [[ "$port" == other ]] || grep -qx "$port" <<< "$tcp_ports"; then
        live=1
      else
        reason="${reason:-nothing is listening on port $port right now}"
      fi
    done
    [[ -n "$reason" && "$live" == 0 ]] || continue
    echo
    log "Possibly outdated Caddy entry, $reason:"
    sed -n "${lead},${end}p" <<< "$CADDY_OLD"
    if confirm "Delete it?"; then drop+=("$lead-$end"); fi
  done 3<<< "$blocks"

  [[ "$own_ok" == 1 ]] || site="$(caddy_site)"
  # HLS addresses carry a session id and must not end up in Caddy's log.
  if [[ "$hls" == 1 && "$global_ok" == 0 ]]; then
    filter="$(caddy_log_filter)"
    [[ -n "$global_line" ]] || filter="{"$'\n'"$filter"$'\n'"}"$'\n'
  elif [[ "$hls" == 1 && "$global_ok" == 2 ]]; then
    warn "$CADDYFILE has its own global log setting without the filter for HLS addresses; see $CADDY_EXAMPLE."
  fi

  CADDY_NEW="$(SITE="$site" FILTER="$filter" awk -v drops="${drop[*]}" -v global="$global_line" \
    -v first="$first_line" -v last="$last_line" '
    BEGIN {
      n = split(drops, d, " ")
      for (i = 1; i <= n; i++) { split(d[i], r, "-"); for (l = r[1]; l <= r[2]; l++) gone[l] = 1; after[r[2] + 1] = 1 }
      if (ENVIRON["FILTER"] != "" && global == "") print ENVIRON["FILTER"]
    }
    NR in gone { next }
    (NR in after) && $0 == "" { next }
    first != "" && NR == first + 0 { print ENVIRON["SITE"] }
    first != "" && NR >= first + 0 && NR <= last + 0 { next }
    { print; blank = $0 == "" }
    global != "" && NR == global + 0 && ENVIRON["FILTER"] != "" { print ENVIRON["FILTER"] }
    END { if (ENVIRON["SITE"] != "" && first == "") print (blank ? "" : "\n") ENVIRON["SITE"] }
  ' <<< "$CADDY_OLD")"

  if [[ "$CADDY_NEW" == "$CADDY_OLD" ]]; then
    CADDY_CHANGE=reload
    log "$CADDYFILE needs no change."
    return 0
  fi

  # Next to the original, because imports are relative to the file. `adapt`
  # instead of `validate`: the latter opens log files as root, which the caddy
  # user could not write to afterwards.
  check="$(as_root mktemp "$(dirname "$CADDYFILE")/.Caddyfile.setup.XXXXXX")"
  as_root tee "$check" <<< "$CADDY_NEW" >/dev/null
  if ! message="$(as_root caddy adapt --config "$check" --adapter caddyfile 2>&1 >/dev/null)"; then
    as_root rm -f "$check"
    die "Caddy rejects the new configuration, so $CADDYFILE was not touched:
    ${message//$check/$CADDYFILE}
    If it calls the site ambiguous, $DOMAIN is also defined in an imported file."
  fi
  as_root rm -f "$check"

  echo
  log "Planned change to $CADDYFILE:"
  diff -u <(printf '%s\n' "$CADDY_OLD") <(printf '%s\n' "$CADDY_NEW") | tail -n +3 || true
  if confirm "Apply it once Neko has started? A backup is kept."; then
    CADDY_CHANGE="write"
  else
    warn "Caddy stays as it is."
  fi
}

caddy_reload() {
  if systemctl cat caddy.service >/dev/null 2>&1; then
    as_root systemctl reload-or-restart caddy
  else
    as_root caddy reload --config "$CADDYFILE" --adapter caddyfile
  fi
}

caddy_apply() {
  local backup
  [[ "$CADDY_CHANGE" != none ]] || return 0
  if [[ "$CADDY_CHANGE" == reload ]]; then
    caddy_reload || die "Caddy could not load $CADDYFILE; see 'journalctl -u caddy'."
    log "Reloaded Caddy"
    return 0
  fi
  [[ "$(as_root cat "$CADDYFILE")" == "$CADDY_OLD" ]] \
    || die "$CADDYFILE was changed in the meantime and was not touched; run 'bash setup.sh --configure --no-build' again."
  backup="$CADDYFILE.bak-$(date +%Y%m%d-%H%M%S)"
  as_root cp -p "$CADDYFILE" "$backup"
  as_root tee "$CADDYFILE" <<< "$CADDY_NEW" >/dev/null
  if ! caddy_reload; then
    as_root tee "$CADDYFILE" <<< "$CADDY_OLD" >/dev/null
    caddy_reload || true
    die "Caddy could not load the new configuration; the previous $CADDYFILE is back. See 'journalctl -u caddy'."
  fi
  log "Updated $CADDYFILE and reloaded Caddy (backup: $backup)"
}

# The way a visitor takes: DNS, certificate, reverse proxy, Neko.
check_public() {
  local url="https://$DOMAIN" i output reached=0
  log "Checking $url (a new certificate can take a minute)"
  for ((i = 0; i < 12; i++)); do
    if output="$(curl -fsS --max-time 5 "$url/health" 2>&1)" && [[ "$output" == true ]]; then
      reached=1
      break
    fi
    sleep 5
  done
  [[ "$reached" == 1 ]] || die "Neko runs, but $url does not reach it: ${output:0:200}
    Check the DNS record, TCP ports 80 and 443 in the firewall and 'journalctl -u caddy'."
  if [[ "$DNS_ELSEWHERE" == 1 ]]; then
    warn "A Neko answers at $url, but the domain points to another address (see above)."
    warn "Without a CDN or NAT that is still the other server, so this check says nothing about this one."
    return 0
  fi
  log "$url reaches a Neko"

  has_file docker-compose.hls.yaml && command -v python3 >/dev/null 2>&1 || return 0
  if output="$(NEKO_PUBLIC_BASE_URL="$url" NEKO_PUBLIC_ORIGIN="$url" python3 deploy/check-hls-http.py enabled 2>&1)"; then
    log "HLS through the proxy: $(tail -n 1 <<< "$output")"
  else
    printf '%s\n' "$output" >&2
    die "HLS does not work through $url. Either it leads to another Neko, or the
    proxy settings differ from $CADDY_EXAMPLE."
  fi
}
