#!/usr/bin/env bash
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive

# ---------- paths ----------
USER_DB="/etc/vps_managed_users.list"
DNS_CONF="/etc/vps_dnstt.conf"
DNSTT_BIN="/usr/local/bin/dnstt-server"
DNSTT_KEY="/root/dnstt_server.key"
DNSTT_PUB="/root/dnstt_server.pub"
DNSTT_SVC="/etc/systemd/system/dnstt.service"
LIMITS_CONF="/etc/security/limits.d/vps-ssh-limits.conf"
MSG_FILE="/etc/vps_server_message.txt"
SSHD_CONF="/etc/ssh/sshd_config"
SSHD_DROPIN="/etc/ssh/sshd_config.d/00-turbo-tunnel.conf"
MIN_UID=1000
DEFAULT_MAX_CONN=2
BRAND="𝕋𝕦𝕣𝕓𝕠 𝕋𝕦𝕟𝕟𝕖𝕝"

META_EXP=""
META_GB=""
META_CONN=""

# ---------- colors (disabled when not a terminal) ----------
if [ -t 1 ] && [ "${TERM:-dumb}" != "dumb" ]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'
  C_MAGENTA=$'\033[35m'
  C_CYAN=$'\033[36m'
  C_WHITE=$'\033[97m'
  C_GRAY=$'\033[90m'
else
  C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW=""
  C_BLUE="" C_MAGENTA="" C_CYAN="" C_WHITE="" C_GRAY=""
fi

WIDTH=62

# ---------- UI helpers ----------
line()   { printf "${C_CYAN}%s${C_RESET}\n" "$(printf '═%.0s' $(seq 1 $WIDTH))"; }
thin()   { printf "${C_GRAY}%s${C_RESET}\n" "$(printf '─%.0s' $(seq 1 $WIDTH))"; }
ok()     { printf "  ${C_GREEN}✔${C_RESET} %s\n" "$*"; }
warn()   { printf "  ${C_YELLOW}⚠${C_RESET} %s\n" "$*"; }
err()    { printf "  ${C_RED}✖${C_RESET} %s\n" "$*"; }
info()   { printf "  ${C_BLUE}ℹ${C_RESET} %s\n" "$*"; }
title()  {
  echo ""
  printf "${C_MAGENTA}${C_BOLD}▌ %s${C_RESET}\n" "$*"
  thin
}
pause()  { echo ""; read -r -p "$(printf "${C_GRAY}Press Enter to continue...${C_RESET}")" _; }

# ---------- brand banner ----------
brand_banner() {
  echo ""
  printf "${C_CYAN}${C_BOLD}%s${C_RESET}\n" "  ▀█▀  █ █  █▀█  █▀▄  █▀█"
  printf "${C_BLUE}${C_BOLD}%s${C_RESET}\n" "   █   █ █  █▀▄  █▀▄  █ █"
  printf "${C_BLUE}${C_BOLD}%s${C_RESET}\n" "   █   ▀▀▀  ▀ ▀  ▀▀   ▀▀▀"
  echo ""
  printf "${C_MAGENTA}${C_BOLD}%s${C_RESET}\n" "  ▀█▀  █ █  █▄ █  █▄ █  █▀▀  █        █▄ ▄█  █▄ ▄█"
  printf "${C_MAGENTA}${C_BOLD}%s${C_RESET}\n" "   █   █ █  █ ▀█  █ ▀█  ██▄  █        █ ▀ █  █ ▀ █"
  printf "${C_YELLOW}${C_BOLD}%s${C_RESET}\n" "   █   ▀▀▀  ▀  ▀  ▀  ▀  ▀▀▀  ▀▀▀      ▀   ▀  ▀   ▀"
  printf "${C_GRAY}%*s◆ %s ◆${C_RESET}\n" 4 "" "$BRAND"
  echo ""
}

# ---------- basics ----------
require_root() {
  if [ "$EUID" -ne 0 ]; then
    err "Run this script as root (sudo)."
    exit 1
  fi
}

ensure_files() {
  mkdir -p "$(dirname "$LIMITS_CONF")" /etc/ssh/sshd_config.d
  touch "$USER_DB" "$LIMITS_CONF"
  chmod 600 "$USER_DB"
  chmod 644 "$LIMITS_CONF"
}

apt_install() {
  apt-get update -qq >/dev/null 2>&1
  apt-get install -y -qq \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold \
    "$@"
}

# ---------- firewall helpers ----------
ufw_active() {
  command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep "Status: active" >/dev/null
}

