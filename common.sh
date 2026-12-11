# Controles (em /data/adb/pihole): set_password, reset_2fa
BASE=/data/adb/pihole
ROOT=$BASE/rootfs
UB_UID=9953
LOCK=$BASE/update.lock
CREDS=$BASE/pihole.toml.persist

in_root() {
  chroot "$1" /usr/bin/env -i HOME=/root TERM=dumb LANG=C.UTF-8 \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/pihole \
    /bin/sh -c "$2"
}

is_mounted() { awk -v m="$1" '$2==m{f=1} END{exit !f}' /proc/mounts; }
has_mounts() { awk -v m="$1/" 'index($2,m)==1{f=1} END{exit !f}' /proc/mounts; }

# /dev privado (tmpfs): nunca faz bind do /dev do Android
mount_chroot() {
  r=$1
  mkdir -p "$r/proc" "$r/sys" "$r/dev" "$r/etc/pihole" "$r/var/log/pihole" \
    "$BASE/etc-pihole" "$BASE/log"
  is_mounted "$r/proc" || mount -t proc proc "$r/proc" || return 1
  is_mounted "$r/sys" || mount -t sysfs -o ro sysfs "$r/sys" || return 1
  if ! is_mounted "$r/dev"; then
    mount -t tmpfs -o mode=755 tmpfs "$r/dev" || return 1
    for n in "null 1 3" "zero 1 5" "full 1 7" "random 1 8" "urandom 1 9" "tty 5 0"; do
      set -- $n
      mknod -m 666 "$r/dev/$1" c "$2" "$3" || return 1
    done
    ln -s /proc/self/fd "$r/dev/fd"
    ln -s /proc/self/fd/0 "$r/dev/stdin"
    ln -s /proc/self/fd/1 "$r/dev/stdout"
    ln -s /proc/self/fd/2 "$r/dev/stderr"
    mkdir -p "$r/dev/shm"
  fi
  is_mounted "$r/dev/shm" || mount -t tmpfs -o mode=1777 tmpfs "$r/dev/shm" || return 1
  # PTY (setpassword interativo); não fatal
  if ! is_mounted "$r/dev/pts"; then
    mkdir -p "$r/dev/pts"
    mount -t devpts -o newinstance,ptmxmode=0666,mode=0620,gid=5 devpts "$r/dev/pts" &&
      ln -sf pts/ptmx "$r/dev/ptmx" || true
  fi
  is_mounted "$r/etc/pihole" || mount -o bind "$BASE/etc-pihole" "$r/etc/pihole" || return 1
  is_mounted "$r/var/log/pihole" || mount -o bind "$BASE/log" "$r/var/log/pihole" || return 1
}

