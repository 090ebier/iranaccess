#!/bin/bash
# ============================================================
# Smart Server Auto Tuner v7.0 (PHP + LiteSpeed + Database)
# Based on: Smart PHP Auto Tuner v6.0 by Abolfazl Erfani
#
# Features:
#  - Stack detection (panel, web servers, PHP handler, DB, cache
#    services, other RAM-hungry services, cgroup/VM limits)
#  - Resource plan: RAM is split between web/PHP and DB after
#    reserving OS + other services
#  - PHP tuning  (Auto / Profile / Custom)  -> php.ini
#  - LiteSpeed Enterprise tuning            -> httpd_config.xml
#    (values are only RAISED, never lowered)
#  - MariaDB / MySQL tuning                 -> managed block in my.cnf
#  - --dry-run shows a diff for every file and changes nothing
#  - Per-component backup + rollback, Backup Manager
# ============================================================

set -uo pipefail
shopt -s nullglob

# --- Colors & symbols ---
GREEN="\e[32m"; RED="\e[31m"; YELLOW="\e[33m"; CYAN="\e[36m"; RESET="\e[0m"
OK="${GREEN}✓${RESET}"
FAIL="${RED}✗${RESET}"
WARN="${YELLOW}⚠️${RESET}"
SEP="-------------------------------------------"

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    -n|--dry-run) DRY_RUN=1 ;;
    -h|--help)
      echo "Usage: $0 [--dry-run]"
      echo "  --dry-run   Show a diff for every config file, change nothing"
      exit 0 ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo -e "${FAIL} Please run as root."
  exit 1
fi

# ============================================================
# Generic helpers
# ============================================================
have()        { command -v "$1" >/dev/null 2>&1; }
svc_on()      { systemctl is-active --quiet "$1" 2>/dev/null; }
unit_exists() { systemctl cat "$1" >/dev/null 2>&1; }
info()        { echo -e "${CYAN}$*${RESET}"; }
ok()          { echo -e "${OK} $*"; }
warn()        { echo -e "${WARN} $*"; }
fail()        { echo -e "${FAIL} $*"; }
row()         { printf "  %-22s ${CYAN}%s${RESET}\n" "$1" "$2"; }

clamp() { local v=$1 lo=$2 hi=$3; (( v < lo )) && v=$lo; (( v > hi )) && v=$hi; echo "$v"; }

# "768M" / "2G" / "512K" / "1048576" -> integer MB
to_mb() {
  local s="${1^^}" n u
  n="${s//[^0-9]/}"; u="${s//[0-9]/}"; u="${u:0:1}"; n=${n:-0}
  case "$u" in
    G) echo $(( n * 1024 )) ;;
    K) echo $(( n / 1024 )) ;;
    M) echo "$n" ;;
    *) if (( n > 100000 )); then echo $(( n / 1048576 )); else echo "$n"; fi ;;
  esac
}

# ver_ge A B  -> true if version A >= version B
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

confirm() {      # default YES
  local a; read -r -p "$1 [Y/n]: " a
  [[ "${a:-Y}" =~ ^[Yy] ]]
}
confirm_no() {   # default NO
  local a; read -r -p "$1 [y/N]: " a
  [[ "${a:-N}" =~ ^[Yy] ]]
}

normalize_ver() {
  local v="$1"
  v="${v,,}"; v="${v//php/}"; v="${v//./}"; v="${v//[^0-9]/}"
  echo "$v"
}

# ============================================================
# Backup / edit helpers (all edits go through EDIT_FILE)
# ============================================================
declare -a BACKUPS=()      # entries: component|original|backup
EDIT_FILE=""

make_backup() {  # component file
  local comp="$1" f="$2" b
  b="${f}.backup-$(date +%F-%H%M%S)"
  if ! cp -p "$f" "$b"; then fail "Backup failed for $f"; return 1; fi
  BACKUPS+=("$comp|$f|$b")
  echo -e "${YELLOW}Backup created:${RESET} $b"
  return 0
}

rollback_component() {
  local comp="$1" e c o b
  for e in "${BACKUPS[@]:-}"; do
    [ -n "$e" ] || continue
    IFS='|' read -r c o b <<<"$e"
    [ "$c" = "$comp" ] || continue
    if cp -p "$b" "$o"; then echo -e "${YELLOW}↩ Restored:${RESET} $o"; fi
  done
}

begin_edit() {   # component file
  local comp="$1" f="$2"
  if (( DRY_RUN )); then
    EDIT_FILE=$(mktemp) || return 1
    if [ -f "$f" ]; then cp "$f" "$EDIT_FILE"; else : > "$EDIT_FILE"; fi
  else
    if [ -f "$f" ]; then make_backup "$comp" "$f" || return 1; else : > "$f"; fi
    EDIT_FILE="$f"
  fi
  return 0
}

end_edit() {     # original file
  if (( DRY_RUN )); then
    diff -u "$1" "$EDIT_FILE" 2>/dev/null | sed 's/^/    /' || true
    rm -f "$EDIT_FILE"
  fi
  return 0
}

# php.ini style "key = value": replace, un-comment, or append
set_ini() {      # key value
  local key="$1" val="$2" esc
  esc="${key//./\\.}"
  if grep -qE "^[[:space:]]*${esc}[[:space:]]*=" "$EDIT_FILE"; then
    sed -i --follow-symlinks -E "s|^[[:space:]]*${esc}[[:space:]]*=.*|${key} = ${val}|" "$EDIT_FILE"
  elif grep -qE "^[[:space:]]*;[[:space:]]*${esc}[[:space:]]*=" "$EDIT_FILE"; then
    sed -i --follow-symlinks -E "0,/^[[:space:]]*;[[:space:]]*${esc}[[:space:]]*=.*/s||${key} = ${val}|" "$EDIT_FILE"
  else
    echo "${key} = ${val}" >> "$EDIT_FILE"
  fi
}