open_fw() { # e.g. 5300/udp
  if ufw_active; then
    if ufw allow "$1" >/dev/null 2>&1; then
      ok "ufw: allowed $1"
    else
      warn "ufw: could not allow $1"
    fi
  fi
}

# ---------- validation ----------
is_uint()      { [[ "$1" =~ ^[0-9]+$ ]]; }
valid_user()   { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }
valid_domain() { [[ "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }

valid_upstream() {
  [[ "$1" == *:* ]] || return 1
  local host="${1%:*}" port="${1##*:}"
  [[ "$host" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

# Errors inside $(...) must go to stderr, otherwise they get captured as the value.
read_username() {
  local u
  read -r -p "  $(printf "${C_CYAN}›${C_RESET}") $1" u
  if ! valid_user "$u"; then
    err "Invalid username. Use lowercase letters, digits, _ or -; start with a letter or _; max 32 chars." >&2
    return 1
  fi
  printf '%s' "$u"
}

read_uint() { # prompt default
  local v
  while true; do
    read -r -p "  $(printf "${C_CYAN}›${C_RESET}") $1 ${C_GRAY}[$2]${C_RESET}: " v
    v="${v:-$2}"
    if is_uint "$v"; then
      printf '%s' "$v"
      return 0
    fi
    err "Please enter a whole number (0 or more)." >&2
  done
}

is_protected_user() {
  local u="$1" uid
  [ "$u" = "root" ] && return 0
  uid=$(id -u "$u" 2>/dev/null) || return 1
  [ "$uid" -lt "$MIN_UID" ]
}

# ---------- managed-user DB ----------
get_meta() {
  local entry
  entry=$(grep "^$1:" "$USER_DB" | tail -n1) || true
  [ -z "$entry" ] && return 1
  IFS=: read -r _ META_EXP META_GB META_CONN <<< "$entry"
  return 0
}

save_meta() { # user exp gb conn
  local tmp
  tmp=$(mktemp)
  grep -v "^$1:" "$USER_DB" > "$tmp" || true
  echo "$1:$2:$3:$4" >> "$tmp"
  mv "$tmp" "$USER_DB"
  chmod 600 "$USER_DB"
}

remove_meta() {
  local tmp
  tmp=$(mktemp)
  grep -v "^$1:" "$USER_DB" > "$tmp" || true
  mv "$tmp" "$USER_DB"
  chmod 600 "$USER_DB"
}

set_max_connections() { # user max
  local u="$1" max="$2" tmp
  tmp=$(mktemp)
  grep -Ev "^${u}[[:space:]]+hard[[:space:]]+maxlogins" "$LIMITS_CONF" > "$tmp" || true
  if [ "$max" -gt 0 ]; then
    echo "${u}        hard    maxlogins     ${max}" >> "$tmp"
  fi
  mv "$tmp" "$LIMITS_CONF"
  chmod 644 "$LIMITS_CONF"
}

# ---------- sshd: make sure password login works ----------
reload_sshd() {
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
}

ensure_sshd_auth() {
  local eff
  if [ ! -f "$SSHD_DROPIN" ]; then
    cat > "$SSHD_DROPIN" <<'EOF'
# Managed by Turbo Tunnel MM
PasswordAuthentication yes
KbdInteractiveAuthentication yes
AllowTcpForwarding yes
EOF
    if ! sshd -t 2>/dev/null; then
      rm -f "$SSHD_DROPIN"
      err "sshd config test failed. Password login not changed."
      return 1
    fi
    reload_sshd
  fi

  eff=$(sshd -T 2>/dev/null | awk '$1=="passwordauthentication" {print $2}')
  if [ "$eff" = "yes" ]; then
    ok "sshd password login: enabled"
    return 0
  fi
  warn "sshd password login is '${eff:-unknown}'. Check /etc/ssh/sshd_config.d/ for a conflicting setting."
  return 1
}

# ---------- header ----------
show_header() {
  clear 2>/dev/null || true
  local os_info mem_used uptime_info load_info user_count dns_status dns_color

  os_info=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Linux}" || uname -s)
  mem_used=$(free -m 2>/dev/null | awk '/Mem:/ {printf "%.1f%% (%d/%dMB)", ($3/$2)*100, $3, $2}')
  uptime_info=$(uptime -p 2>/dev/null | sed 's/^up //')
  load_info=$(awk '{print $1, $2, $3}' /proc/loadavg 2>/dev/null)
  user_count=$(grep -c . "$USER_DB" 2>/dev/null)

  if systemctl is-active --quiet dnstt 2>/dev/null; then
    dns_status="ACTIVE";  dns_color="$C_GREEN"
  elif [ -f "$DNSTT_BIN" ] || [ -f "$DNSTT_SVC" ]; then
    dns_status="STOPPED"; dns_color="$C_YELLOW"
  else
    dns_status="OFF";     dns_color="$C_GRAY"
  fi

  brand_banner
  line

  printf "  ${C_MAGENTA}OS${C_RESET}      %s\n"        "${os_info:-Unknown}"
  printf "  ${C_MAGENTA}Memory${C_RESET}  %s\n"        "${mem_used:-N/A}"
  printf "  ${C_MAGENTA}Uptime${C_RESET}  %s  ${C_GRAY}│${C_RESET}  Load %s\n" "${uptime_info:-N/A}" "${load_info:-N/A}"
  printf "  ${C_MAGENTA}Users${C_RESET}   %s SSH accounts  ${C_GRAY}│${C_RESET}  DNSTT: ${dns_color}${C_BOLD}%s${C_RESET}\n" \
    "${user_count:-0}" "$dns_status"

  thin
  printf "  ${C_CYAN}[1]${C_RESET} Create SSH User        ${C_CYAN}[6]${C_RESET} List Managed Users\n"
  printf "  ${C_CYAN}[2]${C_RESET} Delete SSH User        ${C_CYAN}[7]${C_RESET} Service & Port Status\n"
  printf "  ${C_CYAN}[3]${C_RESET} Renew SSH User         ${C_CYAN}[8]${C_RESET} Setup UDP 53 → 5300\n"
  printf "  ${C_CYAN}[4]${C_RESET} Lock SSH User          ${C_CYAN}[9]${C_RESET} Protocol Manager (DNS NS)\n"
  printf "  ${C_CYAN}[5]${C_RESET} Unlock SSH User        ${C_CYAN}[M]${C_RESET} %s\n" "$BRAND"
  printf "                                ${C_RED}[0]${C_RESET} Exit\n"
  line
}

# ---------- user table ----------
print_user_table() {
  if [ ! -s "$USER_DB" ]; then
    info "No users found."
    return 1
  fi

  printf "  ${C_GRAY}%-4s %-16s %-12s %-8s %-8s %-10s %s${C_RESET}\n" \
    "NO" "USER" "EXPIRY" "GB" "MAXCONN" "SESSIONS" "STATUS"
  thin

  local n=0 u exp gb conn status sess color
  while IFS=: read -r u exp gb conn; do
    [ -z "$u" ] && continue
    n=$((n+1))
    status="OK";  color="$C_GREEN"
    if ! id "$u" &>/dev/null; then
      status="MISSING"; color="$C_RED"
    elif passwd -S "$u" 2>/dev/null | awk '{print $2}' | grep '^L' >/dev/null; then
      status="LOCKED";  color="$C_YELLOW"
    fi
    sess=$(who 2>/dev/null | awk -v u="$u" '$1==u {n++} END {print n+0}')
    printf "  %-4s %-16s %-12s %-8s %-8s %-10s ${color}%s${C_RESET}\n" \
      "$n" "$u" "${exp:-N/A}" "${gb:-0}" "${conn:-0}" "$sess" "$status"
  done < "$USER_DB"
  return 0
}

# ---------- SSH user management ----------
create_ssh_user() {
  local u p p2 days gb conn exp
  title "Create SSH User"

  u=$(read_username "Username: ") || return
  if is_protected_user "$u"; then
    err "'$u' is a system account. Refusing."
    return
  fi

  read -r -p "  $(printf "${C_CYAN}›${C_RESET}") Password: " p
  [ -z "$p" ] && { err "Password is required."; return; }
  read -r -p "  $(printf "${C_CYAN}›${C_RESET}") Confirm password: " p2
  [ "$p" != "$p2" ] && { err "Passwords do not match."; return; }

  days=$(read_uint "Expiry days (0 = unlimited)" 30)
  gb=$(read_uint "Data limit GB (0 = unlimited, NOT enforced)" 0)
  conn=$(read_uint "Max connections (0 = unlimited)" "$DEFAULT_MAX_CONN")

  if ! id "$u" &>/dev/null; then
    useradd -m -s /usr/sbin/nologin "$u" || { err "useradd failed."; return; }
  fi

  printf '%s:%s\n' "$u" "$p" | chpasswd || { err "Could not set password."; return; }
  usermod -U "$u" 2>/dev/null || true

  if [ "$days" -gt 0 ]; then
    exp=$(date -d "+${days} days" +%Y-%m-%d) || { err "Invalid days value."; return; }
    chage -E "$exp" "$u"
  else
    exp="Unlimited"
    chage -E -1 "$u"
  fi

  set_max_connections "$u" "$conn"
  save_meta "$u" "$exp" "$gb" "$conn"
  ensure_sshd_auth

  echo ""
  ok "SSH account created / updated"
  thin
  printf "  ${C_GRAY}Username${C_RESET}         %s\n" "$u"
  printf "  ${C_GRAY}Password${C_RESET}         %s\n" "$p"
  printf "  ${C_GRAY}Expiry${C_RESET}           %s\n" "$exp"
  printf "  ${C_GRAY}GB Limit${C_RESET}         %s GB ${C_GRAY}(not enforced)${C_RESET}\n" "$gb"
  printf "  ${C_GRAY}Max connections${C_RESET}  %s\n" "$conn"
}

delete_ssh_user() {
  local u c
  title "Delete SSH User"

  if ! print_user_table; then
    return
  fi
  echo ""

  u=$(read_username "Delete username: ") || return
  if ! id "$u" &>/dev/null; then
    warn "User '$u' not found."
    return
  fi
  if is_protected_user "$u"; then
    err "Refusing to delete system account '$u'."
    return
  fi

  read -r -p "  $(printf "${C_RED}›${C_RESET}") Type the username again to confirm: " c
  [ "$c" != "$u" ] && { info "Cancelled."; return; }

  pkill -KILL -u "$u" 2>/dev/null || true
  userdel -r "$u" 2>/dev/null || userdel "$u" 2>/dev/null || true

  if id "$u" &>/dev/null; then
    err "'$u' still exists. Check running processes and try again."
    return
  fi

  remove_meta "$u"
  set_max_connections "$u" 0
  ok "Deleted '$u'."
}

renew_ssh_user() {
  local u days gb conn exp cur_gb=0 cur_conn="$DEFAULT_MAX_CONN"
  title "Renew SSH User"

  u=$(read_username "Renew username: ") || return
  if ! id "$u" &>/dev/null; then
    warn "User '$u' not found."
    return
  fi
  if is_protected_user "$u"; then
    err "'$u' is a system account."
    return
  fi

  if get_meta "$u"; then
    cur_gb="${META_GB:-0}"
    cur_conn="${META_CONN:-$DEFAULT_MAX_CONN}"
  fi

  days=$(read_uint "Add days" 30)
  if [ "$days" -eq 0 ]; then
    err "Days must be at least 1."
    return
  fi
  gb=$(read_uint "GB limit (not enforced)" "$cur_gb")
  conn=$(read_uint "Max connections (0 = unlimited)" "$cur_conn")

  exp=$(date -d "+${days} days" +%Y-%m-%d) || { err "Invalid days value."; return; }
  chage -E "$exp" "$u"
  usermod -U "$u" 2>/dev/null || true
  set_max_connections "$u" "$conn"
  save_meta "$u" "$exp" "$gb" "$conn"

  ok "Renewed '$u' until $exp  ${C_GRAY}(GB: ${gb}, Max conn: ${conn})${C_RESET}"
}

lock_ssh_user() {
  local u
  title "Lock SSH User"

  u=$(read_username "Lock username: ") || return
  if ! id "$u" &>/dev/null; then
    warn "User '$u' not found."
    return
  fi
  if is_protected_user "$u"; then
    err "'$u' is a system account."
    return
  fi

  usermod -L "$u"
  chage -E 0 "$u"
  pkill -KILL -u "$u" 2>/dev/null || true
  ok "Locked '$u'  ${C_GRAY}(password disabled, account expired, sessions killed)${C_RESET}"
}

unlock_ssh_user() {
  local u
  title "Unlock SSH User"

  u=$(read_username "Unlock username: ") || return
  if ! id "$u" &>/dev/null; then
    warn "User '$u' not found."
    return
  fi
  if is_protected_user "$u"; then
    err "'$u' is a system account."
    return
  fi

  usermod -U "$u"
  if get_meta "$u" && [ "$META_EXP" != "Unlimited" ]; then
    chage -E "$META_EXP" "$u"
  else
    chage -E -1 "$u"
  fi
  ok "Unlocked '$u'."
}

list_users() {
  title "Managed SSH Users"
  if print_user_table; then
    echo ""
    info "GB limit is stored only and is not enforced."
  fi
}

# ---------- server message (SSH banner) ----------
banner_active() {
  grep -qE "^[[:space:]]*Banner[[:space:]]+${MSG_FILE}[[:space:]]*$" "$SSHD_CONF" 2>/dev/null
}

apply_banner() { # on | off
  local backup
  backup="${SSHD_CONF}.bak.$(date +%s)"
  cp "$SSHD_CONF" "$backup" || { err "Could not back up $SSHD_CONF."; return 1; }

  sed -i -E '/^[[:space:]#]*Banner[[:space:]]/d' "$SSHD_CONF"
  if [ "$1" = "on" ]; then
    echo "Banner $MSG_FILE" >> "$SSHD_CONF"
  fi

  if ! sshd -t 2>/dev/null; then
    cp "$backup" "$SSHD_CONF"
    err "sshd config test failed. Changes reverted."
    return 1
  fi

  reload_sshd
  return 0
}

show_current_message() {
  if [ -s "$MSG_FILE" ] && banner_active; then
    ok "$BRAND message is ${C_GREEN}ON${C_RESET}"
    thin
    sed 's/^/  /' "$MSG_FILE"
    thin
  else
    warn "$BRAND message is ${C_YELLOW}OFF${C_RESET}"
  fi
}

set_brand_message() {
  clear 2>/dev/null || true
  brand_banner
  line
  title "$BRAND Message"
  info "Users see this message when they connect (SSH / VPN tunnel)."
  echo ""
  show_current_message
  echo ""

  printf "  ${C_CYAN}[1]${C_RESET} Set / replace message\n"
  printf "  ${C_CYAN}[2]${C_RESET} Turn off message\n"
  printf "  ${C_RED}[0]${C_RESET} Back\n"
  read -r -p "  $(printf "${C_CYAN}›${C_RESET}") Select option: " m_opt

  case "$m_opt" in
    1)
      echo ""
      info "Type your message. Enter an empty line to finish."
      local msg="" l
      while IFS= read -r l; do
        [ -z "$l" ] && break
        msg+="$l"$'\n'
      done

      if [ -z "$msg" ]; then
        warn "Empty message. Nothing changed."
        return
      fi
      if [ "${#msg}" -gt 2000 ]; then
        err "Message is too long (max 2000 characters)."
        return
      fi

      printf '%s' "$msg" > "$MSG_FILE" || { err "Could not write $MSG_FILE."; return; }
      chmod 644 "$MSG_FILE"

      if apply_banner on; then
        ok "$BRAND message saved and enabled."
      fi
      ;;
    2)
      apply_banner off || return
      rm -f "$MSG_FILE"
      ok "$BRAND message turned off."
      ;;
    0) return ;;
    *) err "Invalid option." ;;
  esac
}

# ---------- status / ports ----------
redirect_exists() {
  iptables -t nat -C PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 5300 2>/dev/null
}

persist_iptables() {
  if ! command -v netfilter-persistent >/dev/null 2>&1; then
    info "Installing iptables-persistent..."
    echo "iptables-persistent iptables-persistent/autosave_v4 boolean true" | debconf-set-selections
    echo "iptables-persistent iptables-persistent/autosave_v6 boolean true" | debconf-set-selections
    apt_install iptables-persistent || { warn "Could not install iptables-persistent."; return; }
  fi

  if netfilter-persistent save >/dev/null 2>&1; then
    ok "iptables rules saved."
  else
    warn "Could not save iptables rules."
  fi
}

check_status() {
  title "Service & Port Status"

  if systemctl is-active --quiet ssh || systemctl is-active --quiet sshd; then
    ok "SSH       ${C_GREEN}active${C_RESET}"
  else
    err "SSH       ${C_RED}inactive${C_RESET}"
  fi

  if systemctl is-active --quiet dnstt; then
    ok "DNSTT     ${C_GREEN}active${C_RESET}"
  else
    err "DNSTT     ${C_RED}inactive${C_RESET}"
  fi

  if redirect_exists; then
    ok "UDP 53 → 5300  ${C_GREEN}set${C_RESET}"
  else
    warn "UDP 53 → 5300  ${C_YELLOW}not set${C_RESET}"
  fi

  local pa
  pa=$(sshd -T 2>/dev/null | awk '$1=="passwordauthentication" {print $2}')
  if [ "$pa" = "yes" ]; then
    ok "SSH password login  ${C_GREEN}enabled${C_RESET}"
  else
    err "SSH password login  ${C_RED}${pa:-unknown}${C_RESET}  ${C_GRAY}(menu 1 or re-run ensure)${C_RESET}"
  fi

  if ufw_active; then
    info "ufw is active. Required: 22/tcp, 53/udp, 5300/udp"
  fi

  echo ""
  printf "  ${C_GRAY}Listening ports (22, 53, 5300)${C_RESET}\n"
  thin
  ss -tulpn 2>/dev/null | grep -E ':(22|53|5300)\b' | sed 's/^/  /' || echo "  (none)"
}

setup_udp53() {
  title "Setup UDP 53 → 5300"

  if ! systemctl is-active --quiet dnstt; then
    warn "DNSTT is not running. Set it up first (menu 9 → 1)."
    return
  fi

  read -r -p "  $(printf "${C_CYAN}›${C_RESET}") Redirect UDP 53 → 5300? (y/N): " ans
  case "$ans" in
    y|Y) ;;
    *) info "Cancelled."; return ;;
  esac

  if redirect_exists; then
    info "Rule already exists."
  elif ! iptables -t nat -A PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 5300; then
    err "Could not add iptables rule."
    return
  else
    ok "Added UDP 53 → 5300 rule."
  fi

  open_fw 53/udp
  persist_iptables
}

