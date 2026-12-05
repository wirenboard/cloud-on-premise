#!/usr/bin/env bash
# Идемпотентная установка Wiren Board On-Premise на чистую Ubuntu 24.04.
# Конфигурация — /etc/onprem/install.env (пишет cloud-init), TLS-ключи lego — /etc/onprem/acme.env.
# Повторный запуск безопасен: каждый шаг сначала проверяет, сделан ли он.
set -euo pipefail

CONF=${ONPREM_CONF:-/etc/onprem/install.env}
ACME_CONF=${ONPREM_ACME_CONF:-/etc/onprem/acme.env}
LOG=${ONPREM_LOG:-/var/log/onprem-install.log}
exec > >(tee -a "$LOG") 2>&1

log() { printf '[onprem %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { log "ОШИБКА: $*"; exit 1; }

# ONPREM_BAKE=1 — сборка образа (Packer): только Docker, код выпуска и образы контейнеров, без домена и паролей.
# Домен, пароли и сертификат образ не содержит: их при первой загрузке приносит тот же user-data, и скрипт доделывает остальное.
BAKE=${ONPREM_BAKE:-0}
BAKE_DIR=${ONPREM_BAKE_DIR:-/opt/onprem-release}
if [ "$BAKE" = 1 ]; then
  : "${ONPREM_VERSION:?}"
else
  [ -r "$CONF" ] || die "нет $CONF"
  set -a
  # shellcheck disable=SC1090
  . "$CONF"
  set +a
  : "${ABSOLUTE_SERVER:?}" "${ADMIN_EMAIL:?}"
  : "${ADMIN_PASSWORD_MODE:=given}" "${ADMIN_PASSWORD:=}"
fi
: "${ONPREM_VERSION:?}" "${ONPREM_REPO_URL:=https://github.com/wirenboard/cloud-on-premise.git}"
: "${DATA_DEVICE:=auto}" "${DATA_MOUNT:=/data}" "${INSTALL_DIR:=/data/cloud-on-premise}"
: "${TLS_MODE:=letsencrypt-dns}" "${EMAIL_ENABLED:=False}"
DONE_DIR=/var/lib/onprem-install
mkdir -p "$DONE_DIR"

# ---------- 1. диск данных ----------
setup_data_disk() {
  if mountpoint -q "$DATA_MOUNT"; then log "диск данных уже смонтирован"; return; fi
  local dev=$DATA_DEVICE
  if [ "$dev" = auto ]; then
    local root_disk d
    root_disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" | head -1)
    dev=""
    while read -r d; do
      [ "$d" = "$root_disk" ] && continue
      # целый диск без разделов и без файловой системы — или с нашей меткой
      if [ -z "$(lsblk -no FSTYPE "/dev/$d" | tr -d '[:space:]')" ] || \
         [ "$(blkid -s LABEL -o value "/dev/$d" 2>/dev/null || true)" = onprem-data ]; then
        dev=/dev/$d; break
      fi
    done < <(lsblk -dbno NAME,TYPE,RM,SIZE | awk '$2=="disk" && $3==0 && $1!~/^(fd|loop|ram|sr)/ && $4>=1073741824{print $1}')
  fi
  if [ -z "$dev" ] || [ ! -b "$(readlink -f "$dev")" ]; then
    log "отдельного диска данных нет — данные остаются на корневом диске"
    mkdir -p "$DATA_MOUNT"; return
  fi
  if ! blkid "$dev" >/dev/null 2>&1; then
    log "форматирую $dev (ext4, метка onprem-data)"
    mkfs.ext4 -q -L onprem-data "$dev"
  fi
  mkdir -p "$DATA_MOUNT"
  grep -q 'LABEL=onprem-data' /etc/fstab || \
    echo "LABEL=onprem-data $DATA_MOUNT ext4 defaults,nofail 0 2" >> /etc/fstab
  mount "$DATA_MOUNT"
  log "диск данных $dev → $DATA_MOUNT"
}

# ---------- 2. Docker ----------
install_docker() {
  if docker compose version >/dev/null 2>&1; then log "docker compose уже есть"; return; fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl git make openssl gnupg
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  # shellcheck disable=SC1091
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
}

configure_docker_root() {
  local root=$DATA_MOUNT/docker
  if [ -f /etc/docker/daemon.json ] && grep -q "$root" /etc/docker/daemon.json; then return; fi
  mkdir -p "$root" /etc/docker
  # образ собран с предзагруженными образами контейнеров в /var/lib/docker — переносим на диск данных, а не качаем заново
  if [ -f /var/lib/onprem-baked ] && [ "$root" != /var/lib/docker ] && [ -d /var/lib/docker/image ] && [ -z "$(ls -A "$root")" ]; then
    log "переношу образы из образа ВМ на диск данных"
    systemctl stop docker docker.socket
    cp -a /var/lib/docker/. "$root"/
    rm -rf /var/lib/docker/*
  fi
  # containerd-snapshotter выключен: иначе образы (≈15 ГБ) уходят в /var/lib/containerd на системный диск, мимо диска данных
  printf '{ "data-root": "%s", "features": { "containerd-snapshotter": false }, "log-driver": "json-file", "log-opts": { "max-size": "20m", "max-file": "5" } }\n' "$root" \
    > /etc/docker/daemon.json
  systemctl restart docker
  log "docker data-root → $root"
}

# ---------- 3. код выпуска ----------
fetch_release() {
  if [ -d "$INSTALL_DIR/.git" ]; then
    log "репозиторий уже клонирован"
  elif [ -d "$BAKE_DIR/.git" ] && [ "$(git -C "$BAKE_DIR" describe --tags --always 2>/dev/null)" = "$ONPREM_VERSION" ]; then
    log "беру запечённый в образ выпуск из $BAKE_DIR"
    mkdir -p "$(dirname "$INSTALL_DIR")"; cp -a "$BAKE_DIR" "$INSTALL_DIR"
  else
    git clone --quiet "$ONPREM_REPO_URL" "$INSTALL_DIR"
  fi
  # в сеть (GitHub) — только если нужной версии нет локально: запечённый в образ выпуск ставится без внешних зависимостей
  if ! git -C "$INSTALL_DIR" rev-parse --quiet --verify "$ONPREM_VERSION^{commit}" >/dev/null; then
    git -C "$INSTALL_DIR" fetch --quiet --tags
  fi
  git -C "$INSTALL_DIR" -c advice.detachedHead=false checkout --quiet "$ONPREM_VERSION"
  log "выпуск: $(git -C "$INSTALL_DIR" describe --tags --always)"
}

# ---------- 3а. пароль администратора ----------
# ADMIN_PASSWORD_MODE=given    — пароль пришёл в конфиге (Terraform: из tfvars).
# ADMIN_PASSWORD_MODE=generate — пароль придумывает эта ВМ (AWS Marketplace запрещает пароль из формы): 24 символа
#   [A-Za-z0-9] (без / ? # [ ], их не принимает .env выпуска), файл $PASSWORD_FILE (0600) и, если задан
#   ADMIN_PASSWORD_SSM_PATH, SecureString в SSM Parameter Store по ключам роли ВМ. Пароль нигде не печатается.
PASSWORD_FILE=${ONPREM_PASSWORD_FILE:-/root/onprem-admin-password}
IMDS=${ONPREM_IMDS:-http://169.254.169.254}

generate_password() {
  local p
  while :; do
    p=$(openssl rand -base64 64 | tr -dc 'A-Za-z0-9' | head -c 24)
    # в пароле есть строчная, прописная и цифра
    [ "${#p}" -eq 24 ] && [[ $p =~ [a-z] && $p =~ [A-Z] && $p =~ [0-9] ]] && break
  done
  printf '%s' "$p"
}

# Кладёт параметр в SSM по ключам роли ВМ (IMDSv2, подпись curl --aws-sigv4): ssm_put <путь> <значение> <SecureString|String> <описание> <что-писали>.
# Любой сбой — только сообщение (возврат 0): пароль всё равно лежит в файле, состояние — в файле состояния.
ssm_put() {
  local path=$1 val=$2 type=$3 desc=$4 what=$5 tok role creds ak sk st region tmp rc=0
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  chmod 700 "$tmp"
  tok=$(curl -fsS -m 5 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 120' "$IMDS/latest/api/token") || tok=""
  [ -n "$tok" ] || { log "SSM: метаданные ВМ (IMDS) недоступны — $what только на ВМ"; return 0; }
  role=$(curl -fsS -m 5 -H "X-aws-ec2-metadata-token: $tok" "$IMDS/latest/meta-data/iam/security-credentials/" | head -1) || role=""
  [ -n "$role" ] || { log "SSM: у ВМ нет IAM-роли — $what только на ВМ"; return 0; }
  creds=$(curl -fsS -m 5 -H "X-aws-ec2-metadata-token: $tok" "$IMDS/latest/meta-data/iam/security-credentials/$role") || creds=""
  region=$(curl -fsS -m 5 -H "X-aws-ec2-metadata-token: $tok" "$IMDS/latest/meta-data/placement/region") || region=""
  ak=$(printf '%s' "$creds" | sed -n 's/.*"AccessKeyId" *: *"\([^"]*\)".*/\1/p')
  sk=$(printf '%s' "$creds" | sed -n 's/.*"SecretAccessKey" *: *"\([^"]*\)".*/\1/p')
  st=$(printf '%s' "$creds" | sed -n 's/.*"Token" *: *"\([^"]*\)".*/\1/p')
  if [ -z "$ak" ] || [ -z "$sk" ] || [ -z "$st" ] || [ -z "$region" ]; then
    log "SSM: не удалось получить ключи роли или регион — $what только на ВМ"; return 0
  fi
  # тело и ключи — в файлах 0600, а не в аргументах (их видно в ps)
  umask 077
  printf '{"Name":"%s","Value":"%s","Type":"%s","Overwrite":true,"Description":"%s"}' "$path" "$val" "$type" "$desc" > "$tmp/body"
  printf 'user = "%s:%s"\nheader = "x-amz-security-token: %s"\n' "$ak" "$sk" "$st" > "$tmp/curl.conf"
  curl -sS -m 30 -o "$tmp/resp" -w '%{http_code}' --config "$tmp/curl.conf" \
    --aws-sigv4 "aws:amz:$region:ssm" -X POST "https://ssm.$region.amazonaws.com/" \
    -H 'Content-Type: application/x-amz-json-1.1' -H 'X-Amz-Target: AmazonSSM.PutParameter' \
    --data-binary "@$tmp/body" > "$tmp/code" 2>"$tmp/err" || rc=$?
  if [ "$rc" = 0 ] && [ "$(cat "$tmp/code")" = 200 ]; then
    log "$what записан в SSM Parameter Store: $path ($region)"
  else
    log "SSM: запись не удалась (curl rc=$rc, http $(cat "$tmp/code" 2>/dev/null || true); $(head -c 200 "$tmp/resp" 2>/dev/null | tr -d '\n')) — $what только на ВМ"
  fi
  return 0
}

publish_password_ssm() {
  ssm_put "$1" "$2" SecureString "On-Premise administrator password" "пароль администратора (файл $PASSWORD_FILE)"
}

setup_admin_password() {
  case "$ADMIN_PASSWORD_MODE" in
    given) [ -n "$ADMIN_PASSWORD" ] || die "ADMIN_PASSWORD_MODE=given, но ADMIN_PASSWORD пуст" ;;
    generate)
      if [ -s "$PASSWORD_FILE" ]; then
        ADMIN_PASSWORD=$(cat "$PASSWORD_FILE"); log "пароль администратора уже сгенерирован ($PASSWORD_FILE)"
      else
        ADMIN_PASSWORD=$(generate_password)
        ( umask 077; printf '%s\n' "$ADMIN_PASSWORD" > "$PASSWORD_FILE" )
        log "сгенерирован пароль администратора → $PASSWORD_FILE (0600)"
      fi
      ADMIN_PASSWORD=${ADMIN_PASSWORD%$'\n'}
      if [ -n "${ADMIN_PASSWORD_SSM_PATH:-}" ]; then publish_password_ssm "$ADMIN_PASSWORD_SSM_PATH" "$ADMIN_PASSWORD"; fi ;;
    *) die "неизвестный ADMIN_PASSWORD_MODE=$ADMIN_PASSWORD_MODE" ;;
  esac
}

