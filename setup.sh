#!/bin/sh
set -eu
grep -q ':3003:' /etc/group || addgroup -g 3003 aid_inet
grep -q ':3004:' /etc/group || addgroup -g 3004 aid_net_raw
INET=$(awk -F: '$3==3003{print $1}' /etc/group)
RAW=$(awk -F: '$3==3004{print $1}' /etc/group)
addgroup root "$INET" 2>/dev/null || true

apk update
apk add --no-cache bash bind-tools ca-certificates coreutils curl dnssec-root findutils \
  gawk git grep iproute2 jq libcap logrotate ncurses openssl procps-ng psmisc sed \
  setpriv sqlite sudo tzdata unbound

deluser unbound 2>/dev/null || true
delgroup unbound 2>/dev/null || true
addgroup -g 9953 unbound
adduser -S -D -H -u 9953 -G unbound unbound
grep -q '^pihole:' /etc/group || addgroup -S pihole
grep -q '^pihole:' /etc/passwd || adduser -S -D -H -G pihole pihole
for u in unbound pihole; do
  addgroup "$u" "$INET"
  addgroup "$u" "$RAW"
done
mkdir -p /etc/pihole /var/log/pihole /run/pihole
chown -R pihole:pihole /etc/pihole /var/log/pihole /run/pihole
chmod 775 /etc/pihole
# gravity.sh exige setpriv do util-linux (o do BusyBox não basta)
setpriv --reuid=pihole --regid=pihole --init-groups -- true

cd /tmp
URL=https://github.com/pi-hole/FTL/releases/latest/download
curl -fsSL --retry 3 -O "$URL/pihole-FTL-arm64"
curl -fsSL --retry 3 -O "$URL/pihole-FTL-arm64.sha1"
sha1sum -c pihole-FTL-arm64.sha1
install -m 0755 pihole-FTL-arm64 /usr/bin/pihole-FTL
rm -f pihole-FTL-arm64*
pihole-FTL -v

git clone --depth 1 --branch master https://github.com/pi-hole/pi-hole.git /etc/.pihole
mkdir -p /var/www/html /opt/pihole
git clone --depth 1 --branch master https://github.com/pi-hole/web.git /var/www/html/admin
# Evita "dubious ownership" (updatechecker/pull rodando como outro usuário)
chown -R root:root /etc/.pihole /var/www/html/admin
git config --system --add safe.directory /etc/.pihole
git config --system --add safe.directory /var/www/html/admin
cd /etc/.pihole
install -m 0755 gravity.sh advanced/Scripts/*.sh /opt/pihole/
install -m 0644 advanced/Scripts/COL_TABLE /opt/pihole/
install -m 0755 pihole /usr/local/bin/pihole
install -m 0755 advanced/Templates/pihole-FTL-prestart.sh /opt/pihole/
install -m 0755 advanced/Templates/pihole-FTL-poststop.sh /opt/pihole/

mkdir -p /var/lib/unbound /run/pihole
curl -fsSL --retry 3 https://www.internic.net/domain/named.root -o /var/lib/unbound/root.hints
unbound-anchor -a /var/lib/unbound/root.key || true
chown -R unbound:unbound /var/lib/unbound