# ---------- DNSTT ----------
read_conf_value() {
  [ -f "$DNS_CONF" ] || return 1
  grep -m1 "^$1=" "$DNS_CONF" | cut -d= -f2- | tr -d '"'
}

install_dns_ns() {
  local ns_dom upstream bin_url tmp expected actual

  title "Setup / Update DNS Name Server (DNSTT)"

  read -r -p "  $(printf "${C_CYAN}›${C_RESET}") NS domain (e.g. dnstt.example.com): " ns_dom
  valid_domain "$ns_dom" || { err "Invalid domain name."; return; }

  read -r -p "  $(printf "${C_CYAN}›${C_RESET}") Upstream target ${C_GRAY}[127.0.0.1:22]${C_RESET}: " upstream
  upstream="${upstream:-127.0.0.1:22}"
  valid_upstream "$upstream" || { err "Invalid upstream. Use host:port (e.g. 127.0.0.1:22)."; return; }

  case "$(uname -m)" in
    x86_64|amd64)  bin_url="https://dnstt.bamsoftware.com/dnstt-server-linux-amd64" ;;
    aarch64|arm64) bin_url="https://dnstt.bamsoftware.com/dnstt-server-linux-arm64" ;;
    *) bin_url="" ;;
  esac

  if [ -x "$DNSTT_BIN" ]; then
    ok "Existing binary found at $DNSTT_BIN, skipping download."
  else
    if [ -z "$bin_url" ]; then
      err "Unsupported architecture: $(uname -m). Place the binary manually at $DNSTT_BIN."
      return
    fi

    if ! command -v curl >/dev/null 2>&1; then
      info "Installing curl..."
      apt_install curl || { err "Could not install curl."; return; }
    fi

    info "Downloading DNSTT binary..."
    tmp=$(mktemp)
    if ! curl -fsSL --retry 2 "$bin_url" -o "$tmp"; then
      err "Download failed (DNS or network issue). Place the binary manually at $DNSTT_BIN, then retry."
      rm -f "$tmp"
      return
    fi

    read -r -p "  $(printf "${C_CYAN}›${C_RESET}") Expected SHA256 ${C_GRAY}(Enter to skip)${C_RESET}: " expected
    if [ -n "$expected" ]; then
      actual=$(sha256sum "$tmp" | awk '{print $1}')
      if [ "$actual" != "$expected" ]; then
        err "SHA256 mismatch (got $actual). Aborting."
        rm -f "$tmp"
        return
      fi
      ok "Checksum verified."
    else
      warn "Checksum not verified."
    fi

    if ! install -m 755 "$tmp" "$DNSTT_BIN"; then
      err "Could not install binary."
      rm -f "$tmp"
      return
    fi
    rm -f "$tmp"
  fi

  if [ ! -s "$DNSTT_KEY" ] || [ ! -s "$DNSTT_PUB" ]; then
    if ! "$DNSTT_BIN" -gen-key -privkey-file "$DNSTT_KEY" -pubkey-file "$DNSTT_PUB" >/dev/null; then
      err "Key generation failed."
      return
    fi
  fi
  chmod 600 "$DNSTT_KEY"
  chmod 644 "$DNSTT_PUB"

  cat > "$DNSTT_SVC" <<EOF
