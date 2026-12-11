#!/system/bin/sh
MODDIR=$(cd "$(dirname "$0")" && pwd)

# Montagens precisam estar no mesmo namespace do service.sh
if [ -z "${PH_NS:-}" ] && [ "$(readlink /proc/self/ns/mnt)" != "$(readlink /proc/1/ns/mnt)" ]; then
  PH_NS=1 exec nsenter -t 1 -m /system/bin/sh "$MODDIR/action.sh"
fi
. "$MODDIR/common.sh"

die() { echo "! $1"; sleep 10; exit 1; }
warn() { echo "! $1"; errors=$((errors + 1)); }

show_status() {
  echo "[status]"
  if in_root "$ROOT" 'pgrep -x pihole-FTL >/dev/null'; then echo "  FTL: ativo"; else echo "  FTL: parado"; fi
  if in_root "$ROOT" 'pgrep -x unbound >/dev/null'; then echo "  Unbound: ativo"; else echo "  Unbound: parado"; fi
  if clock_ok; then c=OK; else c=INVÁLIDO; fi
  echo "  Relógio UTC: $(date -u '+%F %T') ($c)"
  [ "$(settings get global auto_time 2>/dev/null)" = 1 ] || echo "  ! auto_time desligado: TOTP pode falhar"
  if blocking_off; then echo "  Bloqueio: PAUSADO"; else echo "  Bloqueio: ativo"; fi
  if [ -n "$(ph_get webserver.api.pwhash)" ]; then echo "  Senha web: definida"; else echo "  ! Senha web: ausente"; fi
  if [ -n "$(ph_get webserver.api.totp_secret)" ]; then echo "  2FA: ativo"; else echo "  2FA: inativo"; fi
  fix_perms
}

[ -x "$ROOT/usr/bin/pihole-FTL" ] || die "Pi-hole não instalado"
if ! mkdir "$LOCK" 2>/dev/null; then
  update_running && die "Já existe uma atualização em andamento"
  rm -rf "$LOCK"
  mkdir "$LOCK" || die "Falha ao criar trava"
fi
echo $$ > "$LOCK/pid"

cleanup() {
  if ! service_running; then
    kill_chroot "$ROOT"
    umount_chroot "$ROOT"
  fi
  rm -rf "$LOCK"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mount_chroot "$ROOT" || die "Falha ao montar o chroot"
errors=0
ftl_updated=0
restart=0

show_status
if [ -f "$BASE/set_password" ] || [ -f "$BASE/reset_2fa" ]; then
  apply_pending && restart=1
fi

# Módulo reativado sem reboot: religa service.sh (Pi-hole/Unbound)
if ! service_running && [ ! -f "$MODDIR/disable" ] && [ ! -f "$MODDIR/remove" ]; then
  echo "- Serviço parado; iniciando service.sh"
  nohup "$MODDIR/service.sh" >/dev/null 2>&1 &
  sleep 1
  echo $! > "$BASE/service.pid"   # evita o cleanup derrubar o chroot (service.sh regrava)
fi

echo "- Vol+ = Atualizar | Vol- (toque) = Pausar/Retomar bloqueio 5m"
echo "- Vol- (segurar/2x) = Nova senha + desativar 2FA | 10s: Atualizar"
choose_key_ext 10
case $? in
  1)
    in_root "$ROOT" 'pgrep -x pihole-FTL >/dev/null' || die "FTL parado; nada a pausar"
    if blocking_off; then
      in_root "$ROOT" 'pihole enable' >/dev/null 2>&1 || die "Falha ao retomar o bloqueio"
      echo "- Bloqueio retomado"
    else
      in_root "$ROOT" 'pihole disable 5m' >/dev/null 2>&1 || die "Falha ao pausar o bloqueio"
      echo "- Bloqueio pausado por 5 min (retoma sozinho)"
    fi
    sleep 5
    exit 0
    ;;
  3)
    PASS=$(gen_pass)
    if set_password "$PASS" && reset_2fa; then
      echo "- Nova senha web: $PASS"
      echo "- 2FA desativado"
      if service_running; then
        echo "- Reiniciando FTL"
        fw_down
        kill_chroot "$ROOT"
      fi
      sleep 20
      exit 0
    fi
    die "Falha ao redefinir credenciais"
    ;;
esac

in_root "$ROOT" 'pgrep -f "[g]ravity\.sh" >/dev/null' && die "Gravity em execução; tente mais tarde"
if ! in_root "$ROOT" 'pgrep -x pihole-FTL >/dev/null'; then
  printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' > "$ROOT/etc/resolv.conf"
fi

