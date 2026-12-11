. "$MODPATH/common.sh"
NEW=$BASE/rootfs.new
MIRROR=https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64

fail() {
  kill_chroot "$NEW"
  umount_chroot "$NEW" && safe_rm "$NEW"
  abort "! $1"
}

fetch() {
  if command -v /system/bin/curl >/dev/null 2>&1; then
    /system/bin/curl -fsSL --retry 3 -o "$2" "$1"
  else
    wget -q -O "$2" "$1"
  fi
}

[ "$ARCH" = arm64 ] || abort "! Apenas arm64"
case "$(getprop ro.product.cpu.abilist)" in
  *arm64-v8a*) ;;
  *) abort "! arm64-v8a ausente" ;;
esac
[ "$API" -ge 35 ] || abort "! Requer Android 15 (SDK 35)+"
$BOOTMODE || abort "! Instale pelo app gerenciador de root"
[ "$(df -Pk /data | awk 'NR==2{print $4}')" -ge 786432 ] || abort "! Requer 768 MB livres em /data"

mkdir -p "$BASE/etc-pihole" "$BASE/log"
[ -e "$BASE/etc-pihole/unbound-custom.conf" ] || : > "$BASE/etc-pihole/unbound-custom.conf"
rm -rf "$BASE/ssh_keys"
rm -f "$BASE/ssh.conf" "$BASE/authorized_keys"
chmod 700 "$BASE"
update_running && abort "! Atualização em andamento; aguarde"
kill_chroot "$NEW"
umount_chroot "$NEW" && safe_rm "$NEW" || abort "! Montagens presas; reinicie"
mkdir -p "$NEW"
clock_ok || ui_print "! Relógio inválido; 2FA/TOTP falhará até sincronizar"

ui_print "- Baixando Alpine minirootfs"
fetch "$MIRROR/latest-releases.yaml" "$TMPDIR/releases.yaml" || fail "Falha no índice Alpine"
TAR=$(grep -o 'alpine-minirootfs-[0-9.]*-aarch64\.tar\.gz' "$TMPDIR/releases.yaml" | head -n1)
[ -n "$TAR" ] || fail "Minirootfs não encontrado"
fetch "$MIRROR/$TAR" "$TMPDIR/$TAR" || fail "Falha no download"
fetch "$MIRROR/$TAR.sha256" "$TMPDIR/$TAR.sha256" || fail "Falha no checksum"
(cd "$TMPDIR" && sha256sum -c "$TAR.sha256") >/dev/null || fail "Checksum inválido"
tar -xzf "$TMPDIR/$TAR" -C "$NEW" || fail "Falha na extração"

# Temporários isolados da configuração persistente
mkdir -p "$NEW/proc" "$NEW/sys" "$NEW/dev" "$NEW/etc/pihole" "$NEW/var/log/pihole"
mount_chroot "$NEW" || fail "Falha ao montar chroot"
rm -f "$NEW/etc/resolv.conf"
printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' > "$NEW/etc/resolv.conf"
cp "$MODPATH/setup.sh" "$NEW/tmp/setup.sh"

ui_print "- Instalando Pi-hole e Unbound"
in_root "$NEW" 'sh /tmp/setup.sh' || fail "Falha no setup"
cp "$MODPATH/unbound.conf" "$NEW/etc/unbound/unbound.conf"
in_root "$NEW" 'unbound-checkconf /etc/unbound/unbound.conf' || fail "unbound.conf/unbound-custom.conf inválido"

kill_chroot "$NEW"
umount_chroot "$NEW" || fail "Falha ao desmontar"
stop_all || fail "Instalação anterior ocupada; reinicie"
safe_rm "$ROOT" || fail "rootfs antigo ocupado"
mv "$NEW" "$ROOT" || abort "! Falha ao ativar rootfs"
mount_chroot "$ROOT" || { umount_chroot "$ROOT"; abort "! Falha ao montar rootfs"; }
creds_restore

cfg() {
  ph_cfg "$1" "$2" || {
    kill_chroot "$ROOT"; umount_chroot "$ROOT"; abort "! Falha ao configurar $1"
  }
}
ui_print "- Configurando Pi-hole"
cfg dns.upstreams '["127.0.0.1#5335"]'
cfg dns.port 53
# Somente loopback (lo): DNS e web inacessíveis via wlan0/rmnet
cfg dns.interface lo
cfg dns.listeningMode BIND
cfg dns.dnssec false
cfg dns.rateLimit.count 0
cfg dns.rateLimit.interval 0
cfg dhcp.active false
cfg ntp.ipv4.active false
cfg ntp.ipv6.active false
cfg ntp.sync.active false
cfg webserver.port 127.0.0.1:8080
fix_perms