# ---------- 3б. ожидание делегирования домена ----------
# Сертификат Let's Encrypt (DNS-01) выпустить нельзя, пока домен не делегирован на серверы имён зоны. Клиент делегирует
# домен у регистратора уже после создания стека, поэтому установка не падает, а ждёт: состояние waiting-dns-delegation
# (журнал, $STATE_FILE, SSM $STATUS_SSM_PATH), systemd-таймер повторяет скрипт каждые 10 минут до DNS_WAIT_HOURS часов
# (0 — не ждать), затем состояние failed. Признак делегирования — A-запись домена видна через публичный резолвер.
STATE_FILE=${ONPREM_STATE_FILE:-/var/lib/onprem/state}
WAIT_SINCE_FILE=${ONPREM_WAIT_SINCE_FILE:-/var/lib/onprem/dns-wait-since}
UNIT_DIR=${ONPREM_UNIT_DIR:-/etc/systemd/system}
SELF=${ONPREM_SELF:-/usr/local/sbin/install-onprem.sh}
: "${DNS_CHECK_RESOLVER:=1.1.1.1}" "${DNS_WAIT_HOURS:=72}" "${STATUS_SSM_PATH:=}"

set_state() { # <состояние> <пояснение без кавычек>
  mkdir -p "$(dirname "$STATE_FILE")"
  printf '%s %s: %s\n' "$(date -u +%FT%TZ)" "$1" "$2" > "$STATE_FILE"
  log "состояние: $1 — $2"
  if [ -n "$STATUS_SSM_PATH" ]; then ssm_put "$STATUS_SSM_PATH" "$1: $2" String "On-Premise installation status" "состояние установки"; fi
}

