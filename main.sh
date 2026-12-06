#!/usr/bin/env bash
# ==============================================================
#  install-pterodactyl.sh
#  Install otomatis: Pterodactyl Panel + Wings dalam 1 VPS
#  Target OS   : Ubuntu 22.04 / 24.04
#  Jalankan    : sudo bash install-pterodactyl.sh
# ==============================================================

set -e

# ---------- Warna output ----------
GREEN="\e[32m"; YELLOW="\e[33m"; RED="\e[31m"; NC="\e[0m"
info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
err()   { echo -e "${RED}[ERROR]${NC} $1"; }

# ---------- Cek root ----------
if [[ $EUID -ne 0 ]]; then
  err "Script ini harus dijalankan sebagai root (pakai sudo)."
  exit 1
fi

# ==============================================================
# 1. INPUT DARI USER
# ==============================================================
echo "=================================================="
echo " KONFIGURASI INSTALASI PTERODACTYL"
echo "=================================================="

read -rp "Pakai domain untuk panel? (y/n): " USE_DOMAIN

if [[ "$USE_DOMAIN" == "y" || "$USE_DOMAIN" == "Y" ]]; then
  read -rp "Domain panel (contoh: panel.domainkamu.com): " PANEL_DOMAIN
  PANEL_HOST="$PANEL_DOMAIN"
  read -rp "Pasang SSL otomatis via Certbot? (y/n): " WANT_SSL
else
  info "Mendeteksi IP publik VPS..."
  DETECTED_IP=$(curl -s -4 ifconfig.me || curl -s -4 icanhazip.com || true)
  if [[ -n "$DETECTED_IP" ]]; then
    read -rp "IP VPS terdeteksi: ${DETECTED_IP} — pakai ini? (y/n): " USE_DETECTED_IP
  else
    USE_DETECTED_IP="n"
  fi
  if [[ "$USE_DETECTED_IP" == "y" || "$USE_DETECTED_IP" == "Y" ]]; then
    PANEL_HOST="$DETECTED_IP"
  else
    read -rp "Masukkan IP VPS secara manual: " PANEL_HOST
  fi
  WANT_SSL="n"
  warn "Tanpa domain, SSL (Let's Encrypt) tidak bisa dipasang otomatis karena butuh verifikasi domain. Panel akan jalan di HTTP (http://${PANEL_HOST})."
fi

read -rp "Email admin: " ADMIN_EMAIL
read -rp "Username admin: " ADMIN_USER
read -rp "Nama depan admin: " ADMIN_FIRST
read -rp "Nama belakang admin: " ADMIN_LAST
read -rsp "Password admin: " ADMIN_PASS; echo
read -rsp "Password database (akan dibuat otomatis): " DB_PASSWORD; echo
read -rp "Timezone (contoh: Asia/Jakarta): " PANEL_TZ

PANEL_TZ=${PANEL_TZ:-Asia/Jakarta}

echo
info "Konfigurasi diterima. Mulai instalasi..."
sleep 2

# ==============================================================
# 2. UPDATE SISTEM & DEPENDENSI DASAR
# ==============================================================
info "Update sistem..."
apt update -y && apt upgrade -y
apt install -y curl wget sudo software-properties-common ca-certificates gnupg lsb-release unzip tar git

# ==============================================================
# 3. INSTALL PHP, NGINX, MARIADB, REDIS, COMPOSER
# ==============================================================
info "Menambahkan repo PHP..."
add-apt-repository ppa:ondrej/php -y
apt update -y

info "Install PHP 8.3, Nginx, MariaDB, Redis..."
apt install -y php8.3 php8.3-{common,cli,gd,mysql,mbstring,bcmath,xml,fpm,curl,zip} \
  nginx mariadb-server redis-server

info "Install Composer..."
curl -sS https://getcomposer.org/installer | php -- --install-dir=/usr/local/bin --filename=composer

systemctl enable --now mariadb redis-server nginx

# ==============================================================
# 4. SETUP DATABASE
# ==============================================================
info "Membuat database panel..."
mysql -u root <<MYSQL_SCRIPT
CREATE USER IF NOT EXISTS 'pterodactyl'@'127.0.0.1' IDENTIFIED BY '${DB_PASSWORD}';
CREATE DATABASE IF NOT EXISTS panel;
GRANT ALL PRIVILEGES ON panel.* TO 'pterodactyl'@'127.0.0.1' WITH GRANT OPTION;
FLUSH PRIVILEGES;
MYSQL_SCRIPT