if [ ! -f "$BASE/.password_set" ]; then
  PASS=$(gen_pass)
  if set_password "$PASS"; then
    touch "$BASE/.password_set"
    ui_print "- Senha web: $PASS"
  else
    ui_print "! Falha ao definir senha; use Vol- no botão Ação"
  fi
fi

ui_print "- Gerando gravity.db (pode demorar)"
rm -f "$BASE/.gravity_ok"
printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' > "$ROOT/etc/resolv.conf"
if in_root "$ROOT" "$GRAVITY_SH"; then
  touch "$BASE/.gravity_ok"
else
  ui_print "! Gravity falhou; nova tentativa após o boot"
fi
# Gera /etc/pihole/versions completo (root) e só então corrige dono/modo
# safe.directory (system + global), idempotente, antes do updatechecker
in_root "$ROOT" '
  chown -R root:root /etc/.pihole /var/www/html/admin
  for sc in --system --global; do
    for r in /etc/.pihole /var/www/html/admin; do
      git config $sc --get-all safe.directory 2>/dev/null | grep -qxF "$r" ||
        git config $sc --add safe.directory "$r"
    done
  done
  chmod 644 /etc/gitconfig 2>/dev/null
  exit 0' || true
in_root "$ROOT" 'pihole updatechecker' || true
fix_versions_null
fix_perms || {
  kill_chroot "$ROOT"; umount_chroot "$ROOT"; abort "! Falha nas permissões"
}
creds_save

kill_chroot "$ROOT"
umount_chroot "$ROOT"
rm -f "$MODPATH/setup.sh"
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
# ---------- Wrappers de shell: pihole (e sudo, se ausente) ----------
mkdir -p "$MODPATH/system/bin"
chmod 0755 "$MODPATH/system/bin"

{
  printf '#!/system/bin/sh\nMODDIR=/data/adb/modules/%s\n' "${MODID:-pihole_unbound_a15}"
  cat <<'EOF'
# Aspas simples seguras: cada argumento chega intacto dentro do chroot
q() { printf "'%s'" "$(printf %s "$1" | sed "s/'/'\\\\''/g")"; }
ARGS=
case "${1:-}" in updatecheck) shift; set -- updatechecker "$@" ;; esac
for x in "$@"; do ARGS="$ARGS $(q "$x")"; done
FIRST=${1:-}

# a) root (aceita também "sudo pihole ...")
if [ "$(id -u)" -ne 0 ]; then
  exec su -c "/system/bin/pihole$ARGS"
fi

# b) namespace de montagem do PID 1 (onde o service.sh montou o chroot)
if [ -z "${PH_NS:-}" ] && [ "$(readlink /proc/self/ns/mnt)" != "$(readlink /proc/1/ns/mnt)" ]; then
  export PH_NS=1
  exec nsenter -t 1 -m -- /system/bin/sh /system/bin/pihole "$@"
fi