kill_chroot() {
  sync
  for sig in TERM KILL; do
    for p in /proc/[0-9]*; do
      case "$(readlink "$p/root" 2>/dev/null)" in
        "$1"|"$1"/*) kill -$sig "${p#/proc/}" 2>/dev/null ;;
      esac
    done
    sleep 2
  done
}

umount_chroot() {
  for m in $(awk -v m="$1/" 'index($2,m)==1{print $2}' /proc/mounts | sort -r); do
    umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null
  done
  ! has_mounts "$1"
}

# Recusa apagar enquanto houver montagem ativa
safe_rm() {
  [ -e "$1" ] || return 0
  has_mounts "$1" && return 1
  rm -rf "$1"
}

TETHER_IFS="wlan+ ap+ rndis+"

ipt4() { iptables -w 5 "$@" 2>/dev/null; }
ipt6() { ip6tables -w 5 "$@" 2>/dev/null; }

# Chains próprias; não altera nem limpa chains do netd
fw_chain() {
  cmd=$1; table=$2; chain=$3; shift 3
  $cmd -t "$table" -N "$chain"
  $cmd -t "$table" -F "$chain" || return 1
  $cmd -t "$table" -A "$chain" -m owner --uid-owner $UB_UID -j RETURN || return 1
  if [ -n "$PH_UID" ]; then
    $cmd -t "$table" -A "$chain" -m owner --uid-owner "$PH_UID" -j RETURN || return 1
  fi
  $cmd -t "$table" -A "$chain" -d "$1" -j RETURN || return 1
  shift
  for proto in udp tcp; do
    $cmd -t "$table" -A "$chain" -p $proto --dport 53 "$@" || return 1
  done
  $cmd -t "$table" -C OUTPUT -j "$chain" || $cmd -t "$table" -I OUTPUT 1 -j "$chain"
}

fw_del() {
  while $1 -t "$2" -D "${4:-OUTPUT}" -j "$3"; do :; done
  $1 -t "$2" -F "$3"
  $1 -t "$2" -X "$3"
}

# Bloqueia acesso externo às portas DNS/Unbound/web e DoT/DoQ (853) de saída
fw_guard() {
  cmd=$1; lo=$2
  $cmd -t filter -N PIHOLE_IN
  $cmd -t filter -F PIHOLE_IN || return 1
  $cmd -t filter -A PIHOLE_IN -i lo -j RETURN || return 1
  $cmd -t filter -A PIHOLE_IN -s "$lo" -j RETURN || return 1
  if [ "$cmd" = ipt4 ]; then
    for i in $TETHER_IFS; do
      for proto in udp tcp; do
        $cmd -t filter -A PIHOLE_IN -i "$i" -p $proto --dport 53 -d 127.0.0.0/8 -j RETURN || return 1
      done
      $cmd -t filter -A PIHOLE_IN -i "$i" -d 127.0.0.0/8 -j DROP || return 1
    done
  fi
  $cmd -t filter -A PIHOLE_IN -p tcp -m multiport --dports 53,5335,8080 -j DROP || return 1
  $cmd -t filter -A PIHOLE_IN -p udp -m multiport --dports 53,5335 -j DROP || return 1
  $cmd -t filter -C INPUT -j PIHOLE_IN || $cmd -t filter -I INPUT 1 -j PIHOLE_IN || return 1
  $cmd -t filter -N PIHOLE_DOT
  $cmd -t filter -F PIHOLE_DOT || return 1
  for proto in tcp udp; do
    $cmd -t filter -A PIHOLE_DOT -p $proto --dport 853 -j REJECT || return 1
  done
  $cmd -t filter -C OUTPUT -j PIHOLE_DOT || $cmd -t filter -I OUTPUT 1 -j PIHOLE_DOT
}

# route_localnet: necessário para o DNAT de clientes do hotspot -> 127.0.0.1
# (só nas interfaces de tethering; reaplicado no loop para ifaces criadas depois)
tether_sysctl() {
  for p in /sys/class/net/*; do
    n=${p##*/}
    case $n in
      wlan*|ap*|rndis*) echo "$1" > "/proc/sys/net/ipv4/conf/$n/route_localnet" 2>/dev/null ;;
    esac
  done
}

# Hotspot/USB tethering: DNS (53) dos clientes -> Pi-hole em 127.0.0.1:53
# (REDIRECT enviaria ao IP da interface; o FTL escuta só em lo, então DNAT)
fw_tether() {
  ipt4 -t nat -N PIHOLE_TETHER
  ipt4 -t nat -F PIHOLE_TETHER || return 1
  for i in $TETHER_IFS; do
    for proto in udp tcp; do
      ipt4 -t nat -A PIHOLE_TETHER -i "$i" -p $proto --dport 53 \
        -j DNAT --to-destination 127.0.0.1:53 || return 1
    done
  done
  ipt4 -t nat -C PREROUTING -j PIHOLE_TETHER || ipt4 -t nat -I PREROUTING 1 -j PIHOLE_TETHER || return 1
  tether_sysctl 1
}

# Regras ativas? (netd pode limpar/recriar chains)
fw_active() {
  ipt4 -t nat -C OUTPUT -j PIHOLE_DNS &&
  ipt4 -t filter -C INPUT -j PIHOLE_IN &&
  ipt4 -t filter -C OUTPUT -j PIHOLE_DOT || return 1
  # Tethering é opcional: só exige o gancho se a chain existir
  ipt4 -t nat -S PIHOLE_TETHER >/dev/null || return 0
  ipt4 -t nat -C PREROUTING -j PIHOLE_TETHER
}