# ==============================================================
# 5. DOWNLOAD & SETUP PANEL
# ==============================================================
info "Download Pterodactyl Panel..."
mkdir -p /var/www/pterodactyl
cd /var/www/pterodactyl
curl -Lo panel.tar.gz https://github.com/pterodactyl/panel/releases/latest/download/panel.tar.gz
tar -xzvf panel.tar.gz
chmod -R 755 storage/* bootstrap/cache/
rm -f panel.tar.gz

cp .env.example .env

info "Install dependensi Composer (ini bisa makan waktu beberapa menit)..."
COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --optimize-autoloader --no-interaction

# ==============================================================
# 6. KONFIGURASI ENVIRONMENT & DATABASE PANEL
# ==============================================================
info "Generate app key..."
php artisan key:generate --force

info "Setup environment panel..."
if [[ "$WANT_SSL" == "y" || "$WANT_SSL" == "Y" ]]; then
  PANEL_SCHEME="https"
else
  PANEL_SCHEME="http"
fi

php artisan p:environment:setup \
  --author="${ADMIN_EMAIL}" \
  --url="${PANEL_SCHEME}://${PANEL_HOST}" \
  --timezone="${PANEL_TZ}" \
  --cache="redis" \
  --session="redis" \
  --queue="redis" \
  --redis-host="127.0.0.1" \
  --redis-pass="null" \
  --redis-port="6379" \
  --settings-ui=true \
  --telemetry=false \
  --force

info "Setup koneksi database panel..."
php artisan p:environment:database \
  --host="127.0.0.1" \
  --port="3306" \
  --database="panel" \
  --username="pterodactyl" \
  --password="${DB_PASSWORD}"

info "Menjalankan migrasi database..."
php artisan migrate --seed --force

info "Membuat akun admin..."
php artisan p:user:make \
  --email="${ADMIN_EMAIL}" \
  --username="${ADMIN_USER}" \
  --name-first="${ADMIN_FIRST}" \
  --name-last="${ADMIN_LAST}" \
  --password="${ADMIN_PASS}" \
  --admin=1

# ==============================================================
# 7. PERMISSION & CRON
# ==============================================================
info "Set permission folder..."
chown -R www-data:www-data /var/www/pterodactyl/*

info "Menambahkan cron job scheduler..."
( crontab -l 2>/dev/null | grep -v 'pterodactyl/artisan schedule:run' ; \
  echo "* * * * * php /var/www/pterodactyl/artisan schedule:run >> /dev/null 2>&1" ) | crontab -

# ==============================================================
# 8. SYSTEMD QUEUE WORKER
# ==============================================================
info "Setup queue worker (pteroq)..."
cat > /etc/systemd/system/pteroq.service <<'EOF'
[Unit]
Description=Pterodactyl Queue Worker
After=redis-server.service

[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php /var/www/pterodactyl/artisan queue:work --queue=high,standard,low --sleep=3 --tries=3
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now pteroq.service

# ==============================================================
# 9. KONFIGURASI NGINX
# ==============================================================
info "Setup Nginx..."
cat > /etc/nginx/sites-available/pterodactyl.conf <<EOF
server {
    listen 80;
    server_name ${PANEL_HOST};

    root /var/www/pterodactyl/public;
    index index.php;

    access_log /var/log/nginx/pterodactyl.app-access.log;
    error_log  /var/log/nginx/pterodactyl.app-error.log error;

    client_max_body_size 100m;
    client_body_timeout 120s;

    sendfile off;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php\$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param PHP_VALUE "upload_max_filesize = 100M \n post_max_size=100M";
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTP_PROXY "";
        fastcgi_intercept_errors off;
        fastcgi_buffer_size 16k;
        fastcgi_buffers 4 16k;
        fastcgi_connect_timeout 300;
        fastcgi_send_timeout 300;
        fastcgi_read_timeout 300;
    }

    location ~ /\.ht {
        deny all;
    }
}
EOF

ln -sf /etc/nginx/sites-available/pterodactyl.conf /etc/nginx/sites-enabled/pterodactyl.conf
rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl restart nginx

# ==============================================================
# 10. SSL (OPSIONAL)
# ==============================================================
if [[ "$WANT_SSL" == "y" || "$WANT_SSL" == "Y" ]]; then
  info "Install Certbot & pasang SSL..."
  apt install -y certbot python3-certbot-nginx
  certbot --nginx -d "${PANEL_DOMAIN}" --non-interactive --agree-tos -m "${ADMIN_EMAIL}" --redirect || \
    warn "Certbot gagal. Pastikan domain sudah diarahkan (A record) ke IP VPS ini, lalu jalankan manual: certbot --nginx -d ${PANEL_DOMAIN}"
else
  warn "SSL dilewati. Panel akan jalan di HTTP saja untuk sementara."
fi

# ==============================================================
# 11. INSTALL DOCKER (untuk Wings)
# ==============================================================
info "Install Docker..."
curl -sSL https://get.docker.com/ | sh
systemctl enable --now docker

# ==============================================================
# 12. INSTALL WINGS
# ==============================================================
info "Install Wings daemon..."
mkdir -p /etc/pterodactyl
curl -L -o /usr/local/bin/wings "https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_amd64"
chmod u+x /usr/local/bin/wings

cat > /etc/systemd/system/wings.service <<'EOF'
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
WorkingDirectory=/etc/pterodactyl
ExecStart=/usr/local/bin/wings
Restart=on-failure
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
warn "Wings belum di-enable otomatis — kamu perlu bikin config.yml dulu dari panel (lihat langkah terakhir di bawah)."

# ==============================================================
# SELESAI
# ==============================================================
echo
echo "=================================================="
echo -e " ${GREEN}INSTALASI PANEL + WINGS SELESAI${NC}"
echo "=================================================="
echo " URL Panel   : ${PANEL_SCHEME}://${PANEL_HOST}"
echo " Admin Email : ${ADMIN_EMAIL}"
echo " Admin User  : ${ADMIN_USER}"
echo
echo "LANGKAH TERAKHIR (manual, wajib via browser):"
echo " 1. Buka panel di browser, login sebagai admin."
echo " 2. Masuk ke Admin > Locations, buat 1 location."
echo " 3. Masuk ke Admin > Nodes > Create New, isi domain/IP VPS ini (FQDN node)."
echo " 4. Setelah node dibuat, buka tab 'Configuration', copy isi config.yml yang muncul."
echo " 5. Paste ke file ini di VPS:"
echo "       /etc/pterodactyl/config.yml"
echo " 6. Lalu jalankan:"
echo "       systemctl enable --now wings"
echo " 7. Cek status: systemctl status wings"
echo
echo " Pastikan port 80/443 (panel) dan 8080/2022 (wings) terbuka di firewall."
echo "=================================================="