echo "[1/6] Atualizando root.hints e root.key"
if in_root "$ROOT" '
  set -e
  f=/var/lib/unbound/root.hints
  trap "rm -f $f.new" EXIT
  curl -fsSL --retry 3 --connect-timeout 15 -o $f.new https://www.internic.net/domain/named.root
  grep -qi "A\.ROOT-SERVERS\.NET" $f.new
  chown unbound:unbound $f.new
  chmod 644 $f.new
  mv -f $f.new $f
  chown -R unbound:unbound /var/lib/unbound'; then
  :
else
  warn "root.hints não atualizado"
fi
# Âncora DNSSEC como usuário unbound (antes do SIGHUP)
in_root "$ROOT" '
  chown -R unbound:unbound /var/lib/unbound
  su -s /bin/sh unbound -c "unbound-anchor -a /var/lib/unbound/root.key" || true
  exit 0'
# Recarrega sem derrubar o DNS
if in_root "$ROOT" 'p=$(pidof unbound) && kill -HUP $p'; then
  echo "  Unbound recarregado (SIGHUP)"
else
  echo "  Unbound parado; hints/root.key valem no próximo início"
fi

echo "[2/6] Atualizando Core e Web"
in_root "$ROOT" '
  set -e
  umask 022
  for r in /etc/.pihole /var/www/html/admin; do
    git config --system --get-all safe.directory | grep -qxF "$r" ||
      git config --system --add safe.directory "$r"
    echo "  $r"
    git -C "$r" pull --ff-only
  done
  cd /etc/.pihole
  install -m 0755 gravity.sh advanced/Scripts/*.sh /opt/pihole/
  install -m 0644 advanced/Scripts/COL_TABLE /opt/pihole/
  install -m 0755 pihole /usr/local/bin/pihole
  install -m 0755 advanced/Templates/pihole-FTL-prestart.sh /opt/pihole/
  install -m 0755 advanced/Templates/pihole-FTL-poststop.sh /opt/pihole/' || warn "Falha em Core/Web"

echo "[3/6] Verificando FTL"
in_root "$ROOT" '
  set -e
  url=https://github.com/pi-hole/FTL/releases/latest/download/pihole-FTL-arm64
  d=$(mktemp -d)
  trap "rm -rf $d /usr/bin/pihole-FTL.new" EXIT
  cd "$d"
  curl -fsSL --retry 3 --connect-timeout 15 -o pihole-FTL-arm64.sha1 "$url.sha1"
  new=$(awk "{print \$1; exit}" pihole-FTL-arm64.sha1)
  [ ${#new} -eq 40 ]
  cur=$(sha1sum /usr/bin/pihole-FTL | awk "{print \$1}")
  if [ "$new" = "$cur" ]; then exit 0; fi
  echo "  Nova versão; baixando"
  curl -fsSL --retry 3 --connect-timeout 15 -o pihole-FTL-arm64 "$url"
  sha1sum -c pihole-FTL-arm64.sha1
  mv pihole-FTL-arm64 pihole-FTL
  chmod 755 pihole-FTL
  ./pihole-FTL -v >/dev/null
  install -m 0755 pihole-FTL /usr/bin/pihole-FTL.new
  mv -f /usr/bin/pihole-FTL.new /usr/bin/pihole-FTL
  exit 10'
case $? in
  0) echo "  FTL já está atualizado" ;;
  10) echo "  FTL atualizado"; ftl_updated=1 ;;
  *) warn "FTL não atualizado" ;;
esac

echo "[4/6] Verificando versões"
fix_perms
in_root "$ROOT" 'pihole updatechecker' || warn "updatechecker falhou"
fix_versions_null
fix_perms || warn "Falha nas permissões (versions)"

echo "[5/6] Atualizando Gravity (pode demorar)"
in_root "$ROOT" "$ADBLOCK_FN
adblock_inject" || warn "Regex/listas anti-script não aplicadas"
if in_root "$ROOT" 'pihole -g'; then
  touch "$BASE/.gravity_ok"
else
  warn "Gravity falhou"
fi

echo "[6/6] Corrigindo permissões"
fix_perms || warn "Falha nas permissões"
creds_save

show_status

if [ "$ftl_updated" = 1 ] || [ "$restart" = 1 ]; then
  if service_running; then
    echo "- Reiniciando serviços; o DNS volta em instantes"
    fw_down
    kill_chroot "$ROOT"
  elif [ "$ftl_updated" = 1 ]; then
    echo "- Reinicie o aparelho para carregar o novo FTL"
  fi
fi

if [ "$errors" -eq 0 ]; then
  echo "- Atualização concluída"
else
  echo "! Concluído com $errors erro(s); revise as mensagens"
  echo "--- últimas 15 linhas de service.log ---"
  tail -n 15 "$BASE/log/service.log" 2>/dev/null
  sleep 20
fi
sleep 10
[ "$errors" -eq 0 ]
