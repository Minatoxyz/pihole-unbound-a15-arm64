#!/system/bin/sh
MODDIR=${0%/*}
. "$MODDIR/common.sh"

until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 5; done
sleep 10
[ -x "$ROOT/usr/bin/pihole-FTL" ] || exit 1
mkdir -p "$BASE/log"
echo $$ > "$BASE/service.pid"
log=$BASE/log/service.log
[ -f "$log" ] && [ "$(wc -c < "$log")" -gt 1048576 ] && mv -f "$log" "$log.old"
exec >> "$log" 2>&1

# Limpeza final (fim do loop, TERM/INT/HUP): DNS Privado nunca fica preso em off
gravity_pid=; sysupd_pid=; uc_pid=
rm -f "$BASE/.ftl_restart"
cleanup_final() {
  trap '' TERM INT HUP
  for p in $gravity_pid $sysupd_pid $uc_pid; do kill "$p" 2>/dev/null; done
  [ -n "$sysupd_pid" ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$sysupd_pid" ] && rm -rf "$LOCK"
  [ -f "$BASE/private_dns_mode" ] && restore_private_dns "$(cat "$BASE/private_dns_mode")"
  rm -f "$BASE/private_dns_mode" "$BASE/service.pid"
  fw_down
  creds_save
  kill_chroot "$ROOT"
  umount_chroot "$ROOT"
}
trap 'cleanup_final; exit 0' TERM INT HUP

echo "[$(date -u '+%F %T')] boot"
wait_clock || echo "! Relógio inválido ($(date -u)); TOTP falhará até sincronizar"

start_services() {
  fw_down
  kill_chroot "$ROOT"
  mount_chroot "$ROOT" || return 1
  printf 'nameserver 127.0.0.1\n' > "$ROOT/etc/resolv.conf"
  printf '127.0.0.1 localhost\n::1 localhost\n' > "$ROOT/etc/hosts"
  creds_restore
  apply_pending
  [ -e "$BASE/etc-pihole/unbound-custom.conf" ] || : > "$BASE/etc-pihole/unbound-custom.conf"
  fix_perms || return 1
  in_root "$ROOT" '
    mkdir -p /run/pihole
    rm -f /run/pihole-FTL.pid /var/lib/unbound/unbound.pid
    chown -R unbound:unbound /var/lib/unbound
    unbound -c /etc/unbound/unbound.conf' || return 1
  in_root "$ROOT" 'umask 002; exec pihole-FTL no-daemon >/dev/null 2>&1' &
  i=0
  while [ "$i" -lt 15 ]; do
    in_root "$ROOT" 'pgrep -x pihole-FTL >/dev/null' && break
    sleep 1; i=$((i + 1))
  done
  oom_protect
  return 0
}

# Evita que o LMK/OOM killer do Android mate unbound e FTL
oom_protect() {
  for n in unbound pihole-FTL; do
    for pid in $(in_root "$ROOT" "pidof $n"); do
      echo -900 > "/proc/$pid/oom_score_adj" 2>/dev/null
    done
  done
}

# Rotação do service.log (>1MB) e truncamento dos demais logs em $BASE/log
rotate_logs() {
  if [ -f "$log" ] && [ "$(wc -c < "$log")" -gt 1048576 ]; then
    mv -f "$log" "$log.old"
    exec >> "$log" 2>&1
  fi
  for f in "$BASE"/log/*; do
    [ -f "$f" ] || continue
    [ "$f" = "$log" ] && continue
    case $f in *.old) continue;; esac
    [ "$(wc -c < "$f")" -gt 1048576 ] && : > "$f"
  done
}

# Verificação rápida (15s): processos vivos
procs_ok() {
  in_root "$ROOT" 'pgrep -x unbound >/dev/null && pgrep -x pihole-FTL >/dev/null'
}

# Verificação completa (300s): resolução real
healthy() {
  in_root "$ROOT" '
    pgrep -x unbound >/dev/null && pgrep -x pihole-FTL >/dev/null &&
    dig @127.0.0.1 -p 5335 . NS +time=3 +tries=2 >/dev/null &&
    dig @127.0.0.1 -p 53 pi.hole +time=3 +tries=2 >/dev/null'
}

# Private DNS (DoT/853) contornaria o Pi-hole
private_dns_off() {
  mode=$(settings get global private_dns_mode 2>/dev/null)
  [ -n "$mode" ] || return 0
  [ -f "$BASE/private_dns_mode" ] || echo "$mode" > "$BASE/private_dns_mode"
  if [ "$mode" != off ]; then
    settings put global private_dns_mode off
    echo "[$(date -u '+%F %T')] ! DNS Privado do Android ($mode) desativado para evitar vazamento"
  fi
}

# DNS Privado desativado pelo módulo (modo original diferente de off)?
pdns_disabled() {
  [ -f "$BASE/private_dns_mode" ] && [ "$(cat "$BASE/private_dns_mode")" != off ]
}

# Atualiza description= do module.prop (sem mv: preserva contexto SELinux)
last_desc=
set_desc() {
  [ "$1" = "$last_desc" ] && return 0
  last_desc=$1
  tmp=$MODDIR/.module.prop.$$
  grep -v '^description=' "$MODDIR/module.prop" > "$tmp" &&
    echo "description=$1" >> "$tmp" &&
    cat "$tmp" > "$MODDIR/module.prop"
  rm -f "$tmp"
}

update_desc() {
  if blocking_off; then desc=Pausado; else desc='Ativo (Pi-hole + Unbound)'; fi
  pdns_disabled && desc="$desc | DNS Privado do Android desativado (evita vazamento)"
  set_desc "$desc"
}

# Gravity com mais de 7 dias (com espera de 6h entre tentativas)
gravity_stale() {
  [ -n "$(find "$BASE/.gravity_ok" -mtime +7 2>/dev/null)" ] &&
    [ -z "$(find "$BASE/.gravity_try" -mmin -360 2>/dev/null)" ]
}

wifi_connected() {
  cmd wifi status 2>/dev/null | grep -q 'Wifi is connected to' ||
    dumpsys wifi 2>/dev/null | grep -q 'Supplicant state: COMPLETED'
}

charging() {
  dumpsys battery 2>/dev/null | grep -Eq '(AC|USB|Wireless|Dock) powered: true'
}

init_gravity() {
  in_root "$ROOT" "$GRAVITY_SH"
  rc=$?
  fix_perms
  [ "$rc" -eq 0 ] && touch "$BASE/.gravity_ok"
}

# ---------- Auto-atualização semanal (Wi-Fi + carregando) ----------
# Sem atualização bem-sucedida há 7 dias (ou nunca) e sem tentativa nas últimas 6h
sysupd_stale() {
  [ -z "$(find "$BASE/.sysupdate_ok" -mtime -7 2>/dev/null)" ] &&
    [ -z "$(find "$BASE/.sysupdate_try" -mmin -360 2>/dev/null)" ]
}

# Roda DENTRO do chroot. Tudo vai para stderr (log); só a flag vai ao fd 3 (stdout original).
SYSUPD_SH=$(cat <<'SH'
exec 3>&1 1>&2
rc=0; umask 022
export GIT_TERMINAL_PROMPT=0
log() { echo "  [sysupdate] $*"; }

# a) root.hints (+ SIGHUP no unbound se mudou)
f=/var/lib/unbound/root.hints
if curl -fsSL --retry 2 --connect-timeout 15 --max-time 120 -o $f.new https://www.internic.net/domain/named.root &&
   grep -qi 'A\.ROOT-SERVERS\.NET' $f.new; then
  if cmp -s $f $f.new; then
    log "root.hints inalterado"
  else
    chown unbound:unbound $f.new && chmod 644 $f.new && mv -f $f.new $f &&
      { log "root.hints atualizado"; p=$(pidof unbound) && kill -HUP $p; }
  fi
else
  log "root.hints falhou"; rc=1
fi
rm -f $f.new

# b) Core + Web (git ff-only) e reinstalação dos scripts
for r in /etc/.pihole /var/www/html/admin; do
  git config --system --get-all safe.directory | grep -qxF "$r" ||
    git config --system --add safe.directory "$r"
  old=$(git -C "$r" rev-parse HEAD 2>/dev/null)
  if timeout 300 git -C "$r" pull --ff-only; then
    [ "$(git -C "$r" rev-parse HEAD)" = "$old" ] || log "$r atualizado"
  else
    log "git pull falhou: $r"; rc=1
  fi
done
( cd /etc/.pihole &&
  install -m 0755 gravity.sh advanced/Scripts/*.sh /opt/pihole/ &&
  install -m 0644 advanced/Scripts/COL_TABLE /opt/pihole/ &&
  install -m 0755 pihole /usr/local/bin/pihole &&
  install -m 0755 advanced/Templates/pihole-FTL-prestart.sh /opt/pihole/ &&
  install -m 0755 advanced/Templates/pihole-FTL-poststop.sh /opt/pihole/ ) ||
  { log "reinstalação dos scripts falhou"; rc=1; }

# c) FTL (confere .sha1 antes de baixar; exit 10 = atualizado)
(
  set -e
  url=https://github.com/pi-hole/FTL/releases/latest/download/pihole-FTL-arm64
  d=$(mktemp -d)
  trap 'rm -rf "$d" /usr/bin/pihole-FTL.new' EXIT
  cd "$d"
  curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 -o pihole-FTL-arm64.sha1 "$url.sha1"
  new=$(awk '{print $1; exit}' pihole-FTL-arm64.sha1)
  [ ${#new} -eq 40 ]
  cur=$(sha1sum /usr/bin/pihole-FTL | awk '{print $1}')
  [ "$new" = "$cur" ] && exit 0
  curl -fsSL --retry 2 --connect-timeout 15 --max-time 600 -o pihole-FTL-arm64 "$url"
  sha1sum -c pihole-FTL-arm64.sha1
  mv pihole-FTL-arm64 pihole-FTL
  chmod 755 pihole-FTL
  ./pihole-FTL -v >/dev/null
  install -m 0755 pihole-FTL /usr/bin/pihole-FTL.new
  mv -f /usr/bin/pihole-FTL.new /usr/bin/pihole-FTL
  exit 10
)
case $? in
  0) log "FTL já atualizado" ;;
  10) log "FTL atualizado"; echo SYSUPD_FTL=1 >&3 ;;
  *) log "FTL falhou"; rc=1 ;;
esac
exit $rc
SH
)

# Job em background; segura $LOCK (mesma trava do action.sh via update_running)
sysupd_job() {
  trap 'rm -rf "$LOCK"' EXIT
  echo "[$(date -u '+%F %T')] Auto-update: iniciado"
  out=$(in_root "$ROOT" "$SYSUPD_SH"); rc=$?
  # d) versions completo + permissões + credenciais
  in_root "$ROOT" 'pihole updatechecker' >/dev/null 2>&1
  fix_versions_null
  fix_perms
  creds_save
  [ "$rc" -eq 0 ] && touch "$BASE/.sysupdate_ok"
  case $out in *SYSUPD_FTL=1*) : > "$BASE/.ftl_restart" ;; esac
  echo "[$(date -u '+%F %T')] Auto-update: concluído (rc=$rc)"
}

start_sysupd() {
  mkdir "$LOCK" 2>/dev/null || return 1
  echo $$ > "$LOCK/pid"          # janela até gravar o pid do job (service.sh vivo)
  touch "$BASE/.sysupdate_try"
  sysupd_job &
  sysupd_pid=$!
  echo "$sysupd_pid" > "$LOCK/pid"
}

reap() { # $1 = nome da variável com o pid do job
  eval "p=\$$1"
  [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null && { wait "$p" 2>/dev/null; eval "$1="; }
}

fails=0
was_failed=0
gravity_pid=
last_full=-300
fw_was=1
while [ ! -f "$MODDIR/disable" ] && [ ! -f "$MODDIR/remove" ]; do
  read up _ < /proc/uptime
  now=${up%.*}
  ok=0; full=0
  if procs_ok; then
    if [ "$fails" -gt 0 ] || [ $((now - last_full)) -ge 300 ]; then
      full=1
      rotate_logs
      healthy && ok=1
    else
      ok=1
    fi
  fi
  if [ "$ok" = 1 ]; then
    fails=0
    [ "$full" = 1 ] && { last_full=$now; oom_protect; }
    restored=0
    if fw_active; then
      fw_was=1
    else
      [ "$fw_was" = 1 ] && echo "[$(date -u '+%F %T')] ! Regras iptables ausentes; reaplicando"
      fw_was=0
      fw_up && { restored=1; fw_was=1; }
    fi
    if [ "$full" = 1 ] || [ "$restored" = 1 ] || [ "$was_failed" = 1 ]; then
      fw_active && private_dns_off
      update_desc
      was_failed=0
    fi
    # DNS saudável: garante /etc/pihole/versions completo e recente (1 tentativa por vez)
    if [ "$full" = 1 ] && [ -z "$uc_pid" ] && ! update_running; then
      v=$BASE/etc-pihole/versions
      if ! grep -q '^CORE_VERSION=' "$v" 2>/dev/null || [ -n "$(find "$v" -mmin +1440 2>/dev/null)" ]; then
        (in_root "$ROOT" 'pihole updatechecker' >/dev/null 2>&1; fix_versions_null; fix_perms) &
        uc_pid=$!
      fi
    fi
    tether_sysctl 1
    if [ -f "$BASE/set_password" ] || [ -f "$BASE/reset_2fa" ]; then
      if apply_pending; then
        # FTL precisa reiniciar para carregar as credenciais novas
        fw_down
        kill_chroot "$ROOT"
        continue
      fi
    fi
    creds_changed && creds_save
    reap gravity_pid; reap sysupd_pid; reap uc_pid
    # FTL novo instalado pelo auto-update: reinício limpo (start_services religa tudo)
    if [ -z "$sysupd_pid" ] && [ -f "$BASE/.ftl_restart" ]; then
      rm -f "$BASE/.ftl_restart"
      echo "[$(date -u '+%F %T')] FTL atualizado; reiniciando chroot"
      fw_down
      kill_chroot "$ROOT"
      continue
    fi
    # Trava órfã (job morto) com mais de 2 min
    if [ -d "$LOCK" ] && ! update_running && [ -n "$(find "$LOCK" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
      rm -rf "$LOCK"
    fi
    if ! update_running; then
      if [ ! -f "$BASE/.gravity_ok" ] || { gravity_stale && wifi_connected && charging; }; then
        if [ -z "$gravity_pid" ]; then
          touch "$BASE/.gravity_try"
          echo "[$(date -u '+%F %T')] Gravity: atualização iniciada"
          init_gravity &
          gravity_pid=$!
        fi
      elif [ -z "$gravity_pid" ] && sysupd_stale && wifi_connected && charging; then
        start_sysupd
      fi
    fi
    sleep 15 & wait $!
  else
    # Fail-open: remove o redirecionamento antes de reiniciar
    fw_down
    set_desc 'Falha - Fail-Open ativo'
    was_failed=1
    # Não reinicia durante o action.sh (kill_chroot mataria a atualização)
    if update_running; then sleep 10; continue; fi
    fails=$((fails + 1))
    [ "$fails" -le 5 ] || sleep 300
    start_services || sleep 15
  fi
done

cleanup_final