fw_up() {
  PH_UID=$(awk -F: '$1=="pihole"{print $3}' "$ROOT/etc/passwd")
  fw_chain ipt4 nat PIHOLE_DNS 127.0.0.0/8 -j REDIRECT --to-ports 53 || return 1
  if fw_chain ipt6 nat PIHOLE_DNS6 ::1/128 -j REDIRECT --to-ports 53; then
    fw_del ipt6 filter PIHOLE_REJ6
  else
    # Kernel sem NAT IPv6: rejeita para forçar fallback ao IPv4
    fw_del ipt6 nat PIHOLE_DNS6
    fw_chain ipt6 filter PIHOLE_REJ6 ::1/128 -j REJECT
  fi
  fw_guard ipt4 127.0.0.0/8 || return 1
  fw_guard ipt6 ::1/128
  fw_tether || fw_del ipt4 nat PIHOLE_TETHER PREROUTING
  return 0
}

fw_down() {
  fw_del ipt4 nat PIHOLE_DNS
  fw_del ipt4 nat PIHOLE_TETHER PREROUTING
  tether_sysctl 0
  fw_del ipt6 nat PIHOLE_DNS6
  fw_del ipt6 filter PIHOLE_REJ6
  fw_del ipt4 filter PIHOLE_IN INPUT
  fw_del ipt6 filter PIHOLE_IN INPUT
  fw_del ipt4 filter PIHOLE_DOT
  fw_del ipt6 filter PIHOLE_DOT
}

pid_is() { [ -n "$1" ] && grep -q "$2" "/proc/$1/cmdline" 2>/dev/null; }
# Trava de manutenção: action.sh OU job de auto-atualização do service.sh
update_running() {
  p=$(cat "$LOCK/pid" 2>/dev/null)
  pid_is "$p" action.sh || pid_is "$p" service.sh
}
service_running() { pid_is "$(cat "$BASE/service.pid" 2>/dev/null)" service.sh; }

stop_all() {
  if [ -f "$BASE/service.pid" ]; then
    pid=$(cat "$BASE/service.pid")
    if grep -q service.sh "/proc/$pid/cmdline" 2>/dev/null; then
      kill "$pid" 2>/dev/null
      # Aguarda o trap do service.sh terminar a limpeza (até 20s)
      i=0
      while [ "$i" -lt 20 ] && grep -q service.sh "/proc/$pid/cmdline" 2>/dev/null; do
        sleep 1; i=$((i + 1))
      done
    fi
    rm -f "$BASE/service.pid"
  fi
  fw_down
  kill_chroot "$ROOT"
  umount_chroot "$ROOT"
}

# ---------- Senha / 2FA ----------
FIX_PERMS_SH='
mkdir -p /etc/pihole /var/log/pihole /run/pihole
chown -R pihole:pihole /etc/pihole /var/log/pihole /run/pihole || exit 1
find /etc/pihole -type d -exec chmod 775 {} +
find /etc/pihole -type f -exec chmod 664 {} +
exit 0'

fix_perms() { in_root "${1:-$ROOT}" "$FIX_PERMS_SH"; }

# Corrige GITHUB_*_VERSION=null (rate-limit/falha da API do GitHub no updatechecker)
# usando a versão local correspondente (CORE_VERSION, WEB_VERSION, FTL_VERSION).
fix_versions_null() {
  local v k lv changed=0
  v=$BASE/etc-pihole/versions
  [ -f "$v" ] || return 0
  grep -qE '^GITHUB_(CORE|WEB|FTL)_VERSION=null$' "$v" || return 0
  for k in CORE WEB FTL; do
    grep -q "^GITHUB_${k}_VERSION=null\$" "$v" || continue
    lv=$(sed -n "s/^${k}_VERSION=//p" "$v" | head -n1)
    case "$lv" in ""|null) continue ;; esac   # sem valor local válido: não substitui
    sed -i "s|^GITHUB_${k}_VERSION=null\$|GITHUB_${k}_VERSION=${lv}|" "$v" && changed=1
  done
  [ "$changed" = 1 ] && fix_perms
  return 0
}