# c) common.sh + chroot montado
. "$MODDIR/common.sh"
# f) logs|diag: relatório único em /sdcard/Download (não depende do rootfs estar montado)
ph_diag() {
  D=/sdcard/Download
  if ! { mkdir -p "$D" 2>/dev/null && [ -w "$D" ]; }; then
    for d in /storage/emulated/0/Download /data/media/0/Download; do
      mkdir -p "$d" 2>/dev/null && [ -w "$d" ] && { D=$d; break; }
    done
  fi
  OUT="$D/pihole_diag_$(date +%Y%m%d_%H%M%S).txt"
  S() { printf '\n==================== %s ====================\n' "$1"; }
  {
    S "MÓDULO / SISTEMA"
    cat "$MODDIR/module.prop" 2>&1
    echo "data/hora UTC    : $(date -u '+%F %T')"
    echo "auto_time        : $(settings get global auto_time 2>&1)"
    echo "private_dns_mode : $(settings get global private_dns_mode 2>&1)"

    S "PROCESSOS"
    for n in pihole-FTL unbound; do
      p=$(pidof "$n" 2>/dev/null)
      if [ -n "$p" ]; then echo "$n: ATIVO (PID $p, root=$(readlink "/proc/${p%% *}/root"))"
      else echo "$n: PARADO"; fi
    done

    S "MONTAGENS ATIVAS DO CHROOT ($ROOT)"
    o=$(awk -v m="$ROOT/" 'index($2,m)==1{print $1, $2, $3}' /proc/mounts | sort -k2)
    if [ -n "$o" ]; then echo "$o"; else echo "(nenhuma montagem ativa)"; fi

    S "IPTABLES / IP6TABLES (PIHOLE_*)"
    for c in iptables ip6tables; do
      for t in filter nat; do
        echo "## $c -t $t"
        o=$($c -w 5 -t $t -S 2>&1) || echo "! erro: $o"
        echo "$o" | grep PIHOLE_ || echo "(nenhuma regra PIHOLE_*)"
      done
    done

    S "PERMISSÕES (ls -la)"
    ls -la "$BASE" "$BASE/etc-pihole" "$BASE/log" 2>&1

    S "etc-pihole/versions"
    cat "$BASE/etc-pihole/versions" 2>&1

    S "service.log (últimas 50 linhas)"
    if [ -f "$BASE/log/service.log" ]; then tail -n 50 "$BASE/log/service.log" 2>&1
    else echo "(service.log inexistente)"; fi
    if [ -f "$BASE/log/service.log.old" ]; then
      S "service.log.old (últimas 50 linhas)"
      tail -n 50 "$BASE/log/service.log.old" 2>&1
    fi

    S "FTL.log (ERROR/WARNING/falhas, últimas 50 linhas)"
    if [ -f "$BASE/log/FTL.log" ]; then
      o=$(grep -iE 'ERROR|WARNING|fail|unable|cannot|could not|not found|denied' "$BASE/log/FTL.log" | tail -n 50)
      if [ -n "$o" ]; then echo "$o"; else echo "(nenhuma ocorrência)"; fi
    else echo "(FTL.log inexistente)"; fi

    S "TESTE DNS (dentro do chroot)"
    if ! mount_chroot "$ROOT" >/dev/null 2>&1; then
      echo "! falha ao montar o chroot"
    elif ! in_root "$ROOT" 'command -v dig >/dev/null'; then
      echo "! dig ausente no chroot"
    else
      echo '$ dig @127.0.0.1 -p 5335 . NS'
      in_root "$ROOT" 'dig @127.0.0.1 -p 5335 . NS +time=3 +tries=1' 2>&1
      echo
      echo '$ dig @127.0.0.1 -p 53 pi.hole'
      in_root "$ROOT" 'dig @127.0.0.1 -p 53 pi.hole +time=3 +tries=1' 2>&1
    fi
  } > "$OUT" 2>&1
  chmod 644 "$OUT" 2>/dev/null
  if [ -s "$OUT" ]; then echo "Diagnóstico salvo em: $OUT"
  else echo "pihole: falha ao gravar $OUT" >&2; return 1; fi
}
case "$FIRST" in logs|diag) ph_diag; exit $? ;; esac

[ -x "$ROOT/usr/local/bin/pihole" ] || { echo "pihole: rootfs ausente em $ROOT" >&2; exit 1; }
case "$FIRST" in
  -g|updateGravity|updatechecker)
    update_running && { echo "pihole: atualização em andamento; aguarde" >&2; exit 1; } ;;
esac
mount_chroot "$ROOT" || { echo "pihole: falha ao montar chroot" >&2; exit 1; }

# e) executa e corrige permissões ao final
in_root "$ROOT" "pihole$ARGS"
rc=$?
fix_perms >/dev/null 2>&1
exit "$rc"
EOF
} > "$MODPATH/system/bin/pihole"
chmod 0755 "$MODPATH/system/bin/pihole"

# sudo mínimo: só se o sistema não tiver um (ou se o existente for o nosso)
if [ -e "/data/adb/modules/${MODID:-pihole_unbound_a15}/system/bin/sudo" ] ||
   { [ ! -e /system/bin/sudo ] && [ ! -e /system/xbin/sudo ]; }; then
  cat > "$MODPATH/system/bin/sudo" <<'EOF'
#!/system/bin/sh
# Já estamos no shell do Android: ignora opções do sudo e executa o comando
while [ $# -gt 0 ]; do
  case "$1" in
    --) shift; break ;;
    -u|-g) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
[ $# -gt 0 ] || { echo "usage: sudo command" >&2; exit 1; }
exec "$@"
EOF
  chmod 0755 "$MODPATH/system/bin/sudo"
fi

# set_perm_recursive acima zerou os modos para 0644; reaplica (+ contexto system_file)
set_perm "$MODPATH/system/bin/pihole" 0 0 0755
[ -f "$MODPATH/system/bin/sudo" ] && set_perm "$MODPATH/system/bin/sudo" 0 0 0755
ui_print "- Reinicie. Painel: http://127.0.0.1:8080/admin"