# LiteSpeed XML: raise <tag>value</tag> only if the current value is lower.
#   scope  = tuning (inside <tuning>..</tuning>) | all (whole file)
#   insert = 1 -> add the tag to <tuning> if it does not exist
xml_raise() {    # file tag target scope insert
  local f="$1" tag="$2" target="$3" scope="$4" ins="$5" tmp
  tmp=$(mktemp) || return 1
  awk -v tag="$tag" -v target="$target" -v scope="$scope" -v ins="$ins" '
    function tob(s,   n, u, m) {
      if (!match(s, /^[0-9]+/)) return -1
      n = substr(s, 1, RLENGTH) + 0
      u = toupper(substr(s, RLENGTH + 1, 1))
      m = 1
      if (u == "K") m = 1024; else if (u == "M") m = 1048576; else if (u == "G") m = 1073741824
      return n * m
    }
    BEGIN { intun = 0; found = 0; op = "<" tag ">"; cl = "</" tag ">" }
    {
      line = $0
      if (line ~ /<tuning>/) intun = 1
      if (scope == "all" || intun) {
        p = index(line, op)
        if (p > 0) {
          q = index(line, cl)
          if (q > p) {
            found = 1
            cur = substr(line, p + length(op), q - p - length(op))
            if (tob(cur) >= 0 && tob(target) > tob(cur)) {
              line = substr(line, 1, p - 1) op target cl substr(line, q + length(cl))
              printf "    %s: %s -> %s\n", tag, cur, target > "/dev/stderr"
            }
          }
        }
      }
      if (intun && line ~ /<\/tuning>/) {
        if (!found && ins == "1" && scope == "tuning") {
          match(line, /^[ \t]*/); ind = substr(line, 1, RLENGTH)
          print ind "  " op target cl
          printf "    %s: (added) %s\n", tag, target > "/dev/stderr"
        }
        intun = 0
      }
      print line
    }' "$f" > "$tmp" && cat "$tmp" > "$f"
  rm -f "$tmp"
}

# Raise VAR=<number> (e.g. <env>LSAPI_CHILDREN=35</env>) anywhere in the file
xml_raise_env() {  # file VAR target
  local f="$1" var="$2" target="$3" tmp
  tmp=$(mktemp) || return 1
  awk -v var="$var" -v target="$target" '
    {
      line = $0; pat = var "=[0-9]+"
      if (match(line, pat)) {
        cur = substr(line, RSTART + length(var) + 1, RLENGTH - length(var) - 1) + 0
        if (target + 0 > cur) {
          line = substr(line, 1, RSTART - 1) var "=" target substr(line, RSTART + RLENGTH)
          printf "    %s: %s -> %s\n", var, cur, target > "/dev/stderr"
        }
      }
      print line
    }' "$f" > "$tmp" && cat "$tmp" > "$f"
  rm -f "$tmp"
}

# ============================================================
# 1) Environment detection
# ============================================================
LS_ROOT="/usr/local/lsws"
LS_EDITION=""; LS_VERSION=""; LS_RUNNING=0
APACHE_RUNNING=0; APACHE_VER=""; NGINX_RUNNING=0; NGINX_VER=""; VARNISH=0
PANEL="none detected"; CL=0; IMUNIFY=0; PHP_HANDLER=""
DB_FLAVOR=""; DB_VERSION="0.0.0"; DB_BIN=""; DB_UNIT=""; DB_RUNNING=0; DB_CNF=""; DB_DATADIR=""
PG_RUNNING=0; CGROUP_LIMITED=0; OTHER_FOUND=""
INNODB_DATA_MB=""; MYISAM_IDX_MB=""; CUR_MAXCONN=""
OTHER_PROCS="redis-server memcached clamd mongod java exim dovecot spamd imunify360-agent named dockerd varnishd node postgres"
declare -a PHP_PATHS=()

