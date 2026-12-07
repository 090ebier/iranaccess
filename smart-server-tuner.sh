#!/bin/bash
# ============================================================
# Smart Server Auto Tuner v7.0
# Based on: Smart PHP Auto Tuner v6.0 by Abolfazl Erfani
# https://github.com/090ebier/iranaccess
#
# Menus:
#   1) PHP tuning          php.ini (+ LiteSpeed XML limits on lsws)
#   2) Database tuning     my.cnf profiles (beta), never restarts MySQL
#   3) Backup / rollback   numbered backups, diff, safe restore
#
# Options:  --dry-run   show diffs only, change nothing
# ============================================================

set -uo pipefail
shopt -s nullglob
export LC_ALL=C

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

# TUNER_ROOT is only meant for testing against a fake directory tree.
ROOT_PREFIX="${TUNER_ROOT:-}"
if [ -z "$ROOT_PREFIX" ] && [ "$(id -u)" -ne 0 ]; then
  echo -e "${FAIL} Please run as root."
  exit 1
fi
LOCAL_DIR="${ROOT_PREFIX}/usr/local"
ETC_DIR="${ROOT_PREFIX}/etc"
LS_ROOT="${LOCAL_DIR}/lsws"

# ============================================================
# Generic helpers
# ============================================================
have()   { command -v "$1" >/dev/null 2>&1; }
svc_on() { systemctl is-active --quiet "$1" 2>/dev/null; }
info()   { echo -e "${CYAN}$*${RESET}"; }
ok()     { echo -e "${OK} $*"; }
warn()   { echo -e "${WARN} $*"; }
fail()   { echo -e "${FAIL} $*"; }
row()    { printf "  %-24s ${CYAN}%s${RESET}\n" "$1" "$2"; }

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

# ver_ge A B -> true if version A >= version B
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

confirm()    { local a; read -r -p "$1 [Y/n]: " a; [[ "${a:-Y}" =~ ^[Yy] ]]; }
confirm_no() { local a; read -r -p "$1 [y/N]: " a; [[ "${a:-N}" =~ ^[Yy] ]]; }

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

# unique_path <base> -> base, or base-1, base-2 ... (never overwrites a file)
unique_path() {
  local base="$1" n=0 cand="$1"
  while [ -e "$cand" ]; do n=$(( n + 1 )); cand="${base}-${n}"; done
  echo "$cand"
}

make_backup() {  # component file
  local comp="$1" f="$2" b
  b=$(unique_path "${f}.backup-$(date +%F-%H%M%S)")
  if ! cp -p "$f" "$b"; then fail "Backup failed for $f"; return 1; fi
  BACKUPS+=("$comp|$f|$b")
  echo -e "${YELLOW}Backup created:${RESET} $b"
  return 0
}

rollback_component() {
  local comp="$1" e c o b
  for e in ${BACKUPS[@]+"${BACKUPS[@]}"}; do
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
# Detection + resource overview
# ============================================================
LS_EDITION=""; LS_VERSION=""; LS_RUNNING=0
APACHE_RUNNING=0; APACHE_VER=""; NGINX_RUNNING=0; NGINX_VER=""; VARNISH=0
PANEL="none detected"; CL=0; IMUNIFY=0; FPM_UNITS=0
STACK="unknown"; STACK_LABEL=""
DB_BIN=""; DB_FLAVOR=""; DB_VERSION="0.0.0"; DB_UNIT=""; DB_CNF=""
CGROUP_LIMITED=0
declare -a PHP_PATHS=()
declare -A SVC_MB=()

collect_services() {
  local g mb
  SVC_MB=()
  while read -r g mb; do
    [ -n "$g" ] && SVC_MB["$g"]=$mb
  done < <(ps -eo rss=,comm= | awk '
    function grp(c) {
      if (c ~ /^(litespeed|lshttpd|openlitespeed)$/) return "LiteSpeed"
      if (c ~ /^lsphp/) return "lsphp"
      if (c ~ /^php(-fpm|[0-9.]*-fpm)/) return "php-fpm"
      if (c ~ /^(httpd|apache2)$/) return "Apache"
      if (c == "nginx") return "nginx"
      if (c ~ /^(mysqld|mariadbd)$/) return "MySQL/MariaDB"
      if (c ~ /^(postgres|postmaster)$/) return "PostgreSQL"
      if (c == "mongod") return "MongoDB"
      if (c == "redis-server") return "Redis"
      if (c == "memcached") return "memcached"
      if (c ~ /^(clamd|clamav-milter)$/) return "ClamAV"
      if (c ~ /^(exim|dovecot)$/) return "Mail"
      if (c == "spamd") return "SpamAssassin"
      if (c == "java") return "Java"
      if (c == "node") return "Node"
      if (c ~ /^(dockerd|containerd)$/) return "Docker"
      if (c == "named") return "DNS(named)"
      if (c == "imunify360-agent") return "Imunify"
      if (c == "varnishd") return "Varnish"
      return ""
    }
    { g = grp($2); if (g != "") s[g] += $1 }
    END { for (g in s) printf "%s %d\n", g, s[g] / 1024 }')
}

find_db() {
  local b c vout v u first=""
  for b in mariadbd mysqld; do
    if have "$b"; then DB_BIN=$(command -v "$b"); break; fi
  done
  if [ -z "$DB_BIN" ]; then
    for b in /usr/sbin/mariadbd /usr/sbin/mysqld /usr/libexec/mysqld "${LOCAL_DIR}/mysql/bin/mysqld" "${LOCAL_DIR}/mariadb/bin/mariadbd"; do
      if [ -x "$b" ]; then DB_BIN="$b"; break; fi
    done
  fi
  if [ -n "$DB_BIN" ]; then
    vout=$("$DB_BIN" --version 2>/dev/null || true)
    if grep -qi mariadb <<<"$vout"; then DB_FLAVOR="MariaDB"; else DB_FLAVOR="MySQL"; fi
    v=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$vout" | head -1)
    DB_VERSION=${v:-0.0.0}
    for u in mariadb mysqld mysql; do
      systemctl cat "$u" >/dev/null 2>&1 || continue
      [ -z "$first" ] && first=$u
      if svc_on "$u"; then DB_UNIT=$u; break; fi
    done
    [ -z "$DB_UNIT" ] && DB_UNIT=$first
  fi
  for c in "${ETC_DIR}/my.cnf" "${ETC_DIR}/mysql/my.cnf"; do
    if [ -f "$c" ]; then DB_CNF=$(readlink -f "$c"); break; fi
  done
}

detect_stack() {
  if (( LS_RUNNING )) && [ "$LS_EDITION" = "enterprise" ]; then STACK="lsws"
  elif (( LS_RUNNING )); then STACK="ols"
  elif (( FPM_UNITS > 0 )); then STACK="fpm"
  elif (( APACHE_RUNNING || NGINX_RUNNING )); then STACK="other"
  elif [ "$LS_EDITION" = "enterprise" ]; then STACK="lsws"
  else STACK="unknown"
  fi
  case "$STACK" in
    lsws)  STACK_LABEL="LiteSpeed Enterprise (lsphp)$( (( LS_RUNNING )) || echo ' - not running')" ;;
    ols)   STACK_LABEL="OpenLiteSpeed (lsphp), XML tuning not supported" ;;
    fpm)   STACK_LABEL="$( (( NGINX_RUNNING )) && echo 'nginx + ')$( (( APACHE_RUNNING )) && echo 'Apache + ')php-fpm" ;;
    other) STACK_LABEL="Apache/nginx without php-fpm (module/CGI)" ;;
    *)     STACK_LABEL="no running web service detected" ;;
  esac
}