dns_delegated() {
  if ! command -v dig >/dev/null; then apt-get install -y -qq bind9-dnsutils >/dev/null 2>&1 || true; fi
  command -v dig >/dev/null || { log "нет dig — проверку делегирования пропускаю"; return 0; }
  [ -n "$(dig +short +time=5 +tries=1 A "$ABSOLUTE_SERVER" "@$DNS_CHECK_RESOLVER" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1)" ]
}

install_resume_timer() {
  [ -f "$UNIT_DIR/onprem-resume.timer" ] && return 0
  cat > "$UNIT_DIR/onprem-resume.service" <<UNIT
[Unit]
Description=Resume On-Premise installation (waiting for DNS delegation)
[Service]
Type=oneshot
ExecStart=$SELF
UNIT
  cat > "$UNIT_DIR/onprem-resume.timer" <<UNIT
[Unit]
Description=Retry On-Premise installation every 10 minutes
[Timer]
OnBootSec=10min
OnUnitActiveSec=10min
[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now onprem-resume.timer
}

stop_resume_timer() {
  if [ -f "$UNIT_DIR/onprem-resume.timer" ]; then systemctl disable --now onprem-resume.timer || true; fi
}

# 0 — продолжать установку; 10 — ждём делегирования (повтор по таймеру); 1 — срок вышел
wait_for_delegation() {
  [ "$TLS_MODE" = letsencrypt-dns ] && [ "$DNS_WAIT_HOURS" != 0 ] || return 0
  if [ -s "$INSTALL_DIR/tls/fullchain.pem" ] || dns_delegated; then
    rm -f "$WAIT_SINCE_FILE"; stop_resume_timer
    set_state installing "домен $ABSOLUTE_SERVER виден в DNS, выпускаю сертификат"
    return 0
  fi
  local now since
  now=$(date +%s)
  mkdir -p "$(dirname "$WAIT_SINCE_FILE")"
  [ -s "$WAIT_SINCE_FILE" ] || echo "$now" > "$WAIT_SINCE_FILE"
  since=$(cat "$WAIT_SINCE_FILE")
  if [ $((now - since)) -ge $((DNS_WAIT_HOURS * 3600)) ]; then
    stop_resume_timer
    set_state failed "домен $ABSOLUTE_SERVER не делегирован за $DNS_WAIT_HOURS ч. Делегируйте домен на серверы имён зоны, затем на ВМ: rm $WAIT_SINCE_FILE; $SELF"
    return 1
  fi
  set_state waiting-dns-delegation "делегируйте домен $ABSOLUTE_SERVER на серверы имён зоны (выход стека NameServers); проверка раз в 10 минут, жду до $DNS_WAIT_HOURS ч"
  install_resume_timer
  return 10
}

# ---------- 4. .env ----------
write_env() {
  cd "$INSTALL_DIR"
  [ -f .env ] && { log ".env уже есть — не перезаписываю"; return; }
  umask 077
  {
    echo "ABSOLUTE_SERVER=$ABSOLUTE_SERVER"
    echo "EMAIL_ENABLED=$EMAIL_ENABLED"
    echo "ADMIN_EMAIL=$ADMIN_EMAIL"
    echo "ADMIN_PASSWORD=$ADMIN_PASSWORD"
    echo "GRAFANA_ADMIN_USER=${GRAFANA_ADMIN_USER:-grafana_admin}"
    echo "GRAFANA_ADMIN_PASSWORD=${GRAFANA_ADMIN_PASSWORD:-$(openssl rand -hex 16)}"
    echo "TUNNEL_DASHBOARD_USER=${TUNNEL_DASHBOARD_USER:-tunnel_admin}"
    echo "TUNNEL_DASHBOARD_PASSWORD=${TUNNEL_DASHBOARD_PASSWORD:-$(openssl rand -hex 16)}"
    echo "POSTGRES_DB=${POSTGRES_DB:-wbcloud}"
    echo "POSTGRES_USER=${POSTGRES_USER:-wbcloud}"
    echo "POSTGRES_PASSWORD=${POSTGRES_PASSWORD:-$(openssl rand -hex 16)}"
    if [ "$EMAIL_ENABLED" != False ] && [ "$EMAIL_ENABLED" != false ]; then
      for v in EMAIL_HOST EMAIL_PORT EMAIL_HOST_USER EMAIL_HOST_PASSWORD EMAIL_NOTIFICATIONS_FROM EMAIL_USE_TLS; do
        if [ -n "${!v:-}" ]; then echo "$v=${!v}"; fi
      done
    fi
    if [ -n "${EXTRA_ENV:-}" ]; then printf '%b\n' "$EXTRA_ENV"; fi
  } > .env
  chmod 600 .env
  make generate-env
}

# ---------- 5. TLS ----------
# Самоподписанный сертификат на домен и его подчинённые имена (проба без домена; браузер предупредит)
gen_self_signed() { # каталог
  local d=$1
  openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj "/CN=$ABSOLUTE_SERVER" \
    -addext "subjectAltName=DNS:$ABSOLUTE_SERVER,DNS:*.$ABSOLUTE_SERVER,DNS:*.http.$ABSOLUTE_SERVER,DNS:*.ssh.$ABSOLUTE_SERVER,DNS:*.apps.$ABSOLUTE_SERVER" \
    -keyout "$d/privkey.pem" -out "$d/fullchain.pem" 2>/dev/null
  chmod 0644 "$d/fullchain.pem"; chmod 0600 "$d/privkey.pem"
}
setup_tls() {
  cd "$INSTALL_DIR"
  mkdir -p tls
  if [ -s tls/fullchain.pem ] && [ -s tls/privkey.pem ]; then log "сертификат уже лежит в tls/"; return; fi
  case "$TLS_MODE" in
    provided)
      [ -s /etc/onprem/tls/fullchain.pem ] || die "TLS_MODE=provided, но /etc/onprem/tls/fullchain.pem нет"
      install -m 0644 /etc/onprem/tls/fullchain.pem tls/fullchain.pem
      install -m 0600 /etc/onprem/tls/privkey.pem tls/privkey.pem ;;
    letsencrypt-dns)
      : "${ACME_EMAIL:?}" "${ACME_DNS_PROVIDER:?}"
      install_lego
      set -a
      # shellcheck disable=SC1090
      if [ -r "$ACME_CONF" ]; then . "$ACME_CONF"; fi
      set +a
      if [ "$ACME_DNS_PROVIDER" = yandexcloud ] && [ -z "${YANDEX_CLOUD_IAM_TOKEN:-}" ]; then
        write_yc_token_helper
        YANDEX_CLOUD_IAM_TOKEN=$(/usr/local/bin/onprem-yc-token)
        export YANDEX_CLOUD_IAM_TOKEN
      fi
      local args=(--accept-tos --email "$ACME_EMAIL" --dns "$ACME_DNS_PROVIDER" --path /etc/onprem/lego)
      if [ -n "${ACME_SERVER_URL:-}" ]; then args+=(--server "$ACME_SERVER_URL"); fi
      for d in "$ABSOLUTE_SERVER" "*.$ABSOLUTE_SERVER" "*.http.$ABSOLUTE_SERVER" "*.ssh.$ABSOLUTE_SERVER" "*.apps.$ABSOLUTE_SERVER"; do
        args+=(--domains "$d")
      done
      lego "${args[@]}" run
      install -m 0644 "/etc/onprem/lego/certificates/${ABSOLUTE_SERVER}.crt" tls/fullchain.pem
      install -m 0600 "/etc/onprem/lego/certificates/${ABSOLUTE_SERVER}.key" tls/privkey.pem
      install_renew_timer ;;
    self-signed)
      gen_self_signed tls
      log "TLS_MODE=self-signed: выпущен самоподписанный сертификат на 90 дней; настоящий — положите в $INSTALL_DIR/tls и make reload-certs" ;;
    none) log "TLS_MODE=none: сертификат должен быть положен в $INSTALL_DIR/tls вручную"; return 0 ;;
    *) die "неизвестный TLS_MODE=$TLS_MODE" ;;
  esac
}