# Evita gravar no diretório sombra do rootfs (namespace sem o bind)
etc_bound() { is_mounted "$ROOT/etc/pihole"; }

# Valor via arquivo temporário: sem problemas de aspas/escape
ph_cfg() {
  etc_bound || return 1
  f=$ROOT/tmp/.phv.$$
  ( umask 077; printf '%s' "$2" > "$f" ) || return 1
  in_root "$ROOT" "pihole-FTL --config $1 \"\$(cat /tmp/.phv.$$)\"" >/dev/null
  rc=$?
  rm -f "$f"
  return $rc
}
ph_get() { in_root "$ROOT" "pihole-FTL --config $1" 2>/dev/null; }

gen_pass() { tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 16; }

creds_save() {
  s=$BASE/etc-pihole/pihole.toml
  [ -s "$s" ] && grep -q '^\[webserver' "$s" || return 0
  ( umask 077; cp "$s" "$CREDS.tmp" && mv -f "$CREDS.tmp" "$CREDS" )
}
creds_restore() {
  [ -s "$BASE/etc-pihole/pihole.toml" ] || [ ! -s "$CREDS" ] ||
    cp "$CREDS" "$BASE/etc-pihole/pihole.toml"
}
creds_changed() { [ "$BASE/etc-pihole/pihole.toml" -nt "$CREDS" ]; }

set_password() {
  ph_cfg webserver.api.password "$1" || return 1
  [ -z "$1" ] || [ -n "$(ph_get webserver.api.pwhash)" ] || return 1
  fix_perms; creds_save
}
reset_2fa() { ph_cfg webserver.api.totp_secret '' && { fix_perms; creds_save; }; }

# Aplica $BASE/set_password e $BASE/reset_2fa; retorna 0 se aplicou algo
apply_pending() {
  did=1
  if [ -s "$BASE/set_password" ]; then
    if set_password "$(head -n1 "$BASE/set_password")"; then
      rm -f "$BASE/set_password"; did=0; echo "- Senha web aplicada"
    else
      echo "! Falha ao aplicar set_password"
    fi
  fi
  if [ -f "$BASE/reset_2fa" ]; then
    if reset_2fa; then
      rm -f "$BASE/reset_2fa"; did=0; echo "- 2FA desativado"
    else
      echo "! Falha ao aplicar reset_2fa"
    fi
  fi
  return $did
}

# TOTP exige epoch correto: 1735689600 = 2025-01-01 UTC
clock_ok() { [ "$(date +%s)" -ge 1735689600 ]; }
wait_clock() {
  cmd network_time_update_service force_refresh >/dev/null 2>&1
  i=0
  until clock_ok || [ "$i" -ge 12 ]; do sleep 5; i=$((i + 1)); done
  clock_ok
}

# Vol+ => 0, Vol- => 1, timeout => 2
choose_key() {
  ev=${TMPDIR:-/data/local/tmp}/.key.$$
  : > "$ev"
  timeout "${1:-15}" sh -c 'getevent -lq 2>/dev/null | while read -r _ _ c v; do
    case "$c $v" in
      "KEY_VOLUMEUP DOWN") echo U; exit ;;
      "KEY_VOLUMEDOWN DOWN") echo D; exit ;;
    esac
  done' > "$ev" 2>/dev/null
  pkill -f 'getevent -lq' 2>/dev/null
  case "$(cat "$ev" 2>/dev/null)" in U) k=0 ;; D) k=1 ;; *) k=2 ;; esac
  rm -f "$ev"
  return $k
}