detect_environment() {
  local free_out q p c
  CPU_CORES=$(nproc)
  free_out=$(free -m)
  read -r _ TOTAL_RAM USED_MB _ _ _ AVAIL_MB < <(awk '/^Mem:/' <<<"$free_out")
  SWAP_MB=$(awk '/^Swap:/{print $2}' <<<"$free_out")
  AVAIL_MB=${AVAIL_MB:-0}
  OS_NAME=$( . /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}" ) || OS_NAME="unknown"

  # container / cgroup limits
  local cg=""
  if   [ -r /sys/fs/cgroup/memory.max ]; then cg=$(cat /sys/fs/cgroup/memory.max)
  elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then cg=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
  fi
  if [[ "$cg" =~ ^[0-9]+$ ]]; then
    local cg_mb=$(( cg / 1048576 ))
    if (( cg_mb > 0 && cg_mb < TOTAL_RAM )); then TOTAL_RAM=$cg_mb; CGROUP_LIMITED=1; fi
  fi
  if [ -r /sys/fs/cgroup/cpu.max ]; then
    read -r q p < /sys/fs/cgroup/cpu.max
    if [[ "$q" =~ ^[0-9]+$ && "${p:-0}" =~ ^[0-9]+$ ]] && (( p > 0 )); then
      c=$(( (q + p - 1) / p ))
      if (( c >= 1 && c < CPU_CORES )); then CPU_CORES=$c; CGROUP_LIMITED=1; fi
    fi
  fi

  # panel / hosting layers
  [ -d "${LOCAL_DIR}/directadmin" ] && PANEL="DirectAdmin"
  [ -d "${LOCAL_DIR}/cpanel" ]      && PANEL="cPanel/WHM"
  [ -d "${LOCAL_DIR}/psa" ]         && PANEL="Plesk"
  [ -d "${LOCAL_DIR}/CyberCP" ]     && PANEL="CyberPanel"
  [ -d "${LOCAL_DIR}/hestia" ]      && PANEL="HestiaCP"
  [ -f /etc/cloudlinux-release ] && CL=1
  if have imunify360-agent || have imunify-antivirus; then IMUNIFY=1; fi

  # LiteSpeed
  if   [ -f "$LS_ROOT/conf/httpd_config.xml" ];  then LS_EDITION="enterprise"
  elif [ -f "$LS_ROOT/conf/httpd_config.conf" ]; then LS_EDITION="openlitespeed"
  fi
  if [ -n "$LS_EDITION" ]; then LS_VERSION=$(tr -d '\n' < "$LS_ROOT/VERSION" 2>/dev/null || true); fi
  if svc_on lsws || svc_on lshttpd || pgrep -x litespeed >/dev/null 2>&1 || pgrep -x openlitespeed >/dev/null 2>&1; then LS_RUNNING=1; fi

  # Apache / nginx / Varnish
  if svc_on httpd || svc_on apache2; then
    APACHE_RUNNING=1
    APACHE_VER=$( (httpd -v 2>/dev/null || apache2 -v 2>/dev/null) | awk -F'[/ ]' '/version/{print $4}' | head -1)
  fi
  if svc_on nginx; then
    NGINX_RUNNING=1
    NGINX_VER=$(nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
  fi
  if svc_on varnish || pgrep -x varnishd >/dev/null 2>&1; then VARNISH=1; fi

  # PHP installs + php-fpm units
  PHP_PATHS=("${LOCAL_DIR}"/php*/lib/php.ini)
  FPM_UNITS=$(systemctl list-units --type=service --state=active --no-legend --plain 'php*fpm*' 2>/dev/null | wc -l)

  collect_services
  find_db
  detect_stack
}

print_overview() {
  local g mb vs="" p
  info "Resource overview"
  row "OS" "$OS_NAME"
  row "CPU cores" "$CPU_CORES$( (( CGROUP_LIMITED )) && echo ' (container limit)' )"
  row "RAM total" "${TOTAL_RAM} MB"
  row "RAM used / available" "${USED_MB} MB / ${AVAIL_MB} MB"
  row "Swap" "${SWAP_MB} MB"
  echo
  info "Services using RAM (current):"
  if (( ${#SVC_MB[@]} )); then
    for g in "${!SVC_MB[@]}"; do echo "${SVC_MB[$g]} $g"; done | sort -rn | head -12 | \
      while read -r mb g; do printf "  %-24s %6d MB\n" "$g" "$mb"; done
  else
    echo "  (none of the known services found)"
  fi
  echo
  info "Stack"
  row "Control panel" "$PANEL$( (( CL )) && echo ' + CloudLinux' )$( (( IMUNIFY )) && echo ' + Imunify' )"
  row "Web / PHP handler" "$STACK_LABEL"
  [ -n "$LS_EDITION" ] && row "LiteSpeed" "$LS_EDITION $LS_VERSION"
  (( APACHE_RUNNING )) && row "Apache" "${APACHE_VER:-running}"
  (( NGINX_RUNNING ))  && row "nginx" "${NGINX_VER:-running}"
  (( VARNISH ))        && row "Varnish" "running"
  if [ ${#PHP_PATHS[@]} -gt 0 ]; then
    for p in "${PHP_PATHS[@]}"; do vs="$vs $(grep -oE 'php[0-9]+' <<<"$p" | head -1 | sed 's/php//')"; done
    row "PHP versions" "${vs# }"
  else
    row "PHP versions" "none found"
  fi
  if [ -n "$DB_BIN" ]; then row "Database" "$DB_FLAVOR $DB_VERSION (${DB_UNIT:-unit unknown})"; else row "Database" "not found"; fi
  have docker && row "Docker" "installed (container RAM is not counted, use the extra reserve prompt)"
  if (( SWAP_MB == 0 && TOTAL_RAM < 4096 )); then warn "No swap and low RAM, consider adding swap."; fi
}

# Redis maxmemory / memcached -m headroom above what they use now (MB)
extra_headroom_mb() {
  local x=0 mm r m
  if [ -n "${SVC_MB[Redis]:-}" ] && have redis-cli; then
    mm=$(redis-cli config get maxmemory 2>/dev/null | sed -n 2p)
    [[ "${mm:-}" =~ ^[0-9]+$ ]] || mm=0
    r=${SVC_MB[Redis]}
    if (( mm / 1048576 > r )); then x=$(( x + mm / 1048576 - r )); fi
  fi
  if [ -n "${SVC_MB[memcached]:-}" ]; then
    m=$(ps -C memcached -o args= 2>/dev/null | head -1 | grep -oE '(-m|--memory-limit=)[ =]?[0-9]+' | grep -oE '[0-9]+$' | head -1)
    [[ "${m:-}" =~ ^[0-9]+$ ]] || m=0
    r=${SVC_MB[memcached]}
    if (( m > r )); then x=$(( x + m - r )); fi
  fi
  echo "$x"
}

# calc_tunable "<groups being tuned, space separated>"  -> sets TUNABLE (MB)
TUNABLE=0
calc_tunable() {
  local exclude=" $1 " g other=0 os_res head extra_in extra
  if (( ${#SVC_MB[@]} )); then
    for g in "${!SVC_MB[@]}"; do
      case "$exclude" in *" $g "*) continue ;; esac
      other=$(( other + SVC_MB[$g] ))
    done
  fi
  head=$(extra_headroom_mb)
  os_res=$(( TOTAL_RAM / 10 )); (( os_res < 512 )) && os_res=512
  read -r -p "Extra RAM (MB) to keep free for other apps [0]: " extra_in
  extra=${extra_in:-0}; [[ "$extra" =~ ^[0-9]+$ ]] || extra=0
  TUNABLE=$(( TOTAL_RAM - os_res - other - head - extra ))
  if (( TUNABLE < 256 )); then TUNABLE=256; warn "Very little RAM left after reservations; using a 256 MB floor."; fi
  info "Tunable RAM"
  row "Total RAM" "${TOTAL_RAM} MB"
  row "OS reserve" "${os_res} MB"
  row "Other services" "${other} MB (+${head} MB headroom, +${extra} MB manual)"
  row "Tunable RAM" "${TUNABLE} MB"
}

# ============================================================
# PHP values (Auto / Profile / Custom, unchanged from v6.0)
# ============================================================
memory_limit=""; post_max_size=""; upload_max_filesize=""; max_execution_time=""
max_input_time=""; max_input_vars=""; max_file_uploads=""; default_socket_timeout=""
session_gc_maxlifetime=""; MODE_LABEL=""; timezone=""
declare -a TARGETS=()

auto_mode() {
  local LEVEL
  if [ "$TOTAL_RAM" -lt 2048 ]; then
      LEVEL="LOW"
      memory_limit="1024M"; post_max_size="256M"; upload_max_filesize="256M"
      max_execution_time="300"; max_input_time="400"; max_input_vars="8000"
      max_file_uploads="100"; default_socket_timeout="180"; session_gc_maxlifetime="14400"
  elif [ "$TOTAL_RAM" -lt 8192 ]; then
      LEVEL="MEDIUM"
      memory_limit="1536M"; post_max_size="512M"; upload_max_filesize="512M"
      max_execution_time="300"; max_input_time="450"; max_input_vars="12000"
      max_file_uploads="200"; default_socket_timeout="240"; session_gc_maxlifetime="21600"
  else
      LEVEL="HIGH"
      memory_limit="2048M"; post_max_size="768M"; upload_max_filesize="768M"
      max_execution_time="300"; max_input_time="500"; max_input_vars="20000"
      max_file_uploads="300"; default_socket_timeout="300"; session_gc_maxlifetime="28800"
  fi
  MODE_LABEL="Auto (${LEVEL})"
  echo -e "${CYAN}Auto Mode selected:${RESET} ${LEVEL} tuning."
}

profile_mode() {
  local profile_choice name
  echo -e "${CYAN}Choose optimization profile:${RESET}"
  echo -e "  1️⃣  ${GREEN}Performance${RESET} - For high traffic / heavy sites"
  echo -e "  2️⃣  ${YELLOW}Balanced${RESET}    - Recommended for most servers"
  echo -e "  3️⃣  ${RED}Secure${RESET}        - For shared or limited servers"
  read -r -p "Enter profile number [2]: " profile_choice
  profile_choice=${profile_choice:-2}
  case $profile_choice in
    1)
      name="Performance"
      memory_limit="4096M"; post_max_size="1024M"; upload_max_filesize="1024M"
      max_execution_time="600"; max_input_time="600"; max_input_vars="30000"
      max_file_uploads="300"; default_socket_timeout="300"; session_gc_maxlifetime="43200" ;;
    3)
      name="Secure"
      memory_limit="512M"; post_max_size="128M"; upload_max_filesize="128M"
      max_execution_time="120"; max_input_time="150"; max_input_vars="3000"
      max_file_uploads="50"; default_socket_timeout="90"; session_gc_maxlifetime="7200" ;;
    *)
      name="Balanced"
      memory_limit="2048M"; post_max_size="768M"; upload_max_filesize="768M"
      max_execution_time="300"; max_input_time="450"; max_input_vars="12000"
      max_file_uploads="200"; default_socket_timeout="240"; session_gc_maxlifetime="21600" ;;
  esac
  MODE_LABEL="Profile (${name})"
  echo -e "${CYAN}Profile selected:${RESET} ${name}"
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
  MODE_LABEL="Custom"
}

choose_php_mode() {
  local m
  echo -e "${CYAN}Select tuning mode:${RESET}"
  echo -e "  1️⃣  Auto Mode        - Detect and tune automatically"
  echo -e "  2️⃣  Profile Mode     - Choose Performance / Balanced / Secure"
  echo -e "  3️⃣  Custom Mode      - Manually enter all values"
  read -r -p "Enter mode number [1]: " m
  case "${m:-1}" in
    2) profile_mode ;;
    3) custom_mode ;;
    *) auto_mode ;;
  esac
}

tz_valid() {
  local tz="$1" b
  [[ "$tz" =~ ^[A-Za-z0-9_+/-]+$ ]] || return 1
  [ "$tz" = "UTC" ] && return 0
  [ -f "/usr/share/zoneinfo/$tz" ] && return 0
  for b in "${PHP_PATHS[@]}"; do
    b="$(dirname "$(dirname "$b")")/bin/php"
    if [ -x "$b" ]; then
      "$b" -r 'exit(in_array($argv[1], timezone_identifiers_list()) ? 0 : 1);' "$tz" 2>/dev/null && return 0
      return 1
    fi
  done
  return 1
}

select_targets() {
  local target_input token ver_input ini p
  declare -A seen=()
  local -a missing=()
  echo -e "${CYAN}Which PHP versions should be updated?${RESET}"
  echo -e "  - Press Enter or type 'all' for ALL detected versions"
  echo -e "  - Or enter versions separated by space, e.g: 74 81 83"
  echo -e "    (also accepts: 7.4 8.1 php74 php81)"
  read -r -p "Target versions [all]: " target_input
  target_input=${target_input:-all}
  TARGETS=()
  if [[ "${target_input,,}" == "all" ]]; then
    TARGETS=("${PHP_PATHS[@]}")
  else
    for token in $target_input; do
      ver_input="$(normalize_ver "$token")"
      if [[ -z "$ver_input" || ! "$ver_input" =~ ^[0-9]{2,3}$ ]]; then
        fail "Invalid version token: ${RED}$token${RESET}"; return 1
      fi
      [[ -n "${seen[$ver_input]+x}" ]] && continue
      seen[$ver_input]=1
      ini="${LOCAL_DIR}/php${ver_input}/lib/php.ini"
      if [ -f "$ini" ]; then TARGETS+=("$ini"); else missing+=("$ver_input"); fi
    done
    if [ ${#missing[@]} -gt 0 ]; then fail "PHP version(s) not found: ${RED}${missing[*]}${RESET}"; return 1; fi
    if [ ${#TARGETS[@]} -eq 0 ]; then fail "No valid target php.ini selected."; return 1; fi
  fi
  ok "Target php.ini files:"
  for p in "${TARGETS[@]}"; do echo -e "  ${CYAN}$p${RESET}"; done
  return 0
}

print_php_values() {
  row "mode" "$MODE_LABEL"
  row "memory_limit" "$memory_limit"
  row "post_max_size" "$post_max_size"
  row "upload_max_filesize" "$upload_max_filesize"
  row "max_execution_time" "$max_execution_time"
  row "max_input_time" "$max_input_time"
  row "max_input_vars" "$max_input_vars"
  row "max_file_uploads" "$max_file_uploads"
  row "default_socket_timeout" "$default_socket_timeout"
  row "session.gc_maxlifetime" "$session_gc_maxlifetime"
  row "date.timezone" "$timezone"
}

apply_php() {
  local php_ini
  for php_ini in "${TARGETS[@]}"; do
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
# LiteSpeed (lsws) XML limits - raise only
# ============================================================
LS_MAXCONN=0; LS_INMEM=0; LS_INMEMCACHE=0; LS_MMAPCACHE=0; LS_SUEXEC=5; PHP_WORKERS=8; LS_NOFILE=65535

ls_hard_nofile() {
  local pid n
  pid=$(pgrep -x litespeed 2>/dev/null | head -1)
  [ -n "$pid" ] || { echo 65535; return; }
  n=$(awk '/Max open files/{print $5}' "/proc/$pid/limits" 2>/dev/null)
  [[ "$n" =~ ^[0-9]+$ ]] || n=65535
  echo "$n"
}

plan_lsws() {
  local b="$TUNABLE" cap
  if   (( b <  1024 )); then LS_MAXCONN=2000
  elif (( b <  3072 )); then LS_MAXCONN=5000
  elif (( b <  6144 )); then LS_MAXCONN=10000
  elif (( b < 12288 )); then LS_MAXCONN=15000
  else                       LS_MAXCONN=20000
  fi
  LS_NOFILE=$(ls_hard_nofile); cap=$(( LS_NOFILE / 2 ))
  (( LS_MAXCONN > cap )) && LS_MAXCONN=$cap
  LS_INMEM=$(clamp $(( b / 40 )) 60 512)
  LS_INMEMCACHE=$(clamp $(( b / 60 )) 20 256)
  LS_MMAPCACHE=$(( LS_INMEMCACHE * 2 ))
  PHP_WORKERS=$(clamp $(( b * 70 / 100 / 100 )) 8 400)
  LS_SUEXEC=$(clamp $(( PHP_WORKERS / 4 )) 5 50)
}

print_lsws_plan() {
  info "LiteSpeed limits (raise-only)"
  row "maxConnections" "$LS_MAXCONN (fd limit ${LS_NOFILE})"
  row "maxSSLConnections" "$LS_MAXCONN"
  row "maxKeepAliveReq" "10000"
  row "inMemBufSize" "${LS_INMEM}M"
  row "totalInMemCacheSize" "${LS_INMEMCACHE}M"
  row "totalMMapCacheSize" "${LS_MMAPCACHE}M"
  row "lsphp workers (est.)" "${PHP_WORKERS} (maxConns / LSAPI_CHILDREN, only where present)"
}

apply_lsws() {
  local f="$LS_ROOT/conf/httpd_config.xml" body_mb
  info "LiteSpeed tuning: $f"
  begin_edit lsws "$f" || return 1
  xml_raise "$EDIT_FILE" maxConnections      "$LS_MAXCONN"       tuning 1
  xml_raise "$EDIT_FILE" maxSSLConnections   "$LS_MAXCONN"       tuning 1
  xml_raise "$EDIT_FILE" maxKeepAliveReq     "10000"             tuning 1
  xml_raise "$EDIT_FILE" inMemBufSize        "${LS_INMEM}M"      tuning 1
  xml_raise "$EDIT_FILE" totalInMemCacheSize "${LS_INMEMCACHE}M" tuning 1
  xml_raise "$EDIT_FILE" totalMMapCacheSize  "${LS_MMAPCACHE}M"  tuning 1
  # keep the LiteSpeed body limit above post_max_size (otherwise uploads fail with 413)
  body_mb=$(clamp $(( $(to_mb "$post_max_size") + 64 )) 64 2047)
  xml_raise "$EDIT_FILE" maxReqBodySize      "${body_mb}M"       tuning 0
  # lsphp limits, only where they already exist
  xml_raise     "$EDIT_FILE" maxConns         "$PHP_WORKERS" all 0
  xml_raise     "$EDIT_FILE" phpSuExecMaxConn "$LS_SUEXEC"   all 0
  xml_raise_env "$EDIT_FILE" LSAPI_CHILDREN   "$PHP_WORKERS"
  end_edit "$f"

  if (( ! DRY_RUN )); then
    if have xmllint; then
      if ! xmllint --noout "$f" 2>/dev/null; then
        fail "XML validation failed, restoring LiteSpeed config."
        rollback_component lsws
        return 1
      fi
    else
      warn "xmllint not found, XML was not validated (the restart check will catch errors)."
    fi
  fi
  ok "LiteSpeed config updated"
  return 0
}

# ============================================================
# Restarts
# ============================================================
kill_lsphp() {
  local i
  pgrep '^lsphp' >/dev/null 2>&1 || return 0
  pkill -TERM '^lsphp' 2>/dev/null
  for i in 1 2 3 4 5 6; do
    pgrep '^lsphp' >/dev/null 2>&1 || return 0
    sleep 0.5
  done
  pkill -9 '^lsphp' 2>/dev/null
  return 0
}

restart_litespeed() {
  # graceful restart: no dropped connections
  if [ -x "$LS_ROOT/bin/lswsctrl" ]; then
    "$LS_ROOT/bin/lswsctrl" restart >/dev/null 2>&1 || systemctl restart lsws >/dev/null 2>&1
  else
    systemctl restart lsws >/dev/null 2>&1
  fi
  sleep 3
  pgrep -x litespeed >/dev/null 2>&1 || pgrep -x lshttpd >/dev/null 2>&1
}

restart_php_fpm() {
  local u rc=0
  while read -r u _; do
    if [ -n "$u" ]; then systemctl restart "$u" >/dev/null 2>&1 || rc=1; fi
  done < <(systemctl list-units --type=service --state=active --no-legend --plain 'php*fpm*' 2>/dev/null)
  return $rc
}

reload_webs() {
  local u rc=0
  for u in httpd apache2 nginx; do
    if svc_on "$u"; then
      systemctl reload "$u" >/dev/null 2>&1 || systemctl restart "$u" >/dev/null 2>&1 || rc=1
    fi
  done
  return $rc
}

# run_restart <xml_changed 0|1>
run_restart() {
  local xml="$1" rc=0
  case "$STACK" in
    lsws)
      if (( LS_RUNNING )); then
        (( xml )) && { restart_litespeed || rc=1; }
        kill_lsphp
      else
        warn "LiteSpeed is not running; nothing to restart."
      fi ;;
    ols) kill_lsphp ;;
    fpm|other) restart_php_fpm || rc=1; reload_webs || rc=1 ;;
    *) warn "No running web service detected. Restart PHP manually." ;;
  esac
  return $rc
}

# ============================================================
# MENU 1: PHP tuning
# ============================================================
menu_php() {
  local xml=0
  echo "$SEP"
  info "PHP tuning"
  if [ ${#PHP_PATHS[@]} -eq 0 ]; then fail "No PHP installations found (${LOCAL_DIR}/php*/lib/php.ini)."; return 1; fi
  row "Detected stack" "$STACK_LABEL"
  if [ "$STACK" = "lsws" ]; then
    row "Will change" "php.ini + LiteSpeed XML limits"
  else
    row "Will change" "php.ini only"
  fi
  echo "$SEP"

  choose_php_mode
  echo "$SEP"
  while true; do
    read -r -p "Set timezone [Asia/Tehran or UTC]: " input
    timezone=${input:-"Asia/Tehran"}
    if tz_valid "$timezone"; then ok "Timezone '${CYAN}${timezone}${RESET}' is valid."; break
    else fail "Invalid timezone: ${RED}${timezone}${RESET}"; fi
  done
  echo "$SEP"
  select_targets || return 1

  if [ "$STACK" = "lsws" ]; then
    xml=1
    echo "$SEP"
    calc_tunable "LiteSpeed lsphp php-fpm Apache nginx"
    plan_lsws
    print_lsws_plan
  fi

  echo "$SEP"
  info "Summary"
  print_php_values
  if (( ! DRY_RUN )); then
    confirm "Apply the changes now?" || { info "Aborted, nothing changed."; return 0; }
  fi

  echo "$SEP"
  if ! apply_php; then
    fail "PHP update failed, restoring this run's backups."
    rollback_component php
    return 1
  fi
  if (( xml )); then
    if ! apply_lsws; then
      fail "LiteSpeed update failed; php.ini changes are kept."
      xml=0
    fi
  fi

  if (( ! DRY_RUN )); then
    echo "$SEP"
    info "Restarting..."
    if run_restart "$xml"; then
      ok "Restart step finished"
    else
      fail "Restart failed. Rolling back PHP and LiteSpeed configs of this run..."
      rollback_component php
      rollback_component lsws
      run_restart "$xml" || warn "Services still not healthy after rollback, check them manually."
      return 1
    fi
  fi
  echo "$SEP"
  (( DRY_RUN )) && echo -e "${GREEN}Dry-run finished. No files were modified.${RESET}" || echo -e "${GREEN}✅ PHP tuning finished.${RESET}"
  return 0
}

# ============================================================
# MENU 2: Database tuning (beta)
# ============================================================
declare -A CUR=()
declare -a DB_KEYS=()
DB_USE_INST=0; DB_USE_REDO=0
SIZE_KEYS=" innodb_buffer_pool_size innodb_log_file_size innodb_redo_log_capacity innodb_log_buffer_size tmp_table_size max_heap_table_size key_buffer_size "

db_rules() {
  DB_USE_INST=0; DB_USE_REDO=0
  if [ "$DB_FLAVOR" = "MySQL" ]; then
    DB_USE_INST=1
    ver_ge "$DB_VERSION" 8.0.30 && DB_USE_REDO=1
  elif [ "$DB_FLAVOR" = "MariaDB" ]; then
    ver_ge "$DB_VERSION" 10.5.0 || DB_USE_INST=1
  fi
  DB_KEYS=(innodb_buffer_pool_size)
  (( DB_USE_INST )) && DB_KEYS+=(innodb_buffer_pool_instances)
  if (( DB_USE_REDO )); then DB_KEYS+=(innodb_redo_log_capacity); else DB_KEYS+=(innodb_log_file_size); fi
  DB_KEYS+=(innodb_log_buffer_size innodb_flush_method max_connections thread_cache_size
            table_open_cache table_definition_cache tmp_table_size max_heap_table_size key_buffer_size)
  (( TOTAL_RAM < 2048 )) && DB_KEYS+=(performance_schema)
  return 0
}

# db_calc <C|B|P> <share %>  -> PV_<p>_<key> variables
db_calc() {
  local p="$1" share="$2" b pool unit inst=1 log redo logbuf tier tmp keyb toc tdc thr rem cm maxc
  b=$(( TUNABLE * share / 100 ))
  if   (( TOTAL_RAM < 1536  )); then tier=100; tmp=32;  toc=2000
  elif (( TOTAL_RAM < 4096  )); then tier=200; tmp=64;  toc=4000
  elif (( TOTAL_RAM < 8192  )); then tier=300; tmp=128; toc=6000
  elif (( TOTAL_RAM < 16384 )); then tier=500; tmp=128; toc=8000
  else                               tier=800; tmp=256; toc=10000
  fi
  if   (( TOTAL_RAM < 1536  )); then keyb=16
  elif (( TOTAL_RAM < 4096  )); then keyb=32
  elif (( TOTAL_RAM < 16384 )); then keyb=64
  else                               keyb=128
  fi
  (( TOTAL_RAM < 4096 )) && logbuf=16 || logbuf=64
  tdc=$(clamp $(( toc / 2 )) 1000 4000)
  thr=$(clamp $(( CPU_CORES * 8 )) 16 64)

  pool=$(( b * 60 / 100 )); (( pool < 128 )) && pool=128
  if (( DB_USE_INST )); then
    inst=1; (( pool >= 1024 )) && inst=$(clamp "$CPU_CORES" 1 8)
    unit=128; (( pool >= 1024 )) && unit=$(( 128 * inst ))
  else
    inst=0; unit=64
  fi
  pool=$(( pool / unit * unit )); (( pool < 128 )) && pool=128

  log=$(clamp $(( pool / 4 )) 64 2048)
  redo=$(clamp $(( pool / 2 )) 256 4096)
  rem=$(( b - pool - keyb - logbuf - 128 ))
  cm=$(( rem / 3 )); (( cm < 50 )) && cm=50
  maxc=$(( cm < tier ? cm : tier ))

  printf -v "PV_${p}_budget"                       '%s'  "$b"
  printf -v "PV_${p}_innodb_buffer_pool_size"      '%sM' "$pool"
  printf -v "PV_${p}_innodb_buffer_pool_instances" '%s'  "$inst"
  printf -v "PV_${p}_innodb_log_file_size"         '%sM' "$log"
  printf -v "PV_${p}_innodb_redo_log_capacity"     '%sM' "$redo"
  printf -v "PV_${p}_innodb_log_buffer_size"       '%sM' "$logbuf"
  printf -v "PV_${p}_innodb_flush_method"          '%s'  "O_DIRECT"
  printf -v "PV_${p}_max_connections"              '%s'  "$maxc"
  printf -v "PV_${p}_thread_cache_size"            '%s'  "$thr"
  printf -v "PV_${p}_table_open_cache"             '%s'  "$toc"
  printf -v "PV_${p}_table_definition_cache"       '%s'  "$tdc"
  printf -v "PV_${p}_tmp_table_size"               '%sM' "$tmp"
  printf -v "PV_${p}_max_heap_table_size"          '%sM' "$tmp"
  printf -v "PV_${p}_key_buffer_size"              '%sM' "$keyb"
  printf -v "PV_${p}_performance_schema"           '%s'  "OFF"
}

# Values the config files currently set (not the live server)
load_current_db() {
  local line k v
  CUR=()
  if have my_print_defaults; then
    while IFS= read -r line; do
      case "$line" in
        --*=*) k=${line%%=*}; k=${k#--}; v=${line#*=}; k=${k//-/_}; CUR["$k"]=$v ;;
      esac
    done < <(my_print_defaults mysqld mariadbd server 2>/dev/null)
  elif [ -f "$DB_CNF" ]; then
    while IFS=$'\t' read -r k v; do
      [ -n "$k" ] && CUR["$k"]=$v
    done < <(awk '
      /^[[:space:]]*\[/ { sec=$0; gsub(/[][ \t]/,"",sec); ok=(sec=="mysqld"||sec=="mariadbd"||sec=="server"); next }
      ok && /^[[:space:]]*[A-Za-z_-]+[[:space:]]*=/ {
        line=$0; sub(/[[:space:]]*#.*$/,"",line)
        k=line; sub(/=.*/,"",k); gsub(/[[:space:]]/,"",k); gsub(/-/,"_",k)
        v=substr(line,index(line,"=")+1); gsub(/^[[:space:]]+|[[:space:]]+$/,"",v)
        print k "\t" v
      }' "$DB_CNF")
  fi
  return 0
}

cmp_num() {   # key value -> number (MB for sizes) or nothing
  local k="$1" v="$2"
  case "$SIZE_KEYS" in
    *" $k "*) [[ "$v" =~ ^[0-9]+[KkMmGg]?$ ]] && to_mb "$v" ;;
    *)        [[ "$v" =~ ^[0-9]+$ ]] && echo "$v" ;;
  esac
  return 0
}

print_db_compare() {
  local k cur var c b pp cn pn mark val p
  printf "  %-30s %-14s %-14s %-14s %-14s\n" "Setting" "Current" "Conservative" "Balanced" "Performance"
  for k in "${DB_KEYS[@]}"; do
    cur="${CUR[$k]:-(default)}"
    cn=""; [ "$cur" != "(default)" ] && cn=$(cmp_num "$k" "$cur")
    printf "  %-30s %-14s" "$k" "$cur"
    for p in C B P; do
      var="PV_${p}_${k}"; val="${!var}"; mark=""
      pn=$(cmp_num "$k" "$val")
      if [ -n "$cn" ] && [ -n "$pn" ] && (( pn < cn )); then mark=" !"; fi
      printf " %-14s" "${val}${mark}"
    done
    echo
  done
  printf "  %-30s %-14s %-14s %-14s %-14s\n" "DB budget (MB)" "-" "${PV_C_budget}" "${PV_B_budget}" "${PV_P_budget}"
  echo "  '!' = profile value is lower than the value your config sets now."
}

build_db_block() {   # profile letter, label
  local p="$1" label="$2" k var
  echo "# BEGIN smart-php-tuner (profile=${label}, RAM=${TOTAL_RAM}MB, DB budget=$(eval echo "\${PV_${p}_budget}")MB)"
  echo "[mysqld]"
  for k in "${DB_KEYS[@]}"; do
    var="PV_${p}_${k}"
    echo "$k = ${!var}"
  done
  echo "# END smart-php-tuner"
}

apply_db_profile() {   # letter label
  local p="$1" label="$2"
  begin_edit db "$DB_CNF" || return 1
  sed -i --follow-symlinks '/^# BEGIN smart-php-tuner/,/^# END smart-php-tuner/d' "$EDIT_FILE"
  if [ -s "$EDIT_FILE" ] && [ -n "$(tail -c1 "$EDIT_FILE")" ]; then echo >> "$EDIT_FILE"; fi
  build_db_block "$p" "$label" >> "$EDIT_FILE"
  end_edit "$DB_CNF"
  if (( ! DRY_RUN )); then
    chmod 644 "$DB_CNF" 2>/dev/null || true
    if [ "$DB_FLAVOR" = "MySQL" ] && ver_ge "$DB_VERSION" 8.0.16 && [ -n "$DB_BIN" ]; then
      if ! "$DB_BIN" --validate-config >/dev/null 2>&1; then
        fail "MySQL rejected the generated config, restoring the backup."
        rollback_component db
        return 1
      fi
      ok "Config validated with --validate-config"
    else
      warn "No config validation available for this server; test the restart in a quiet window."
    fi
  fi
  return 0
}

menu_db() {
  local np choice p label share
  echo "$SEP"
  info "Database tuning (beta)"
  if [ -z "$DB_BIN" ] && [ -z "$DB_CNF" ]; then fail "No MySQL/MariaDB binary or config file found."; return 1; fi
  if [ -n "$DB_BIN" ]; then row "Server" "$DB_FLAVOR $DB_VERSION (${DB_UNIT:-unit unknown})"; fi

  if [ -z "$DB_CNF" ]; then
    warn "No my.cnf found (looked in ${ETC_DIR}/my.cnf and ${ETC_DIR}/mysql/my.cnf)."
    confirm "Create a new config file?" || return 0
    read -r -p "Path [${ETC_DIR}/my.cnf]: " np
    np=${np:-${ETC_DIR}/my.cnf}
    if [[ "$np" != /* || ! -d "$(dirname "$np")" ]]; then fail "Invalid path: $np"; return 1; fi
    DB_CNF=$np
    ok "Will create: $DB_CNF"
  else
    row "Config file" "$DB_CNF"
  fi
  [ -n "$DB_BIN" ] || warn "Server binary not found; using the most conservative option set."

  db_rules
  echo "$SEP"
  calc_tunable "MySQL/MariaDB"
  db_calc C 25; db_calc B 40; db_calc P 60
  load_current_db
  echo "$SEP"
  info "Current config values vs profiles (config files, not the live server)"
  print_db_compare
  echo "$SEP"
  echo -e "${CYAN}Select profile:${RESET}"
  echo "  1) Conservative  (25% of tunable RAM)"
  echo "  2) Balanced      (40% of tunable RAM)"
  echo "  3) Performance   (60% of tunable RAM, database-heavy servers)"
  echo "  0) Cancel"
  read -r -p "Enter choice [0]: " choice
  case "${choice:-0}" in
    1) p=C; label="conservative"; share=25 ;;
    2) p=B; label="balanced";     share=40 ;;
    3) p=P; label="performance";  share=60 ;;
    *) info "Cancelled, nothing changed."; return 0 ;;
  esac
  if (( ! DRY_RUN )); then
    confirm "Write the ${label} profile to ${DB_CNF}?" || { info "Aborted, nothing changed."; return 0; }
  fi
  if apply_db_profile "$p" "$label"; then
    echo "$SEP"
    if (( DRY_RUN )); then
      echo -e "${GREEN}Dry-run finished. No files were modified.${RESET}"
    else
      ok "Config saved: ${DB_CNF}"
      warn "The database was NOT restarted. Restart it when it is safe to do so:"
      echo -e "    ${CYAN}systemctl restart ${DB_UNIT:-mysql}${RESET}"
      echo "    If it fails to start, restore the backup from menu 3."
    fi
  fi
  return 0
}

# ============================================================
# MENU 3: Backup / rollback manager
# ============================================================
sorted_backups() {   # target -> backup paths, newest first (by timestamp in the name)
  local t="$1" f s
  for f in "${t}".backup-* "${t}".pre-restore-*; do
    [ -f "$f" ] || continue
    s=${f##*.backup-}; s=${s##*.pre-restore-}
    printf '%s\t%s\n' "$s" "$f"
  done | sort -r | cut -f2-
}

# safe_restore <backup> <target>
safe_restore() {
  local b="$1" t="$2" ts tmp ref pre
  ts=$(date +%F-%H%M%S)
  if (( DRY_RUN )); then info "Dry-run: would restore $b -> $t"; return 0; fi
  ref="$b"; [ -f "$t" ] && ref="$t"
  if [ -f "$t" ]; then
    pre=$(unique_path "${t}.pre-restore-${ts}")
    cp -p "$t" "$pre" || { fail "Could not save the current file first."; return 1; }
    echo -e "${YELLOW}Current file saved as:${RESET} ${pre}"
  fi
  tmp=$(mktemp "${t}.restore.XXXXXX") || { fail "Could not create a temp file next to the target."; return 1; }
  if cat "$b" > "$tmp" \
     && chown --reference="$ref" "$tmp" 2>/dev/null; then :; fi
  chmod --reference="$ref" "$tmp" 2>/dev/null || true
  if ! mv -f "$tmp" "$t"; then rm -f "$tmp"; fail "Restore failed, the original file is untouched."; return 1; fi
  ok "Restored: $t"
  return 0
}

backup_section() {   # php | lsws | db
  local sec="$1" f n i pick t choice b ts kind sz
  local -a cands=() files=()
  case "$sec" in
    php)  for f in ${PHP_PATHS[@]+"${PHP_PATHS[@]}"}; do cands+=("$f"); done ;;
    lsws) cands=("$LS_ROOT/conf/httpd_config.xml") ;;
    db)   if [ -n "$DB_CNF" ]; then cands=("$DB_CNF"); else cands=("${ETC_DIR}/my.cnf" "${ETC_DIR}/mysql/my.cnf"); fi ;;
  esac
  local -a withb=()
  for f in ${cands[@]+"${cands[@]}"}; do
    n=$(sorted_backups "$f" | wc -l)
    (( n > 0 )) && withb+=("$f")
  done
  if [ ${#withb[@]} -eq 0 ]; then warn "No backups found for this section."; return 0; fi

  t="${withb[0]}"
  if [ ${#withb[@]} -gt 1 ]; then
    echo -e "${CYAN}Files with backups:${RESET}"
    i=1; for f in "${withb[@]}"; do echo "  $i) $f ($(sorted_backups "$f" | wc -l) backups)"; i=$((i+1)); done
    read -r -p "Select file [1]: " pick; pick=${pick:-1}
    if ! [[ "$pick" =~ ^[0-9]+$ ]] || (( pick < 1 || pick > ${#withb[@]} )); then fail "Invalid selection."; return 0; fi
    t="${withb[$((pick-1))]}"
  fi

  mapfile -t files < <(sorted_backups "$t")
  echo -e "${CYAN}Backups for${RESET} $t ${CYAN}(newest first):${RESET}"
  i=1
  for b in "${files[@]}"; do
    ts=${b##*.backup-}; ts=${ts##*.pre-restore-}
    kind="backup"; [[ "$b" == *.pre-restore-* ]] && kind="pre-restore"
    sz=$(stat -c %s "$b" 2>/dev/null || echo "?")
    printf "  %2d) %-18s %-12s %s bytes\n" "$i" "$ts" "$kind" "$sz"
    i=$((i+1))
  done
  read -r -p "Select backup number (0 = cancel): " choice
  if [ "${choice:-0}" = "0" ]; then return 0; fi
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#files[@]} )); then fail "Invalid selection."; return 0; fi
  b="${files[$((choice-1))]}"

  echo -e "${CYAN}Changes if you restore${RESET} $b ${CYAN}(- current, + backup):${RESET}"
  if [ -f "$t" ]; then
    diff -u "$t" "$b" | head -80 | sed 's/^/    /' || true
    [ "$(diff -u "$t" "$b" | wc -l)" -gt 80 ] && echo "    ... (diff truncated)"
  else
    echo "    (current file does not exist; the backup will be created as the new file)"
  fi
  if (( ! DRY_RUN )); then confirm "Restore this backup?" || { info "Cancelled."; return 0; }; fi
  safe_restore "$b" "$t" || return 0

  if (( DRY_RUN )); then return 0; fi
  case "$sec" in
    php)
      if confirm "Restart PHP services now?"; then
        if run_restart 0; then ok "Services restarted"; else warn "Restart reported a problem, check the services."; fi
      fi ;;
    lsws)
      if confirm "Restart LiteSpeed gracefully now?"; then
        if (( LS_RUNNING )) && restart_litespeed; then ok "LiteSpeed restarted"; else warn "LiteSpeed restart failed or it is not running."; fi
      fi ;;
    db)
      warn "The database was NOT restarted. Restart it when it is safe to do so:"
      echo -e "    ${CYAN}systemctl restart ${DB_UNIT:-mysql}${RESET}" ;;
  esac
  return 0
}

menu_backup() {
  local s
  while true; do
    echo "$SEP"
    info "Backup / rollback manager"
    echo "  1) PHP (php.ini)"
    echo "  2) LiteSpeed (httpd_config.xml)"
    echo "  3) Database (my.cnf)"
    echo "  0) Back"
    read -r -p "Select [0]: " s
    case "${s:-0}" in
      1) backup_section php ;;
      2) backup_section lsws ;;
      3) backup_section db ;;
      0) return 0 ;;
      *) warn "Invalid option." ;;
    esac
  done
}

# ============================================================
# MAIN
# ============================================================
echo -e "${CYAN}Smart Server Auto Tuner v7.0${RESET}"
(( DRY_RUN )) && echo -e "${WARN} DRY-RUN: nothing will be changed, only diffs are shown."
echo "$SEP"
detect_environment
print_overview

while true; do
  echo "$SEP"
  echo -e "${CYAN}Main menu:${RESET}"
  echo "  1) PHP tuning"
  echo "  2) Database tuning (beta)"
  echo "  3) Backup / rollback manager"
  echo "  0) Exit"
  if ! read -r -p "Select: " choice; then echo; break; fi
  case "${choice:-}" in
    1) menu_php ;;
    2) menu_db ;;
    3) menu_backup ;;
    0) break ;;
    *) warn "Invalid option." ;;
  esac
done
echo "$SEP"
echo -e "${GREEN}Bye.${RESET}"
