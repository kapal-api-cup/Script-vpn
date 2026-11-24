#!/bin/bash
# check-tls.sh — diagnostik cert/TLS (read-only, tidak mengubah apa pun)
# Pakai setelah setup.sh / ins-xray.sh untuk memastikan wildcard cert benar.
#
#   bash check-tls.sh            # cek domain dari /etc/xray/domain
#   bash check-tls.sh test.example.com   # cek subdomain spesifik
#
# Exit 0 = semua OK. Exit 1 = ada masalah.

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
FAIL=0
ok()   { echo -e "${GREEN}[OK]${NC}   $*"; }
bad()  { echo -e "${RED}[FAIL]${NC} $*"; FAIL=1; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }

DOMAIN=$(cat /etc/xray/domain 2>/dev/null)
[ -n "$DOMAIN" ] || { bad "/etc/xray/domain kosong"; exit 1; }
PROBE="${1:-test.$DOMAIN}"
echo "domain apex : $DOMAIN"
echo "probe host  : $PROBE"
echo "-----------------------------------------"

# 1) SAN cert
CRT=/etc/xray/xray.crt
if [ -s "$CRT" ]; then
  SAN=$(openssl x509 -in "$CRT" -noout -ext subjectAltName 2>/dev/null | tr -d ' ' | tr ',' '\n')
  echo "SAN:"; echo "$SAN" | sed 's/^/  /'
  echo "$SAN" | grep -q "DNS:\*\.$DOMAIN" && ok "wildcard SAN ada" \
    || bad "wildcard DNS:*.$DOMAIN TIDAK ada -> subdomain akan kena hostname mismatch"
  echo "$SAN" | grep -q "DNS:$DOMAIN" && ok "apex SAN ada" || bad "apex SAN tidak ada"
else
  bad "$CRT tidak ada"
fi

# 2) expiry
if [ -s "$CRT" ]; then
  if openssl x509 -checkend 2592000 -noout -in "$CRT" 2>/dev/null; then
    ok "valid > 30 hari ($(openssl x509 -in "$CRT" -noout -enddate | cut -d= -f2))"
  else
    warn "kurang dari 30 hari: $(openssl x509 -in "$CRT" -noout -enddate | cut -d= -f2)"
  fi
fi

# 3) cert/key match
if [ -s "$CRT" ] && [ -s /etc/xray/xray.key ]; then
  P1=$(openssl x509 -in "$CRT" -noout -pubkey 2>/dev/null | openssl md5)
  P2=$(openssl pkey -in /etc/xray/xray.key -pubout 2>/dev/null | openssl md5)
  [ "$P1" = "$P2" ] && ok "xray.crt <-> xray.key match" || bad "xray.crt <-> xray.key MISMATCH"
fi

# 4) haproxy pem sync
if [ -s /etc/haproxy/hap.pem ] && [ -s "$CRT" ]; then
  S1=$(openssl x509 -in "$CRT" -noout -serial 2>/dev/null)
  S2=$(openssl x509 -in /etc/haproxy/hap.pem -noout -serial 2>/dev/null)
  [ -n "$S1" ] && [ "$S1" = "$S2" ] && ok "hap.pem sinkron dengan xray.crt" \
    || bad "hap.pem BEDA dari xray.crt (haproxy 443 pakai cert lain)"
else
  warn "/etc/haproxy/hap.pem tidak ada (kalau tak pakai haproxy, abaikan)"
fi

# 5) nginx server_name
for f in /etc/nginx/conf.d/xray.conf /etc/nginx/sites-enabled/*; do
  [ -s "$f" ] || continue
  grep -q "server_name.*\*\.$DOMAIN" "$f" 2>/dev/null && ok "server_name wildcard di $f" \
    || warn "server_name tanpa wildcard di $f"
done

# 6) acme renewal terdaftar
CONF=$(ls /root/.acme.sh/${DOMAIN}_ecc/*.conf 2>/dev/null | head -1)
if [ -n "$CONF" ]; then
  ALT=$(grep -oE "^Le_Alt='.*'" "$CONF" | cut -d= -f2-)
  echo "Le_Alt: $ALT"
  echo "$ALT" | grep -q '\*\.' && ok "renewal mencakup wildcard" \
    || bad "Le_Alt tanpa wildcard -> renew nanti turun jadi apex-only"
  grep -q "^Le_ReloadCmd=" "$CONF" && ok "Le_ReloadCmd ada (deploy otomatis saat renew)" \
    || warn "Le_ReloadCmd kosong -> cert baru tidak otomatis dipasang"
  NEXT=$(grep -oE "^Le_NextRenewTime=.*" "$CONF" | cut -d= -f2- | tr -d "'")
  [ -n "$NEXT" ] && echo "next renew: $(date -d "@$NEXT" -u 2>/dev/null)"
else
  bad "conf acme tidak ditemukan untuk $DOMAIN"
fi

# 7) TLS handshake nyata per port
for p in 443 81 89; do
  CHK=$(timeout 8 openssl s_client -connect 127.0.0.1:$p -servername "$PROBE" </dev/null 2>&1)
  echo "$CHK" | grep -q "Verify return code: 0 (ok)" && ok "port $p verify=$PROBE OK" \
    || { echo "$CHK" | grep -q "Connection refused" && warn "port $p tidak listen" || bad "port $p verify gagal"; }
done

echo "-----------------------------------------"
[ "$FAIL" = "0" ] && { echo -e "${GREEN}SEMUA OK${NC}"; exit 0; } || { echo -e "${RED}ADA MASALAH${NC}"; exit 1; }
