# Interactive part of `bash setup.sh --configure`, sourced by setup.sh: asks for
# the address and ports, keeps them in .env and brings the host's Caddyfile in
# line. Uses log, warn, die, env_* and has_file from setup.sh.
# shellcheck shell=bash

CADDYFILE="${CADDYFILE:-/etc/caddy/Caddyfile}"
CADDY_EXAMPLE=deploy/caddy-hls.example
DNS_ELSEWHERE=0    # the domain does not lead to this server (yet)
LOCAL_CADDY=0      # Caddy runs on this host with $CADDYFILE
CADDY_CHANGE=none  # none | reload (everything is right already) | write
CADDY_FILES=()     # $CADDYFILE and the files its top-level imports lead to
declare -A CADDY_OLD=() # their content when the change was confirmed
declare -A CADDY_NEW=() # what to write instead; empty: delete the file
CADDY_CREATED=""   # the one of them that does not exist yet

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
#   first line|last line|global, site, snippet or import|addresses|upstream ports|has log|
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
        else if (T[1] == "import" && addr ~ /^import /) { printf "%d|%d|import|%s||0|%d\n", NR, NR, T[2], NR; addr = "" }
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

# Files on disk that a top-level import of the Caddyfile leads to.
caddy_import_files() {
  local pattern="$1"
  [[ "$pattern" == /* ]] || pattern="$(dirname "$CADDYFILE")/$pattern"
  # shellcheck disable=SC2016
  as_root bash -c 'IFS=; shopt -s nullglob; for f in $1; do [[ ! -f $f ]] || printf "%s\n" "$f"; done' _ "$pattern"
}

# Goes through the entries of one file and asks about each one that has to
# change; the result is in CADDY_NEW. Shares its variables with caddy_plan.
caddy_review() {
  local file="$1" old="${CADDY_OLD[$1]}" blocks start end kind addrs ports lead text address port
  local reason live haslog drop="" first="" last="" global_line="" filter="" new kept=""
  if ! blocks="$(caddy_blocks "$old")"; then
    warn "$file has a layout this script does not understand, so it stays as it is."
    return 0
  fi

  # fd 3, because the questions read from the terminal
  while IFS='|' read -r -u 3 start end kind addrs ports haslog lead; do
    [[ -n "$start" ]] || continue
    text="$(sed -n "${start},${end}p" <<< "$old")"
    if [[ "$kind" == global && "$file" == "$CADDYFILE" ]]; then
      global_line="$start"
      if [[ "$text" == *api/media/hls* ]]; then
        global_ok=1
        # An earlier example did this, for every site that uses this log.
        if [[ "$text" == *"request>headers delete"* && "$text" == *"resp_headers delete"* ]]; then
          echo
          log "The log filter for HLS addresses also drops the request and response headers of every other site from Caddy's log."
          log "That is not needed, because Caddy hides cookies and passwords itself."
          if confirm "Keep the headers in the log again?"; then
            drop+=" $(awk -v s="$start" -v e="$end" 'NR >= s && NR <= e && $1 ~ /^(request>headers|resp_headers)$/ && $2 == "delete" { print NR "-" NR }' <<< "$old" | paste -sd' ' -)"
          fi
        fi
      elif [[ "$haslog" == 1 ]]; then
        global_ok=2
      fi
    fi
    [[ "$kind" == site ]] || continue

    for address in $addrs; do
      address="${address,,}"; address="${address#https://}"; address="${address%/}"; address="${address%:443}"
      [[ "$address" == "${DOMAIN%:443}" ]] || continue
      if [[ "$own_done" == 1 ]]; then
        echo
        log "$file has a second entry for $DOMAIN; Caddy accepts only one:"
        sed -n "${lead},${end}p" <<< "$old"
        if confirm "Delete it?"; then drop+=" $lead-$end"; fi
        continue 2
      fi
      own_done=1; kept="$text"
      if [[ "$ports" != "$HTTP_PORT" ]] \
        || { [[ "$hls" == 1 ]] && ! [[ "$text" == *"header_up -Forwarded"* && "$text" == *"compression off"* ]]; }; then
        echo
        log "$file already has an entry for $DOMAIN that does not match this setup:"
        printf '%s\n' "$text"
        if ! confirm "Replace it with the entry for port $HTTP_PORT?"; then
          warn "Kept it; $DOMAIN may not reach this Neko correctly."
          continue 2
        fi
        first="$start"; last="$end"; kept="$(caddy_site)"
      fi
      if [[ "$file" == "$CADDYFILE" && -n "$site_file" ]]; then
        echo
        log "$DOMAIN is in $CADDYFILE itself, which has a folder for one file per site."
        if confirm "Move the entry to $site_file?"; then
          drop+=" $lead-$end"; first=""; last=""
          own_done=0; site="$kept"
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
    log "Possibly outdated entry in $file, $reason:"
    sed -n "${lead},${end}p" <<< "$old"
    if confirm "Delete it?"; then drop+=" $lead-$end"; fi
  done 3<<< "$blocks"

  # HLS addresses carry a session id and must not end up in Caddy's log.
  if [[ "$file" == "$CADDYFILE" && "$hls" == 1 ]]; then
    if [[ "$global_ok" == 0 ]]; then
      filter="$(caddy_log_filter)"
    elif [[ "$global_ok" == 2 ]]; then
      warn "$CADDYFILE has its own global log setting without the filter for HLS addresses; see $CADDY_EXAMPLE."
    fi
  fi

  new="$(SITE="$kept" FILTER="$filter" awk -v drops="$drop" -v global="$global_line" -v first="$first" -v last="$last" '
    BEGIN {
      n = split(drops, d, " ")
      for (i = 1; i <= n; i++) {
        split(d[i], r, "-")
        for (l = r[1]; l <= r[2]; l++) gone[l] = 1
        after[r[2] + 1] = 1
      }
    }
    NR in gone { next }
    (NR in after) && $0 == "" { next }
    first != "" && NR == first + 0 { print ENVIRON["SITE"] }
    first != "" && NR >= first + 0 && NR <= last + 0 { next }
    { print }
    global != "" && NR == global + 0 && ENVIRON["FILTER"] != "" { print ENVIRON["FILTER"] }
  ' <<< "$old")"
  [[ -z "$filter" || -n "$global_line" ]] || new="{"$'\n'"$filter"$'\n'"}"$'\n\n'"$new"
  # Nothing but comments left: the file goes with its last entry.
  if [[ -n "$drop" && "$file" != "$CADDYFILE" ]] && ! grep -qE '^[[:space:]]*[^#[:space:]]' <<< "$new"; then
    new=""
  fi
  CADDY_NEW[$file]="$new"
}

# Lets Caddy read the planned files before anything is written. They lie next
# to the originals, because imports are relative to the file. `adapt` instead
# of `validate`: the latter opens log files as root, which the caddy user could
# not write to afterwards.
caddy_check() {
  local file copy main row kind pattern listed message result=0
  local -A copies=()
  local -a lines
  for file in "${CADDY_FILES[@]:1}"; do
    [[ -n "${CADDY_NEW[$file]}" && "${CADDY_NEW[$file]}" != "${CADDY_OLD[$file]}" ]] || continue
    copies[$file]="$(as_root mktemp "$(dirname "$file")/.neko-setup.XXXXXX")"
    as_root tee "${copies[$file]}" <<< "${CADDY_NEW[$file]}" >/dev/null
  done
  # Name each imported file, so that Caddy reads the copies.
  mapfile -t lines <<< "${CADDY_NEW[$CADDYFILE]}"
  while IFS='|' read -r row _ kind pattern _; do
    [[ "$kind" == import ]] || continue
    listed="$(caddy_import_files "$pattern")"
    [[ -z "$CADDY_CREATED" || "$pattern" != "$site_pattern" ]] || listed+=$'\n'"$CADDY_CREATED"
    [[ -n "$listed" ]] || continue
    lines[row - 1]=""
    while IFS= read -r file; do
      if [[ -n "$file" && -n "${CADDY_NEW[$file]}" ]]; then
        lines[row - 1]+="import \"${copies[$file]:-$file}\""$'\n'
      fi
    done <<< "$listed"
  done <<< "$(caddy_blocks "${CADDY_NEW[$CADDYFILE]}")"
  main="$(as_root mktemp "$(dirname "$CADDYFILE")/.neko-setup.XXXXXX")"
  printf '%s\n' "${lines[@]}" | as_root tee "$main" >/dev/null
  message="$(as_root caddy adapt --config "$main" --adapter caddyfile 2>&1 >/dev/null)" || result=1
  as_root rm -f "$main" "${copies[@]}"
  [[ "$result" == 0 ]] && return 0
  message="${message//$main/$CADDYFILE}"
  for copy in "${!copies[@]}"; do message="${message//${copies[$copy]}/$copy}"; done
  die "Caddy rejects the new configuration, so nothing was changed there:
    $message"
}

# Works out the new Caddy files, asks about every existing entry they would
# touch and shows the difference. Writes nothing yet.
caddy_plan() {
  local tcp_ports blocks kind pattern file hls=0 changed=0
  local own_done=0 global_ok=0 site="" site_file="" site_pattern="" # see caddy_review

  CADDY_UPSTREAM="127.0.0.1:$HTTP_PORT"
  case "$HTTP_BIND" in 127.0.0.1 | localhost | 0.0.0.0) ;; *) CADDY_UPSTREAM="$HTTP_BIND:$HTTP_PORT" ;; esac
  if has_file docker-compose.hls.yaml; then hls=1; fi

  if [[ "$LOCAL_CADDY" == 0 ]]; then
    warn "No Caddy with $CADDYFILE on this host, so the reverse proxy stays as it is."
    warn "Caddy (https://caddyserver.com/docs/install) needs this entry; see also $CADDY_EXAMPLE:"
    caddy_site
    return 0
  fi

  CADDY_FILES=("$CADDYFILE")
  CADDY_OLD[$CADDYFILE]="$(as_root cat "$CADDYFILE")"
  if ! blocks="$(caddy_blocks "${CADDY_OLD[$CADDYFILE]}")"; then
    warn "$CADDYFILE has a layout this script does not understand, so it stays as it is. It needs this entry:"
    caddy_site
    return 0
  fi
  tcp_ports="$(listening_ports t)"

  while IFS='|' read -r _ _ kind pattern _; do
    [[ "$kind" == import ]] || continue
    while IFS= read -r file; do
      [[ -n "$file" && -z "${CADDY_OLD[$file]+x}" ]] || continue
      CADDY_FILES+=("$file")
      CADDY_OLD[$file]="$(as_root cat "$file")"
      CADDY_NEW[$file]="${CADDY_OLD[$file]}"
    done <<< "$(caddy_import_files "$pattern")"
    # `import sites/*.caddy`: this server keeps one file per site.
    if [[ -z "$site_file" && "$pattern" =~ ^([^][*?{]*/)?\*(\.[A-Za-z0-9._-]+)$ ]]; then
      file="${BASH_REMATCH[1]}${DOMAIN%:*}${BASH_REMATCH[2]}"
      [[ "$file" == /* ]] || file="$(dirname "$CADDYFILE")/$file"
      if as_root test -d "$(dirname "$file")"; then site_file="$file"; site_pattern="$pattern"; fi
    fi
  done <<< "$blocks"

  for file in "${CADDY_FILES[@]:1}" "$CADDYFILE"; do caddy_review "$file"; done

  if [[ "$own_done" == 0 ]]; then
    site="${site:-$(caddy_site)}"
    file="${site_file:-$CADDYFILE}"
    if [[ -z "${CADDY_OLD[$file]+x}" ]]; then
      CADDY_FILES+=("$file")
      CADDY_OLD[$file]=""; CADDY_NEW[$file]=""; CADDY_CREATED="$file"
    fi
    CADDY_NEW[$file]+="${CADDY_NEW[$file]:+$'\n\n'}$site"
  fi

  for file in "${CADDY_FILES[@]}"; do
    [[ "${CADDY_NEW[$file]}" == "${CADDY_OLD[$file]}" ]] || changed=1
  done
  if [[ "$changed" == 0 ]]; then
    CADDY_CHANGE=reload
    log "$CADDYFILE needs no change."
    return 0
  fi
  caddy_check

  for file in "${CADDY_FILES[@]}"; do
    [[ "${CADDY_NEW[$file]}" != "${CADDY_OLD[$file]}" ]] || continue
    echo
    if [[ "$file" == "$CADDY_CREATED" ]]; then log "New file $file:"
    elif [[ -z "${CADDY_NEW[$file]}" ]]; then log "File to delete, $file:"
    else log "Planned change to $file:"; fi
    diff -u <(printf '%s' "${CADDY_OLD[$file]:+${CADDY_OLD[$file]}$'\n'}") \
      <(printf '%s' "${CADDY_NEW[$file]:+${CADDY_NEW[$file]}$'\n'}") | tail -n +3 || true
  done
  if confirm "Apply this once Neko has started? Backups are kept."; then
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

caddy_restore() {
  local file
  for file in "${CADDY_FILES[@]}"; do
    if [[ "$file" == "$CADDY_CREATED" ]]; then
      as_root rm -f "$file"
    elif [[ "${CADDY_NEW[$file]}" != "${CADDY_OLD[$file]}" ]]; then
      # the backup also brings back owner and mode of a deleted file
      as_root cp -p "$1/$(basename "$file")$2" "$file"
    fi
  done
}

caddy_apply() {
  local file dir suffix failed=0
  [[ "$CADDY_CHANGE" != none ]] || return 0
  if [[ "$CADDY_CHANGE" == reload ]]; then
    caddy_reload || die "Caddy could not load $CADDYFILE; see 'journalctl -u caddy'."
    log "Reloaded Caddy"
    return 0
  fi

  for file in "${CADDY_FILES[@]}"; do
    if [[ "$file" == "$CADDY_CREATED" ]]; then
      ! as_root test -e "$file"
    else
      [[ "$(as_root cat "$file")" == "${CADDY_OLD[$file]}" ]]
    fi || die "$file was changed in the meantime, so Caddy was not touched; run 'bash setup.sh --configure --no-build' again."
  done
  # All backups next to the Caddyfile: a copy in the sites folder could be
  # picked up by the import.
  dir="$(dirname "$CADDYFILE")"
  suffix=".bak-$(date +%Y%m%d-%H%M%S)"
  for file in "${CADDY_FILES[@]}"; do
    [[ "$file" != "$CADDY_CREATED" && "${CADDY_NEW[$file]}" != "${CADDY_OLD[$file]}" ]] || continue
    as_root cp -p "$file" "$dir/$(basename "$file")$suffix"
  done

  for file in "${CADDY_FILES[@]}"; do
    [[ "${CADDY_NEW[$file]}" != "${CADDY_OLD[$file]}" ]] || continue
    if [[ -z "${CADDY_NEW[$file]}" ]]; then
      as_root rm -f "$file"
    else
      # a new file gets owner and mode of the Caddyfile, so Caddy can read it
      { [[ "$file" != "$CADDY_CREATED" ]] || as_root cp -p "$CADDYFILE" "$file"; } \
        && as_root tee "$file" <<< "${CADDY_NEW[$file]}" >/dev/null
    fi || { failed=1; break; }
  done
  if [[ "$failed" == 1 ]] || ! caddy_reload; then
    caddy_restore "$dir" "$suffix"
    caddy_reload || true
    die "Caddy could not load the new configuration; the previous files are back. See 'journalctl -u caddy'."
  fi
  log "Updated the Caddy configuration and reloaded Caddy (backups: $dir/*$suffix)"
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