[Unit]
Description=DNSTT DNS Name Server Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$DNSTT_BIN -udp :5300 -privkey-file $DNSTT_KEY $ns_dom "$upstream"
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

  printf 'NS_DOMAIN="%s"\nUPSTREAM="%s"\n' "$ns_dom" "$upstream" > "$DNS_CONF"
  chmod 644 "$DNS_CONF"

  # Firewall: SSH, DNS (53 redirect) and DNSTT listener
  open_fw 22/tcp
  open_fw 53/udp
  open_fw 5300/udp

  ensure_sshd_auth

  systemctl daemon-reload
  systemctl enable dnstt >/dev/null 2>&1
  systemctl restart dnstt
  sleep 2

  if ! systemctl is-active --quiet dnstt; then
    err "DNSTT failed to start. Check: journalctl -u dnstt -n 50"
    return
  fi

  echo ""
  ok "DNSTT configured and running"
  thin
  printf "  ${C_GRAY}NS domain${C_RESET}   %s\n" "$ns_dom"
  printf "  ${C_GRAY}Upstream${C_RESET}    %s\n" "$upstream"
  printf "  ${C_GRAY}Listen${C_RESET}      UDP :5300\n"
  printf "  ${C_GRAY}Public key${C_RESET}  ${C_YELLOW}%s${C_RESET}\n" "$(cat "$DNSTT_PUB")"
}