install_lego() {
  command -v lego >/dev/null && return
  local ver=${LEGO_VERSION:-v4.21.0} arch
  arch=$(dpkg --print-architecture)
  curl -fsSL "https://github.com/go-acme/lego/releases/download/${ver}/lego_${ver}_linux_${arch}.tar.gz" | tar -xz -C /usr/local/bin lego
}

# IAM-токен сервисного аккаунта ВМ (живёт ~12 ч) из метаданных; нужен lego yandexcloud и при продлении
write_yc_token_helper() {
  cat > /usr/local/bin/onprem-yc-token <<'H'
#!/bin/sh
curl -fsS -H 'Metadata-Flavor: Google' http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p'
H
  chmod 0755 /usr/local/bin/onprem-yc-token
}

install_renew_timer() {
  local yc_pre=""
  if [ "$ACME_DNS_PROVIDER" = yandexcloud ]; then
    write_yc_token_helper
    # $$ — systemd превращает в $, чтобы подстановку сделал bash, а не systemd
    # shellcheck disable=SC2016
    yc_pre='[ -n "$$YANDEX_CLOUD_IAM_TOKEN" ] || export YANDEX_CLOUD_IAM_TOKEN=$$(/usr/local/bin/onprem-yc-token);'
  fi
  cat > /etc/systemd/system/onprem-cert-renew.service <<UNIT
[Unit]
Description=Renew On-Premise TLS certificate (lego DNS-01)
[Service]
Type=oneshot
EnvironmentFile=-$ACME_CONF
ExecStart=/bin/bash -c '$yc_pre lego --accept-tos --email "$ACME_EMAIL" --dns "$ACME_DNS_PROVIDER" --path /etc/onprem/lego $(printf -- "--domains %q " "$ABSOLUTE_SERVER" "*.$ABSOLUTE_SERVER" "*.http.$ABSOLUTE_SERVER" "*.ssh.$ABSOLUTE_SERVER" "*.apps.$ABSOLUTE_SERVER") renew --days 30 && install -m 0644 /etc/onprem/lego/certificates/${ABSOLUTE_SERVER}.crt $INSTALL_DIR/tls/fullchain.pem && install -m 0600 /etc/onprem/lego/certificates/${ABSOLUTE_SERVER}.key $INSTALL_DIR/tls/privkey.pem && make -C $INSTALL_DIR reload-certs'
UNIT
  cat > /etc/systemd/system/onprem-cert-renew.timer <<UNIT
[Unit]
Description=Weekly TLS renewal check
[Timer]
OnCalendar=weekly
RandomizedDelaySec=6h
Persistent=true
[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now onprem-cert-renew.timer
}

# ---------- 6. запуск и автозапуск ----------
start_stack() {
  # docker compose читает VERSION из окружения (Makefile задаёт его из файла VERSION) — юнит без этого падает после перезагрузки
  cat > /usr/local/bin/onprem-compose <<WRAP
#!/bin/sh
cd "$INSTALL_DIR" || exit 1
VERSION=\$(tr -d '[:space:]' < VERSION)
export VERSION
exec /usr/bin/docker compose "\$@"
WRAP
  chmod 0755 /usr/local/bin/onprem-compose
  cat > /etc/systemd/system/onprem.service <<UNIT
[Unit]
Description=Wiren Board On-Premise (docker compose)
Requires=docker.service
After=docker.service network-online.target $(systemd-escape -p --suffix=mount "$DATA_MOUNT")
[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=$INSTALL_DIR
ExecStart=/usr/local/bin/onprem-compose up -d
ExecStop=/usr/local/bin/onprem-compose stop
TimeoutStartSec=900
# при старте всего стека после перезагрузки backend может не успеть стать healthy в окне compose — повторить
Restart=on-failure
RestartSec=30
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable onprem.service
  cd "$INSTALL_DIR"
  if [ "$TLS_MODE" = none ] && [ ! -s tls/fullchain.pem ]; then
    log "сертификата нет — запуск отложен (положите tls/*.pem и выполните make run)"; return
  fi
  make run
  # make run поднимает контейнеры в обход юнита; без start юнит до первой перезагрузки inactive и
  # `systemctl stop|restart onprem` контейнеры не трогает (замер Q4b.7b). up -d здесь — no-op, юнит становится active.
  systemctl start onprem.service
}

bake() {
  # в образ: docker (data-root по умолчанию), lego, код выпуска, образы контейнеров; ничего секретного
  DATA_MOUNT=/var/lib/docker-unused
  install_docker
  # образы должны лечь в /var/lib/docker (overlay2), а не в containerd: иначе при первой загрузке их не перенести на диск данных
  mkdir -p /etc/docker
  printf '{ "features": { "containerd-snapshotter": false } }\n' > /etc/docker/daemon.json
  systemctl restart docker
  install_lego
  rm -rf "$BAKE_DIR"; git clone --quiet "$ONPREM_REPO_URL" "$BAKE_DIR"
  git -C "$BAKE_DIR" -c advice.detachedHead=false checkout --quiet "$ONPREM_VERSION"
  # compose читает .env; для pull нужны только VERSION и ненулевые переменные — берём .env.example
  ( cd "$BAKE_DIR" && VERSION=$(tr -d '[:space:]' < VERSION) && export VERSION && \
    cp .env.example /tmp/bake.env && docker compose --env-file /tmp/bake.env pull --quiet && rm -f /tmp/bake.env )
  if [ -z "$(ls -A /var/lib/docker/overlay2 2>/dev/null)" ]; then die "образы контейнеров не в /var/lib/docker/overlay2"; fi
  touch /var/lib/onprem-baked
  log "образ подготовлен: $(git -C "$BAKE_DIR" describe --tags --always), образов: $(docker images -q | wc -l)"
}

main() {
  if [ "$BAKE" = 1 ]; then bake; return; fi
  exec 9>"$DONE_DIR/lock"; flock -n 9 || { log "другой запуск установки уже идёт"; return 0; }
  setup_data_disk
  install_docker
  configure_docker_root
  fetch_release
  setup_admin_password
  write_env
  local rc=0
  wait_for_delegation || rc=$?
  [ "$rc" = 10 ] && return 0
  [ "$rc" = 0 ] || exit 1
  setup_tls
  start_stack
  touch "$DONE_DIR/done"
  set_state running "готово: https://$ABSOLUTE_SERVER"
  log "готово: https://$ABSOLUTE_SERVER"
}
main "$@"