# Vol+ => 0 | Vol- toque curto => 1 | Vol- segurar (>1,5s) ou duplo toque => 3 | timeout => 2
choose_key_ext() {
  ev=${TMPDIR:-/data/local/tmp}/.key.$$
  : > "$ev"
  getevent -lq > "$ev" 2>/dev/null &
  gp=$!
  k=2; i=0; max=$((${1:-15} * 10))
  while [ "$i" -lt "$max" ]; do
    if [ "$(key_n 'KEY_VOLUMEUP +DOWN')" -gt 0 ]; then k=0; break; fi
    if [ "$(key_n 'KEY_VOLUMEDOWN +DOWN')" -gt 0 ]; then
      k=1; j=0
      while [ "$j" -lt 15 ] && [ "$(key_n 'KEY_VOLUMEDOWN +UP')" -lt 1 ]; do
        sleep 0.1; j=$((j + 1))
      done
      if [ "$(key_n 'KEY_VOLUMEDOWN +UP')" -lt 1 ]; then
        k=3
      else
        j=0
        while [ "$j" -lt 6 ] && [ "$(key_n 'KEY_VOLUMEDOWN +DOWN')" -lt 2 ]; do
          sleep 0.1; j=$((j + 1))
        done
        [ "$(key_n 'KEY_VOLUMEDOWN +DOWN')" -ge 2 ] && k=3
      fi
      break
    fi
    sleep 0.1; i=$((i + 1))
  done
  kill "$gp" 2>/dev/null
  pkill -f 'getevent -lq' 2>/dev/null
  rm -f "$ev"
  return $k
}
key_n() { grep -Ec "$1" "$ev" 2>/dev/null; }

# Bloqueio do Pi-hole pausado? (0 = pausado)
blocking_off() {
  in_root "${1:-$ROOT}" 'pihole status 2>&1 | grep -Eiq "blocking is (disabled|paused)"'
}

# Regex anti-script/tracking + blocklists de scripts/CNAME cloaking (idempotente)
ADBLOCK_FN=$(cat <<'SH'
adblock_inject() {
  db=/etc/pihole/gravity.db
  [ -s "$db" ] || return 0
  sql='BEGIN TRANSACTION;'
  for r in '^ad[sxv]?[0-9]*\.' '^track(ing|er)?\.' '^telemetry\.' '^metrics\.' '^pixel\.' '^banner[s]?\.'; do
    sql="$sql INSERT OR IGNORE INTO domainlist (type,domain,enabled,comment) VALUES (3,'$r',1,'Anti-script/tracking regex');"
  done
  pihole-FTL sqlite3 -ni -cmd '.timeout 10000' "$db" "$sql COMMIT;" || return 1
  return 0
}
SH
)

# VACUUM sozinho criaria um banco vazio e o gravity.sh pularia o schema
GRAVITY_SH=$(cat <<'SH'
db=/etc/pihole/gravity.db
chown -R pihole:pihole /etc/pihole && chmod 775 /etc/pihole || exit 1
tables=$(pihole-FTL sqlite3 -ni "$db" "SELECT COUNT(*) FROM sqlite_master WHERE name='info';")
if [ ! -s "$db" ] || [ "$tables" = 0 ]; then
  rm -f "$db"
  pihole-FTL sqlite3 -ni "$db" < /etc/.pihole/advanced/Templates/gravity.db.sql || exit 1
fi
pihole-FTL sqlite3 -ni "$db" "VACUUM;" || exit 1
pihole-FTL sqlite3 -ni "$db" "INSERT OR IGNORE INTO adlist (address,comment) VALUES ('https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts','StevenBlack');" || exit 1
adblock_inject || exit 1
chown pihole:pihole "$db" && chmod 664 "$db" || exit 1
pihole -g || exit 1
count=$(pihole-FTL sqlite3 -ni "$db" "SELECT COUNT(*) FROM gravity;")
[ "${count:-0}" -gt 0 ]
SH
)
GRAVITY_SH="$ADBLOCK_FN
$GRAVITY_SH"

restore_private_dns() {
  [ -n "$1" ] || return 0
  if [ "$1" = null ]; then
    settings delete global private_dns_mode >/dev/null 2>&1
  else
    settings put global private_dns_mode "$1" >/dev/null 2>&1
  fi
}