remove_dns_ns() {
  title "Remove DNS Name Server"
  warn "Removes the DNSTT service, binary, keys, config and the UDP 53 redirect."
  warn "After reinstalling, clients will need the new public key."
  read -r -p "  $(printf "${C_RED}›${C_RESET}") Confirm remove? (y/N): " ans
  case "$ans" in
    y|Y) ;;
    *) info "Cancelled."; return ;;
  esac

  systemctl stop dnstt 2>/dev/null || true
  systemctl disable dnstt 2>/dev/null || true

  local removed=0
  while redirect_exists; do
    iptables -t nat -D PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 5300 || break
    removed=1
  done
  [ "$removed" -eq 1 ] && persist_iptables

  rm -f "$DNSTT_SVC" "$DNSTT_BIN" "$DNSTT_KEY" "$DNSTT_PUB" "$DNS_CONF"
  systemctl daemon-reload
  ok "DNSTT removed."
}

# ---------- connection test ----------
ensure_dig() {
  command -v dig >/dev/null 2>&1 && return 0
  info "Installing dnsutils (dig)..."
  apt_install dnsutils >/dev/null 2>&1
  command -v dig >/dev/null 2>&1
}

tcp_reachable() { # host port
  timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

check_ns_connection() {
  title "Name Server Connection Test"

  local ns up uhost uport pass=0 total=0 out pub_ns
  ns=$(read_conf_value NS_DOMAIN)
  up=$(read_conf_value UPSTREAM)

  if [ -z "$ns" ]; then
    err "NS domain is not configured. Run Setup (menu 9 → 1) first."
    return
  fi

  total=$((total+1))
  if systemctl is-active --quiet dnstt; then
    ok "DNSTT service          ${C_GREEN}running${C_RESET}"
    pass=$((pass+1))
  else
    err "DNSTT service          ${C_RED}not running${C_RESET}  ${C_GRAY}(journalctl -u dnstt -n 50)${C_RESET}"
  fi

  total=$((total+1))
  if ss -uln 2>/dev/null | awk 'NR>1 {print $4}' | grep -E ':5300$' >/dev/null; then
    ok "UDP :5300 listening    ${C_GREEN}yes${C_RESET}"
    pass=$((pass+1))
  else
    err "UDP :5300 listening    ${C_RED}no${C_RESET}"
  fi

  total=$((total+1))
  if ensure_dig; then
    out=$(dig +time=3 +tries=1 @127.0.0.1 -p 5300 "probe.$ns" TXT 2>/dev/null)
    if echo "$out" | grep "status:" >/dev/null; then
      ok "DNSTT answers queries  ${C_GREEN}yes${C_RESET}"
      pass=$((pass+1))
    else
      err "DNSTT answers queries  ${C_RED}no response${C_RESET}"
    fi
  else
    warn "dig not available, skipped DNS query test."
  fi

  total=$((total+1))
  if [ -n "$up" ]; then
    uhost="${up%:*}"
    uport="${up##*:}"
    if tcp_reachable "$uhost" "$uport"; then
      ok "Upstream $up  ${C_GREEN}reachable${C_RESET}"
      pass=$((pass+1))
    else
      err "Upstream $up  ${C_RED}not reachable${C_RESET}  ${C_GRAY}(SSH may be down)${C_RESET}"
    fi
  else
    warn "Upstream not configured."
  fi

  total=$((total+1))
  if systemctl is-active --quiet ssh || systemctl is-active --quiet sshd; then
    ok "sshd service          ${C_GREEN}running${C_RESET}"
    pass=$((pass+1))
  else
    err "sshd service          ${C_RED}not running${C_RESET}"
  fi

  total=$((total+1))
  if redirect_exists; then
    ok "UDP 53 → 5300 rule     ${C_GREEN}set${C_RESET}"
    pass=$((pass+1))
  else
    warn "UDP 53 → 5300 rule     ${C_YELLOW}not set${C_RESET}  ${C_GRAY}(menu 8 if you need port 53)${C_RESET}"
  fi

  if command -v dig >/dev/null 2>&1; then
    pub_ns=$(dig +short +time=3 +tries=1 NS "$ns" @1.1.1.1 2>/dev/null | head -n1)
    if [ -n "$pub_ns" ]; then
      ok "Public NS record       ${C_GREEN}${pub_ns}${C_RESET}"
    else
      warn "Public NS record       not visible yet  ${C_GRAY}(check NS record at DNS provider)${C_RESET}"
    fi
  fi

  if ufw_active; then
    for p in 22/tcp 53/udp 5300/udp; do
      if ufw status 2>/dev/null | grep -E "${p%/*}/${p#*/}" >/dev/null; then
        ok "ufw allows $p"
      else
        warn "ufw does NOT allow $p  ${C_GRAY}(menu 9 → 1 re-run or: ufw allow $p)${C_RESET}"
      fi
    done
  fi

  echo ""
  thin
  if [ "$pass" -eq "$total" ]; then
    ok "All checks passed ($pass/$total). Name server is ready."
  else
    warn "$pass/$total checks passed. Fix the items marked above."
  fi
}

protocol_manager() {
  local popt ns up
  while true; do
    clear 2>/dev/null || true
    echo ""
    printf "${C_MAGENTA}${C_BOLD}%s${C_RESET}\n" "  ▀█▀  █ █  █▀█  █▀▄  █▀█"
    printf "${C_MAGENTA}${C_BOLD}%s${C_RESET}\n" "   █   █ █  █▀▄  █▀▄  █ █"
    printf "${C_MAGENTA}${C_BOLD}%s${C_RESET}\n" "   █   ▀▀▀  ▀ ▀  ▀▀   ▀▀▀"
    printf "${C_DIM}%*s%s${C_RESET}\n" 4 "" "Protocol Manager (DNS Name Server)"
    line
    ns=$(read_conf_value NS_DOMAIN)
    up=$(read_conf_value UPSTREAM)
    printf "  ${C_MAGENTA}NS domain${C_RESET}   %s\n" "${ns:-${C_GRAY}Not configured${C_RESET}}"
    printf "  ${C_MAGENTA}Upstream${C_RESET}    %s\n" "${up:-N/A}"
    thin
    printf "  ${C_CYAN}[1]${C_RESET} Setup / update DNS Name Server (DNSTT)\n"
    printf "  ${C_CYAN}[2]${C_RESET} Remove / uninstall DNS Name Server\n"
    printf "  ${C_CYAN}[3]${C_RESET} Show public key\n"
    printf "  ${C_CYAN}[4]${C_RESET} Test name server connection\n"
    printf "  ${C_RED}[0]${C_RESET} Back to main menu\n"
    line
    read -r -p "  $(printf "${C_CYAN}›${C_RESET}") Select option: " popt
    case "$popt" in
      1) install_dns_ns; pause ;;
      2) remove_dns_ns;  pause ;;
      3)
        echo ""
        if [ -f "$DNSTT_PUB" ]; then
          ok "Public key: ${C_YELLOW}$(cat "$DNSTT_PUB")${C_RESET}"
        else
          warn "Public key not found."
        fi
        pause
        ;;
      4) check_ns_connection; pause ;;
      0) return ;;
      *) err "Invalid option."; sleep 1 ;;
    esac
  done
}

# ---------- main ----------
require_root
ensure_files
ensure_sshd_auth >/dev/null 2>&1 || true

while true; do
  show_header
  read -r -p "  $(printf "${C_CYAN}›${C_RESET}") Select an option: " opt
  echo ""
  case "$opt" in
    1) create_ssh_user ;;
    2) delete_ssh_user ;;
    3) renew_ssh_user ;;
    4) lock_ssh_user ;;
    5) unlock_ssh_user ;;
    6) list_users ;;
    7) check_status ;;
    8) setup_udp53 ;;
    9) protocol_manager ;;
    [mM]) set_brand_message ;;
    0) echo "  ${C_GRAY}Goodbye 👋${C_RESET}"; exit 0 ;;
    *) err "Invalid option."; sleep 1; continue ;;
  esac
  pause
done