detect_environment() {
  CPU_CORES=$(nproc)
  TOTAL_RAM=$(free -m | awk '/^Mem:/{print $2}')
  SWAP_MB=$(free -m | awk '/^Swap:/{print $2}')
  OS_NAME=$( . /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}" ) || OS_NAME="unknown"
  VIRT=$(systemd-detect-virt 2>/dev/null || true); VIRT=${VIRT:-unknown}

  # --- container / cgroup limits (LXC, Docker, systemd slices) ---
  local cg=""
  if   [ -r /sys/fs/cgroup/memory.max ]; then cg=$(cat /sys/fs/cgroup/memory.max)
  elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then cg=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
  fi
  if [[ "$cg" =~ ^[0-9]+$ ]]; then
    local cg_mb=$(( cg / 1048576 ))
    if (( cg_mb > 0 && cg_mb < TOTAL_RAM )); then TOTAL_RAM=$cg_mb; CGROUP_LIMITED=1; fi
  fi
  if [ -r /sys/fs/cgroup/cpu.max ]; then
    local q p; read -r q p < /sys/fs/cgroup/cpu.max
    if [[ "$q" =~ ^[0-9]+$ && "${p:-0}" =~ ^[0-9]+$ ]] && (( p > 0 )); then
      local c=$(( (q + p - 1) / p ))
      if (( c >= 1 && c < CPU_CORES )); then CPU_CORES=$c; CGROUP_LIMITED=1; fi
    fi
  fi

  # --- control panel / hosting layers ---
  [ -d /usr/local/directadmin ] && PANEL="DirectAdmin"
  [ -d /usr/local/cpanel ]      && PANEL="cPanel/WHM"
  [ -d /usr/local/psa ]         && PANEL="Plesk"
  [ -d /usr/local/CyberCP ]     && PANEL="CyberPanel"
  [ -d /usr/local/hestia ]      && PANEL="HestiaCP"
  [ -f /etc/cloudlinux-release ] && CL=1
  if have imunify360-agent || have imunify-antivirus; then IMUNIFY=1; fi

  # --- LiteSpeed ---
  if   [ -f "$LS_ROOT/conf/httpd_config.xml" ];  then LS_EDITION="enterprise"
  elif [ -f "$LS_ROOT/conf/httpd_config.conf" ]; then LS_EDITION="openlitespeed"
  fi
  if [ -n "$LS_EDITION" ]; then
    LS_VERSION=$(tr -d '\n' < "$LS_ROOT/VERSION" 2>/dev/null || true)
  fi
  if svc_on lsws || svc_on lshttpd || pgrep -x litespeed >/dev/null 2>&1 || pgrep -x openlitespeed >/dev/null 2>&1; then
    LS_RUNNING=1
  fi

  # --- Apache / nginx / Varnish ---
  if svc_on httpd || svc_on apache2; then
    APACHE_RUNNING=1
    APACHE_VER=$( (httpd -v 2>/dev/null || apache2 -v 2>/dev/null) | awk -F'[/ ]' '/version/{print $4}' | head -1)
  fi
  if svc_on nginx; then
    NGINX_RUNNING=1
    NGINX_VER=$(nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
  fi
  if svc_on varnish || pgrep -x varnishd >/dev/null 2>&1; then VARNISH=1; fi

  # --- PHP installs + handler ---
  PHP_PATHS=(/usr/local/php*/lib/php.ini)
  local fpm
  fpm=$(systemctl list-units --type=service --state=active --no-legend --plain 'php*fpm*' 2>/dev/null | wc -l)
  (( LS_RUNNING ))      && PHP_HANDLER="LSAPI (lsphp)"
  if (( fpm > 0 )); then PHP_HANDLER="${PHP_HANDLER:+$PHP_HANDLER, }PHP-FPM (${fpm} units)"; fi
  if (( APACHE_RUNNING && fpm == 0 && LS_RUNNING == 0 )); then PHP_HANDLER="Apache module/CGI"; fi
  PHP_HANDLER=${PHP_HANDLER:-unknown}

  # --- Database ---
  local b u first=""
  for b in mariadbd mysqld; do
    if have "$b"; then DB_BIN=$(command -v "$b"); break; fi
  done
  if [ -z "$DB_BIN" ]; then
    for b in /usr/sbin/mariadbd /usr/sbin/mysqld /usr/libexec/mysqld /usr/local/mysql/bin/mysqld /usr/local/mariadb/bin/mariadbd; do
      if [ -x "$b" ]; then DB_BIN="$b"; break; fi
    done
  fi
  if [ -n "$DB_BIN" ]; then
    local vout; vout=$("$DB_BIN" --version 2>/dev/null || true)
    if grep -qi mariadb <<<"$vout"; then DB_FLAVOR="MariaDB"; else DB_FLAVOR="MySQL"; fi
    local v; v=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$vout" | head -1)
    DB_VERSION=${v:-0.0.0}
    for u in mariadb mysqld mysql; do
      unit_exists "$u" || continue
      [ -z "$first" ] && first=$u
      if svc_on "$u"; then DB_UNIT=$u; DB_RUNNING=1; break; fi
    done
    [ -z "$DB_UNIT" ] && DB_UNIT=$first
    for b in /etc/my.cnf /etc/mysql/my.cnf; do
      if [ -f "$b" ]; then DB_CNF=$(readlink -f "$b"); break; fi
    done
    [ -z "$DB_CNF" ] && DB_CNF="/etc/my.cnf"
    if have my_print_defaults; then
      DB_DATADIR=$(my_print_defaults mysqld mariadbd server 2>/dev/null | sed -n 's/^--datadir=//p' | tail -1)
    fi
    if [ -z "$DB_DATADIR" ] || [ ! -d "$DB_DATADIR" ]; then
      for b in /var/lib/mysql /home/mysql; do [ -d "$b" ] && { DB_DATADIR=$b; break; }; done
    fi
  fi
  if svc_on postgresql || pgrep -x postgres >/dev/null 2>&1; then PG_RUNNING=1; fi

  # --- other services that hold RAM ---
  local p
  for p in $OTHER_PROCS; do
    if pgrep -x "$p" >/dev/null 2>&1; then OTHER_FOUND="${OTHER_FOUND:+$OTHER_FOUND, }$p"; fi
  done
}

# Optional DB facts (data size, MyISAM index size, current max_connections)
db_stats() {
  (( DB_RUNNING )) || return 0
  local cli="" opts=() out a b c
  have mysql && cli=mysql
  [ -z "$cli" ] && have mariadb && cli=mariadb
  [ -n "$cli" ] || return 0
  [ -f /usr/local/directadmin/conf/my.cnf ] && opts=(--defaults-file=/usr/local/directadmin/conf/my.cnf)
  out=$(timeout 20 "$cli" ${opts[@]+"${opts[@]}"} -N -B -e "SELECT IFNULL(ROUND(SUM(IF(engine='InnoDB',data_length+index_length,0))/1048576),0), IFNULL(ROUND(SUM(IF(engine='MyISAM',index_length,0))/1048576),0), @@max_connections FROM information_schema.tables WHERE table_schema NOT IN ('mysql','information_schema','performance_schema','sys')" 2>/dev/null) || return 0
  read -r a b c <<<"$out"
  a=${a%%.*}; b=${b%%.*}; c=${c%%.*}
  [[ "$a" =~ ^[0-9]+$ ]] && INNODB_DATA_MB=$a
  [[ "$b" =~ ^[0-9]+$ ]] && MYISAM_IDX_MB=$b
  [[ "$c" =~ ^[0-9]+$ ]] && CUR_MAXCONN=$c
  return 0
}

print_environment() {
  info "Detected environment"
  row "OS" "$OS_NAME"
  row "Virtualization" "$VIRT$( (( CGROUP_LIMITED )) && echo ' (cgroup limits applied)' )"
  row "CPU cores" "$CPU_CORES"
  row "RAM" "${TOTAL_RAM}MB (swap ${SWAP_MB}MB)"
  row "Control panel" "$PANEL$( (( CL )) && echo ' + CloudLinux' )$( (( IMUNIFY )) && echo ' + Imunify' )"
  if [ -n "$LS_EDITION" ]; then
    row "LiteSpeed" "$LS_EDITION ${LS_VERSION} ($( (( LS_RUNNING )) && echo running || echo stopped ))"
  fi
  (( APACHE_RUNNING )) && row "Apache" "${APACHE_VER:-running}"
  (( NGINX_RUNNING ))  && row "nginx" "${NGINX_VER:-running}"
  (( VARNISH ))        && row "Varnish" "running"
  row "PHP handler" "$PHP_HANDLER"
  if [ ${#PHP_PATHS[@]} -gt 0 ]; then
    local vs="" p
    for p in "${PHP_PATHS[@]}"; do vs="$vs $(grep -oE 'php[0-9]+' <<<"$p" | head -1 | sed 's/php//')"; done
    row "PHP versions" "${vs# }"
  else
    row "PHP versions" "none found under /usr/local/php*/"
  fi
  if [ -n "$DB_BIN" ]; then
    row "Database" "$DB_FLAVOR $DB_VERSION ($( (( DB_RUNNING )) && echo running || echo stopped ), unit: ${DB_UNIT:-?})"
    row "DB config / datadir" "$DB_CNF  |  ${DB_DATADIR:-unknown}"
  else
    row "Database" "no local MySQL/MariaDB found"
  fi
  (( PG_RUNNING )) && row "PostgreSQL" "running (not tuned by this script, RAM is reserved)"
  [ -n "$OTHER_FOUND" ] && row "Other RAM users" "$OTHER_FOUND"
  have docker && row "Docker" "installed (container memory is NOT counted, use the extra-reserve prompt)"
  if (( SWAP_MB == 0 && TOTAL_RAM < 4096 )); then warn "No swap and low RAM, consider adding swap."; fi
  if (( LS_RUNNING && APACHE_RUNNING )); then warn "LiteSpeed and Apache are both running (Apache may be a backend/proxy)."; fi
  if [ "$LS_EDITION" = "openlitespeed" ]; then warn "OpenLiteSpeed uses httpd_config.conf (not XML), LiteSpeed tuning will be skipped."; fi
}

# ============================================================
# 2) Resource plan
# ============================================================
sum_rss_mb() {
  ps -eo rss=,comm= | awk -v list="$1" 'BEGIN{n=split(list,a," ");for(i=1;i<=n;i++)w[a[i]]=1} ($2 in w){s+=$1} END{printf "%d", s/1024}'
}

calc_other_reserve() {
  local rss extra=0 mm r m
  rss=$(sum_rss_mb "$OTHER_PROCS")
  if pgrep -x redis-server >/dev/null 2>&1 && have redis-cli; then
    mm=$(redis-cli config get maxmemory 2>/dev/null | sed -n 2p)
    [[ "${mm:-}" =~ ^[0-9]+$ ]] || mm=0
    r=$(sum_rss_mb "redis-server")
    if (( mm / 1048576 > r )); then extra=$(( extra + mm / 1048576 - r )); fi
  fi
  if pgrep -x memcached >/dev/null 2>&1; then
    m=$(ps -C memcached -o args= 2>/dev/null | head -1 | grep -oE '(-m|--memory-limit=)[ =]?[0-9]+' | grep -oE '[0-9]+$' | head -1)
    r=$(sum_rss_mb "memcached")
    [[ "${m:-}" =~ ^[0-9]+$ ]] || m=0
    if (( m > r )); then extra=$(( extra + m - r )); fi
  fi
  echo $(( rss + extra ))
}

AVAIL=0; WEB_BUDGET=0; DB_BUDGET=0; PHP_WORKERS=0
plan_resources() {
  local os_res other_res extra_in extra share_in share=40 web_present=0 db_present=0
  os_res=$(( TOTAL_RAM / 10 )); (( os_res < 512 )) && os_res=512
  other_res=$(calc_other_reserve)
  read -r -p "Extra RAM (MB) to keep free for other apps [0]: " extra_in
  extra=${extra_in:-0}; [[ "$extra" =~ ^[0-9]+$ ]] || extra=0

  AVAIL=$(( TOTAL_RAM - os_res - other_res - extra ))
  if (( AVAIL < 256 )); then AVAIL=256; warn "Very little RAM left after reservations; using a 256MB floor."; fi

  (( LS_RUNNING || APACHE_RUNNING || NGINX_RUNNING )) && web_present=1
  [ -n "$DB_BIN" ] && db_present=1

  if (( web_present && db_present )); then
    read -r -p "Share of tunable RAM for the database in % [${share}]: " share_in
    share=${share_in:-$share}; [[ "$share" =~ ^[0-9]+$ ]] || share=40
    share=$(clamp "$share" 10 80)
    DB_BUDGET=$(( AVAIL * share / 100 )); WEB_BUDGET=$(( AVAIL - DB_BUDGET ))
  elif (( db_present )); then
    DB_BUDGET=$AVAIL; WEB_BUDGET=0
  else
    WEB_BUDGET=$AVAIL; DB_BUDGET=0
  fi

  # rough lsphp worker budget: 70% of web RAM, ~100MB per busy worker
  PHP_WORKERS=$(clamp $(( WEB_BUDGET * 70 / 100 / 100 )) 8 400)

  echo "$SEP"
  info "Resource plan"
  row "Total RAM" "${TOTAL_RAM}MB"
  row "OS reserve" "${os_res}MB"
  row "Other services" "${other_res}MB + ${extra}MB manual"
  row "Tunable RAM" "${AVAIL}MB"
  row "Web/PHP budget" "${WEB_BUDGET}MB (~${PHP_WORKERS} PHP workers)"
  row "Database budget" "${DB_BUDGET}MB"
}

# ============================================================
# 3) PHP value sets (unchanged from v6.0)
# ============================================================
memory_limit=""; post_max_size=""; upload_max_filesize=""; max_execution_time=""
max_input_time=""; max_input_vars=""; max_file_uploads=""; default_socket_timeout=""
session_gc_maxlifetime=""

auto_mode() {
  if [ "$TOTAL_RAM" -lt 2048 ]; then
      LEVEL="LOW"
      memory_limit="1024M"; post_max_size="256M"; upload_max_filesize="256M"
      max_execution_time="300"; max_input_time="300"; max_input_vars="8000"
      max_file_uploads="100"; default_socket_timeout="180"; session_gc_maxlifetime="14400"
  elif [ "$TOTAL_RAM" -lt 8192 ]; then
      LEVEL="MEDIUM"
      memory_limit="1536M"; post_max_size="512M"; upload_max_filesize="512M"
      max_execution_time="300"; max_input_time="450"; max_input_vars="12000"
      max_file_uploads="200"; default_socket_timeout="240"; session_gc_maxlifetime="21600"
  else
      LEVEL="HIGH"
      memory_limit="2048M"; post_max_size="1024M"; upload_max_filesize="1024M"
      max_execution_time="300"; max_input_time="500"; max_input_vars="15000"
      max_file_uploads="300"; default_socket_timeout="300"; session_gc_maxlifetime="28800"
  fi
  echo -e "${CYAN}Auto Mode selected:${RESET} ${LEVEL} tuning applied."
}

profile_mode() {
  echo -e "${CYAN}Choose optimization profile:${RESET}"
  echo -e "  1️⃣  ${GREEN}Performance${RESET} - For high traffic / heavy sites"
  echo -e "  2️⃣  ${YELLOW}Balanced${RESET}    - Recommended for most servers"
  echo -e "  3️⃣  ${RED}Secure${RESET}        - For shared or limited servers"
  read -r -p "Enter profile number [2]: " profile_choice
  profile_choice=${profile_choice:-2}
  case $profile_choice in
    1)
      PROFILE_NAME="Performance"
      memory_limit="4096M"; post_max_size="1024M"; upload_max_filesize="1024M"
      max_execution_time="600"; max_input_time="600"; max_input_vars="30000"
      max_file_uploads="300"; default_socket_timeout="300"; session_gc_maxlifetime="43200" ;;
    3)
      PROFILE_NAME="Secure"
      memory_limit="512M"; post_max_size="128M"; upload_max_filesize="128M"
      max_execution_time="120"; max_input_time="150"; max_input_vars="3000"
      max_file_uploads="50"; default_socket_timeout="90"; session_gc_maxlifetime="7200" ;;
    *)
      PROFILE_NAME="Balanced"
      memory_limit="2048M"; post_max_size="768M"; upload_max_filesize="768M"
      max_execution_time="300"; max_input_time="450"; max_input_vars="12000"
      max_file_uploads="200"; default_socket_timeout="240"; session_gc_maxlifetime="21600" ;;
  esac
  echo -e "${CYAN}Profile selected:${RESET} ${PROFILE_NAME}"
}

custom_mode() {
  local input
  echo -e "${CYAN}Enter your own values (press Enter for defaults).${RESET}"
  read -r -p "memory_limit [1024M]: " input; memory_limit=${input:-1024M}
  read -r -p "post_max_size [256M]: " input; post_max_size=${input:-256M}
  read -r -p "upload_max_filesize [256M]: " input; upload_max_filesize=${input:-256M}
  read -r -p "max_execution_time [300]: " input; max_execution_time=${input:-300}
  read -r -p "max_input_time [400]: " input; max_input_time=${input:-400}
  read -r -p "max_input_vars [8000]: " input; max_input_vars=${input:-8000}
  read -r -p "max_file_uploads [100]: " input; max_file_uploads=${input:-100}
  read -r -p "default_socket_timeout [180]: " input; default_socket_timeout=${input:-180}
  read -r -p "session.gc_maxlifetime [14400]: " input; session_gc_maxlifetime=${input:-14400}
}

# ============================================================
# 4) Backup Manager (php.ini, LiteSpeed XML, my.cnf)
# ============================================================
all_backups() {
  local f
  for f in /usr/local/php*/lib/php.ini.backup-* /usr/local/lsws/conf/*.backup-* \
           /etc/my.cnf.backup-* /etc/mysql/my.cnf.backup-*; do
    [ -f "$f" ] && echo "$f"
  done
  if [ -n "${DB_CNF:-}" ]; then
    for f in "${DB_CNF}".backup-*; do [ -f "$f" ] && echo "$f"; done
  fi
}

list_backups() {   # prints: original|backup|mtime
  local b
  while IFS= read -r b; do
    printf '%s|%s|%s\n' "${b%.backup-*}" "$b" "$(stat -c %Y "$b" 2>/dev/null || echo 0)"
  done < <(all_backups | sort -u)
}

show_backups_pretty() {
  local data prev="" ini b ts
  data="$(list_backups | sort -t'|' -k1,1 -k3,3nr)"
  if [ -z "$data" ]; then warn "No backups found."; return 1; fi
  info "Available backups (newest first per file):"
  while IFS='|' read -r ini b ts; do
    if [ "$ini" != "$prev" ]; then echo " - $ini"; prev="$ini"; fi
    echo "    -> $b ($(date -d "@$ts" '+%F %T'))"
  done <<<"$data"
  return 0
}

latest_backup() { ls -1t "${1}".backup-* 2>/dev/null | head -n1; }

resolve_target() {   # php version | ls | db  -> original file path
  local t="${1,,}" v
  case "$t" in
    ls|lsws|litespeed) echo "$LS_ROOT/conf/httpd_config.xml" ;;
    db|mysql|mariadb)  echo "$DB_CNF" ;;
    *) v="$(normalize_ver "$t")"; echo "/usr/local/php${v}/lib/php.ini" ;;
  esac
}

backup_manager() {
  local bm ini latest vin count inis
  while true; do
    echo "$SEP"
    echo -e "${CYAN}Backup Manager:${RESET}"
    echo -e "  1) List backups"
    echo -e "  2) Restore latest backup for ALL files (php, litespeed, db)"
    echo -e "  3) Restore latest backup (choose: php version / ls / db)"
    echo -e "  4) Delete ALL backups"
    echo -e "  5) Delete backups (choose: php version / ls / db)"
    echo -e "  0) Exit"
    read -r -p "Select [1]: " bm
    bm=${bm:-1}
    case "$bm" in
      1) show_backups_pretty || true ;;
      2)
        mapfile -t inis < <(list_backups | awk -F'|' '{print $1}' | sort -u)
        if [ ${#inis[@]} -eq 0 ]; then warn "No backups to restore."; continue; fi
        for ini in "${inis[@]}"; do
          latest=$(latest_backup "$ini")
          if [ -n "$latest" ] && [ -f "$latest" ]; then
            cp -p "$latest" "$ini" && ok "Restored: ${CYAN}$ini${RESET} <- ${YELLOW}$latest${RESET}"
          fi
        done
        warn "Restart the affected services (lsws / php-fpm / database) to apply."
        ;;
      3)
        show_backups_pretty || true
        read -r -p "Enter target (e.g. 81 / 8.1 / php81 / ls / db): " vin
        ini="$(resolve_target "$vin")"
        latest=$(latest_backup "$ini")
        if [ -z "$latest" ] || [ ! -f "$latest" ]; then warn "No backups found for: ${CYAN}$ini${RESET}"; continue; fi
        cp -p "$latest" "$ini" && ok "Restored: ${CYAN}$ini${RESET} <- ${YELLOW}$latest${RESET}"
        warn "Restart the affected service to apply."
        ;;
      4)
        count=$(all_backups | sort -u | wc -l)
        all_backups | sort -u | while IFS= read -r f; do rm -f "$f"; done
        ok "Deleted backups: ${CYAN}$count${RESET}"
        ;;
      5)
        show_backups_pretty || true
        read -r -p "Enter target (e.g. 74 / 7.4 / php74 / ls / db): " vin
        ini="$(resolve_target "$vin")"
        count=$(ls -1 "${ini}".backup-* 2>/dev/null | wc -l)
        rm -f "${ini}".backup-* 2>/dev/null
        ok "Deleted backups for ${CYAN}$ini${RESET}: ${CYAN}$count${RESET}"
        ;;
      0) info "Exiting Backup Manager."; return 0 ;;
      *) warn "Invalid option." ;;
    esac
  done
}

# ============================================================
# 5) Timezone validation (no shell/PHP injection)
# ============================================================
tz_valid() {
  local tz="$1" b
  [[ "$tz" =~ ^[A-Za-z0-9_+/-]+$ ]] || return 1
  [ "$tz" = "UTC" ] && return 0
  [ -f "/usr/share/zoneinfo/$tz" ] && return 0
  for b in "${PHP_PATHS[@]}"; do
    b="$(dirname "$(dirname "$b")")/bin/php"
    if [ -x "$b" ]; then
      "$b" -r "exit(in_array(\$argv[1], timezone_identifiers_list()) ? 0 : 1);" "$tz" 2>/dev/null && return 0
      return 1
    fi
  done
  return 1
}

# ============================================================
# 6) Apply: PHP
# ============================================================
apply_php() {
  local php_ini
  for php_ini in "${PHP_PATHS[@]}"; do
    [ -f "$php_ini" ] || continue
    echo -e "${CYAN}Processing:${RESET} $php_ini"
    begin_edit php "$php_ini" || return 1
    set_ini memory_limit            "$memory_limit"
    set_ini post_max_size           "$post_max_size"
    set_ini upload_max_filesize     "$upload_max_filesize"
    set_ini max_execution_time      "$max_execution_time"
    set_ini max_input_time          "$max_input_time"
    set_ini max_input_vars          "$max_input_vars"
    set_ini max_file_uploads        "$max_file_uploads"
    set_ini default_socket_timeout  "$default_socket_timeout"
    set_ini session.gc_maxlifetime  "$session_gc_maxlifetime"
    set_ini date.timezone           "\"$timezone\""
    end_edit "$php_ini"
    ok "Updated $php_ini"
  done
  return 0
}

# ============================================================
# 7) Apply: LiteSpeed Enterprise (httpd_config.xml)
# ============================================================
ls_hard_nofile() {
  local pid n
  pid=$(pgrep -x litespeed 2>/dev/null | head -1)
  [ -n "$pid" ] || { echo 65535; return; }
  n=$(awk '/Max open files/{print $5}' "/proc/$pid/limits" 2>/dev/null)
  [[ "$n" =~ ^[0-9]+$ ]] || n=65535
  echo "$n"
}

apply_litespeed() {
  local f="$LS_ROOT/conf/httpd_config.xml"
  local b="$WEB_BUDGET" nofile cap maxconn inmem inmemcache mmapcache body_mb suexec

  # connection limit by web RAM budget, capped by the file descriptor limit
  if   (( b <  1024 )); then maxconn=2000
  elif (( b <  3072 )); then maxconn=5000
  elif (( b <  6144 )); then maxconn=10000
  elif (( b < 12288 )); then maxconn=15000
  else                       maxconn=20000
  fi
  nofile=$(ls_hard_nofile); cap=$(( nofile / 2 ))
  (( maxconn > cap )) && maxconn=$cap

  inmem=$(clamp $(( b / 40 )) 60 512)
  inmemcache=$(clamp $(( b / 60 )) 20 256)
  mmapcache=$(( inmemcache * 2 ))
  suexec=$(clamp $(( PHP_WORKERS / 4 )) 5 50)

  info "LiteSpeed tuning: $f"
  row "maxConnections" "$maxconn (fd limit ${nofile})"
  begin_edit ls "$f" || return 1

  xml_raise "$EDIT_FILE" maxConnections        "$maxconn"             tuning 1
  xml_raise "$EDIT_FILE" maxSSLConnections     "$maxconn"             tuning 1
  xml_raise "$EDIT_FILE" maxKeepAliveReq       "10000"                tuning 1
  xml_raise "$EDIT_FILE" inMemBufSize          "${inmem}M"            tuning 1
  xml_raise "$EDIT_FILE" totalInMemCacheSize   "${inmemcache}M"       tuning 1
  xml_raise "$EDIT_FILE" totalMMapCacheSize    "${mmapcache}M"        tuning 1

  # keep the LiteSpeed body limit above PHP's post_max_size (otherwise uploads fail with 413)
  if (( DO_PHP )); then
    body_mb=$(clamp $(( $(to_mb "$post_max_size") + 64 )) 64 2047)
    xml_raise "$EDIT_FILE" maxReqBodySize "${body_mb}M" tuning 0
  fi

  # lsphp limits (only touched where they already exist)
  xml_raise     "$EDIT_FILE" maxConns          "$PHP_WORKERS" all 0
  xml_raise     "$EDIT_FILE" phpSuExecMaxConn  "$suexec"      all 0
  xml_raise_env "$EDIT_FILE" LSAPI_CHILDREN    "$PHP_WORKERS"

  end_edit "$f"

  if (( ! DRY_RUN )) && have xmllint; then
    if ! xmllint --noout "$f" 2>/dev/null; then
      fail "XML validation failed, restoring LiteSpeed config."
      rollback_component ls
      return 1
    fi
  elif (( ! DRY_RUN )); then
    warn "xmllint not found, XML was not validated (the restart check will catch errors)."
  fi
  ok "LiteSpeed config updated"
  return 0
}

# ============================================================
# 8) Apply: Database (MariaDB / MySQL)
# ============================================================
DB_POOL=0; DB_POOL_INST=1; DB_LOG_MB=0; DB_REDO_MB=0; DB_LOGBUF=16; DB_KEY=16
DB_MAXCONN=0; DB_TMP=32; DB_TOC=2000; DB_TDC=1000; DB_THREADS=16; DB_IO_CAP=""; DB_NO_PS=0

disk_is_ssd() {   # 0=ssd 1=hdd 2=unknown
  local src dev pk rot
  src=$(df --output=source "$1" 2>/dev/null | tail -1)
  [ -n "$src" ] || return 2
  dev=$(basename "$src")
  pk=$(lsblk -no PKNAME "$src" 2>/dev/null | head -1)
  [ -n "$pk" ] && dev=$pk
  rot=$(cat "/sys/block/$dev/queue/rotational" 2>/dev/null) || return 2
  [ "$rot" = "0" ] && return 0
  return 1
}

plan_db() {
  local b=$DB_BUDGET ram=$TOTAL_RAM tier_conn key_cap pool cap unit rem cm
  if   (( ram < 1536  )); then tier_conn=100; DB_TMP=32;  key_cap=64;  DB_TOC=2000
  elif (( ram < 4096  )); then tier_conn=200; DB_TMP=64;  key_cap=128; DB_TOC=4000
  elif (( ram < 8192  )); then tier_conn=300; DB_TMP=128; key_cap=256; DB_TOC=6000
  elif (( ram < 16384 )); then tier_conn=500; DB_TMP=128; key_cap=384; DB_TOC=8000
  else                         tier_conn=800; DB_TMP=256; key_cap=512; DB_TOC=10000
  fi
  DB_TDC=$(clamp $(( DB_TOC / 2 )) 1000 4000)
  DB_THREADS=$(clamp $(( CPU_CORES * 8 )) 16 64)
  (( ram < 4096 )) && DB_LOGBUF=16 || DB_LOGBUF=64
  (( ram < 2048 )) && DB_NO_PS=1

  # MyISAM key buffer (shared hosting still has MyISAM tables)
  if [ -n "$MYISAM_IDX_MB" ]; then DB_KEY=$(clamp $(( MYISAM_IDX_MB * 11 / 10 )) 16 "$key_cap")
  else DB_KEY=$(( key_cap / 2 )); fi

  # InnoDB buffer pool: 60% of the DB budget, capped by real data size when known
  pool=$(( b * 60 / 100 ))
  if [ -n "$INNODB_DATA_MB" ]; then
    cap=$(( INNODB_DATA_MB * 3 / 2 )); (( cap < 512 )) && cap=512
    (( pool > cap )) && pool=$cap
  fi
  (( pool < 128 )) && pool=128

  DB_POOL_INST=1
  if [ "$DB_FLAVOR" = "MariaDB" ] && ver_ge "$DB_VERSION" 10.5.0; then
    DB_POOL_INST=0     # option is ignored/removed on newer MariaDB, do not write it
    unit=64
  else
    (( pool >= 1024 )) && DB_POOL_INST=$(clamp "$CPU_CORES" 1 8)
    unit=128; (( pool >= 1024 )) && unit=$(( 128 * DB_POOL_INST ))
  fi
  pool=$(( pool / unit * unit )); (( pool < 128 )) && pool=128
  DB_POOL=$pool

  DB_LOG_MB=$(clamp $(( pool / 4 )) 64 2048)
  DB_REDO_MB=$(clamp $(( pool / 2 )) 256 4096)

  rem=$(( b - pool - DB_KEY - DB_LOGBUF - 128 ))
  cm=$(( rem / 3 )); (( cm < 50 )) && cm=50
  DB_MAXCONN=$(( cm < tier_conn ? cm : tier_conn ))
  if [ -n "$CUR_MAXCONN" ] && (( CUR_MAXCONN > DB_MAXCONN )); then DB_MAXCONN=$CUR_MAXCONN; fi

  DB_IO_CAP=""
  if [ -n "$DB_DATADIR" ]; then
    disk_is_ssd "$DB_DATADIR" && DB_IO_CAP="ssd"
  fi
}

build_db_block() {
  echo "# BEGIN smart-php-tuner (auto-generated $(date '+%F %T'): RAM=${TOTAL_RAM}MB, DB budget=${DB_BUDGET}MB)"
  echo "[mysqld]"
  echo "innodb_buffer_pool_size = ${DB_POOL}M"
  (( DB_POOL_INST > 0 )) && echo "innodb_buffer_pool_instances = ${DB_POOL_INST}"
  if [ "$DB_FLAVOR" = "MySQL" ] && ver_ge "$DB_VERSION" 8.0.30; then
    echo "innodb_redo_log_capacity = ${DB_REDO_MB}M"
  else
    echo "innodb_log_file_size = ${DB_LOG_MB}M"
  fi
  echo "innodb_log_buffer_size = ${DB_LOGBUF}M"
  echo "innodb_flush_method = O_DIRECT"
  if [ "$DB_IO_CAP" = "ssd" ]; then
    echo "innodb_io_capacity = 2000"
    echo "innodb_io_capacity_max = 4000"
  fi
  echo "max_connections = ${DB_MAXCONN}"
  echo "thread_cache_size = ${DB_THREADS}"
  echo "table_open_cache = ${DB_TOC}"
  echo "table_definition_cache = ${DB_TDC}"
  echo "tmp_table_size = ${DB_TMP}M"
  echo "max_heap_table_size = ${DB_TMP}M"
  echo "key_buffer_size = ${DB_KEY}M"
  (( DB_NO_PS )) && echo "performance_schema = OFF"
  echo "# END smart-php-tuner"
}

apply_database() {
  info "Database tuning (${DB_FLAVOR} ${DB_VERSION}): ${DB_CNF}"
  plan_db
  row "buffer pool" "${DB_POOL}M"
  row "max_connections" "${DB_MAXCONN}"
  begin_edit db "$DB_CNF" || return 1
  sed -i --follow-symlinks '/^# BEGIN smart-php-tuner/,/^# END smart-php-tuner/d' "$EDIT_FILE"
  if [ -s "$EDIT_FILE" ] && [ -n "$(tail -c1 "$EDIT_FILE")" ]; then echo >> "$EDIT_FILE"; fi
  build_db_block >> "$EDIT_FILE"
  end_edit "$DB_CNF"

  if (( ! DRY_RUN )) && [ "$DB_FLAVOR" = "MySQL" ] && ver_ge "$DB_VERSION" 8.0.16; then
    if ! "$DB_BIN" --validate-config >/dev/null 2>&1; then
      fail "MySQL rejected the generated config, restoring."
      rollback_component db
      return 1
    fi
  fi
  ok "Database config updated (applies after a DB restart)"
  return 0
}

# ============================================================
# 9) Restart + verify + rollback
# ============================================================
restart_php_fpm() {
  local u
  while read -r u _; do
    [ -n "$u" ] && systemctl restart "$u" >/dev/null 2>&1
  done < <(systemctl list-units --type=service --state=active --no-legend --plain 'php*fpm*' 2>/dev/null)
}

restart_litespeed() {
  # graceful restart: no dropped connections, lsphp workers are re-spawned with the new php.ini
  if [ -x "$LS_ROOT/bin/lswsctrl" ]; then
    "$LS_ROOT/bin/lswsctrl" restart >/dev/null 2>&1 || systemctl restart lsws >/dev/null 2>&1
  else
    systemctl restart lsws >/dev/null 2>&1
  fi
  sleep 3
  pgrep -x litespeed >/dev/null 2>&1 || pgrep -x lshttpd >/dev/null 2>&1
}

restart_web_stack() {
  local rc=0
  restart_php_fpm
  if (( LS_RUNNING )); then
    echo -e "${YELLOW}Detected LiteSpeed environment, graceful restart...${RESET}"
    restart_litespeed || rc=1
  fi
  if svc_on httpd; then
    systemctl reload httpd >/dev/null 2>&1 || systemctl restart httpd >/dev/null 2>&1 || rc=1
  fi
  if svc_on apache2; then
    systemctl reload apache2 >/dev/null 2>&1 || systemctl restart apache2 >/dev/null 2>&1 || rc=1
  fi
  if svc_on nginx; then
    systemctl reload nginx >/dev/null 2>&1 || systemctl restart nginx >/dev/null 2>&1 || rc=1
  fi
  return $rc
}

restart_database() {
  local i
  systemctl restart "$DB_UNIT" >/dev/null 2>&1
  for i in $(seq 1 30); do
    svc_on "$DB_UNIT" && return 0
    sleep 1
  done
  return 1
}

# ============================================================
# MAIN
# ============================================================
start_time=$(date +%s)
echo -e "${CYAN}Smart Server Auto Tuner v7.0 (PHP + LiteSpeed + Database)${RESET}"
(( DRY_RUN )) && echo -e "${WARN} DRY-RUN: nothing will be changed, only diffs are shown."
echo "$SEP"

detect_environment
print_environment
echo "$SEP"

echo -e "${CYAN}Select tuning mode (PHP values):${RESET}"
echo -e "  1️⃣  Auto Mode        - Detect and tune automatically"
echo -e "  2️⃣  Profile Mode     - Choose Performance / Balanced / Secure"
echo -e "  3️⃣  Custom Mode      - Manually enter all values"
echo -e "  4️⃣  Backup Manager   - Restore/Delete config backups (php, litespeed, db)"
read -r -p "Enter mode number [1]: " mode_choice
mode_choice=${mode_choice:-1}
echo "$SEP"

if [ "$mode_choice" = "4" ]; then backup_manager; exit 0; fi

# --- Components ---
DO_PHP=0; DO_LS=0; DO_DB=0
echo -e "${CYAN}Which components should be tuned?${RESET}"
echo -e "  - Press Enter or type 'all' for everything that was detected"
echo -e "  - Or any of: php ls db   (e.g. 'ls db')"
read -r -p "Components [all]: " comp_in
comp_in=${comp_in:-all}
for t in ${comp_in,,}; do
  case "$t" in
    all) DO_PHP=1; DO_LS=1; DO_DB=1 ;;
    php) DO_PHP=1 ;;
    ls|lsws|litespeed) DO_LS=1 ;;
    db|mysql|mariadb) DO_DB=1 ;;
    *) fail "Unknown component: $t"; exit 1 ;;
  esac
done
if (( DO_PHP )) && [ ${#PHP_PATHS[@]} -eq 0 ]; then warn "No PHP installations found, skipping PHP."; DO_PHP=0; fi
if (( DO_LS )) && [ "$LS_EDITION" != "enterprise" ]; then warn "LiteSpeed Enterprise (httpd_config.xml) not found, skipping LiteSpeed."; DO_LS=0; fi
if (( DO_DB )) && [ -z "$DB_BIN" ]; then warn "No local MySQL/MariaDB found, skipping database."; DO_DB=0; fi
if (( DO_PHP + DO_LS + DO_DB == 0 )); then fail "Nothing to tune."; exit 1; fi

# --- PHP values / timezone / targets ---
if (( DO_PHP )); then
  case $mode_choice in
    1) auto_mode ;;
    2) profile_mode ;;
    3) custom_mode ;;
    *) auto_mode ;;
  esac
  echo "$SEP"

  while true; do
    read -r -p "Set timezone [Asia/Tehran or UTC]: " input
    timezone=${input:-"Asia/Tehran"}
    if tz_valid "$timezone"; then
      ok "Timezone '${CYAN}${timezone}${RESET}' is valid."
      break
    else
      fail "Invalid timezone: ${RED}${timezone}${RESET}"
    fi
  done

  echo "$SEP"
  echo -e "${CYAN}Which PHP versions should be updated?${RESET}"
  echo -e "  - Press Enter or type 'all' for ALL detected versions"
  echo -e "  - Or enter versions separated by space, e.g: 74 81 83"
  echo -e "    (also accepts: 7.4 8.1 php74 php81)"
  read -r -p "Target versions [all]: " target_input
  target_input=${target_input:-all}

  if [[ "${target_input,,}" != "all" ]]; then
    PHP_PATHS=()
    declare -A seen=()
    missing_versions=()
    for token in $target_input; do
      ver_input="$(normalize_ver "$token")"
      if [[ -z "$ver_input" || ! "$ver_input" =~ ^[0-9]{2,3}$ ]]; then
        fail "Invalid version token: ${RED}$token${RESET} (normalized: '${ver_input}')"; exit 1
      fi
      [[ -n "${seen[$ver_input]+x}" ]] && continue
      seen[$ver_input]=1
      ini="/usr/local/php${ver_input}/lib/php.ini"
      if [ -f "$ini" ]; then PHP_PATHS+=("$ini"); else missing_versions+=("$ver_input"); fi
    done
    if [ ${#missing_versions[@]} -gt 0 ]; then
      fail "These PHP version(s) were not found: ${RED}${missing_versions[*]}${RESET}"; exit 1
    fi
    if [ ${#PHP_PATHS[@]} -eq 0 ]; then fail "No valid target php.ini files selected."; exit 1; fi
  fi
  ok "Target php.ini files:"
  for p in "${PHP_PATHS[@]}"; do echo -e "  ${CYAN}$p${RESET}"; done
fi

# --- Resource plan ---
echo "$SEP"
(( DO_DB )) && db_stats
plan_resources
echo "$SEP"
if (( ! DRY_RUN )); then
  confirm "Apply the changes now?" || { info "Aborted, nothing changed."; exit 0; }
fi

# --- Apply (config files only) ---
echo "$SEP"
echo -e "${CYAN}Applying configuration updates...${RESET}"
PHP_OK=0; LS_OK=0; DB_OK=0
if (( DO_PHP )); then apply_php && PHP_OK=1; fi
if (( DO_LS ));  then apply_litespeed && LS_OK=1; fi
if (( DO_DB ));  then apply_database && DB_OK=1; fi

# --- Restart services ---
if (( ! DRY_RUN )); then
  echo "$SEP"
  echo -e "${CYAN}Restarting services...${RESET}"

  if (( PHP_OK || LS_OK )); then
    if ! restart_web_stack; then
      fail "Web server restart failed. Rolling back PHP + LiteSpeed config..."
      rollback_component php
      rollback_component ls
      restart_web_stack || warn "Web server still not healthy after rollback, check it manually."
    else
      ok "Web stack restarted"
    fi
  elif (( LS_RUNNING == 0 && APACHE_RUNNING == 0 && NGINX_RUNNING == 0 )); then
    warn "Web server type not detected automatically. Please restart manually."
  fi

  if (( DB_OK )); then
    if (( DB_RUNNING )); then
      warn "Restarting the database drops active connections and may take a while on big InnoDB setups."
      if confirm_no "Restart ${DB_FLAVOR} (${DB_UNIT}) now?"; then
        if restart_database; then
          ok "${DB_FLAVOR} restarted with the new settings"
        else
          fail "${DB_FLAVOR} did not come back up. Rolling back database config..."
          rollback_component db
          restart_database && warn "Database is running again with the OLD config." || fail "Database is DOWN, check: journalctl -u ${DB_UNIT}"
        fi
      else
        info "Database config is saved; it takes effect at the next restart of ${DB_UNIT}."
      fi
    else
      info "Database is not running; new config will be used at next start."
    fi
  fi
fi

end_time=$(date +%s)
duration=$((end_time - start_time))
echo "$SEP"
if (( DRY_RUN )); then
  echo -e "${GREEN}Dry-run finished. No files were modified.${RESET}"
else
  echo -e "${GREEN}✅ Tuning finished.${RESET}"
fi
echo -e "${CYAN}Mode:${RESET} ${mode_choice} | ${CYAN}Components:${RESET} php=${DO_PHP} ls=${DO_LS} db=${DO_DB} | ${CYAN}Execution Time:${RESET} ${duration}s"
echo "$SEP"
