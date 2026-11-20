#!/usr/bin/env bash
# Проверка ВМ, запущенной из образа On-Premise, по требованиям площадок (Yandex Cloud Marketplace, AWS Marketplace).
# Запускать внутри ВМ от root: sudo bash check-image.sh [--no-apt-update] [путь/к/yc-image-cleanup.sh]
# Площадка Yandex даёт свою проверку (github.com/yandex-cloud/marketplace, products-prepare/linux): если путь передан — запускается и она (-t).
# Пункты AWS — по выписке notes/aws-marketplace-docs.md («AMI product policies»). «Запечённым» считается файл, изменённый
# раньше первой загрузки ВМ (создания каталога экземпляра cloud-init): всё, что появилось после, принесла ВМ клиента.
# --no-apt-update — не обновлять списки пакетов (нет сети); тогда пункт об ожидающих обновлениях безопасности пропускается.
set -uo pipefail
rc=0
ok()   { echo "PASS  $*"; }
bad()  { echo "FAIL  $*"; rc=1; }
skip() { echo "SKIP  $*"; }
indent() { local l; while IFS= read -r l; do echo "      $l"; done <<< "$1"; }
chk()  { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
apt_update=1
if [ "${1:-}" = --no-apt-update ]; then apt_update=0; shift; fi

# --- общее (Yandex и AWS) ---
chk "вход по паролю в sshd выключен"            bash -c "sshd -T | grep -qi '^passwordauthentication no'"
chk "root по паролю не входит"                  bash -c "sshd -T | grep -qiE '^permitrootlogin (no|prohibit-password|without-password)'"
chk "ssh-сервер стартует сам (ssh.service или ssh.socket в Ubuntu 24.04)" bash -c "systemctl is-enabled ssh || systemctl is-enabled ssh.socket || systemctl is-enabled sshd"
chk "cloud-init установлен"                     command -v cloud-init
chk "серийная консоль ttyS0 включена"           bash -c "grep -q ttyS0 /proc/cmdline"
chk "swap в fstab нет"                          bash -c "! grep -Eq '[[:space:]]swap[[:space:]]' /etc/fstab"
chk "диск в fstab — по UUID/LABEL"              bash -c "! grep -E '^/dev/(vd|sd|xvd|nvme)' /etc/fstab"
chk "модули virtio загружены или встроены"      bash -c "lsmod | grep -q virtio_net || modinfo virtio_net"
# служба появляется при установке (user-data); на ВМ из образа без user-data (так её видит сканер площадки) её ещё нет
if [ -e /etc/systemd/system/onprem.service ]; then chk "служба On-Premise включена (переживает перезагрузку)" systemctl is-enabled onprem.service
else skip "служба On-Premise: установка не выполнялась (ВМ без user-data) — служба создаётся при установке"; fi
chk "Docker включён в автозапуск"               systemctl is-enabled docker
chk "в запечённом выпуске нет рабочего .env (паролей до первой настройки нет)" bash -c "[ ! -e /opt/onprem-release/.env ]"
chk "sudoers без NOPASSWD для всех"             bash -c "! grep -rhE '^[^#]*ALL=\\(ALL(:ALL)?\\) +NOPASSWD' /etc/sudoers /etc/sudoers.d/ 2>/dev/null | grep -v -E '^(%?(sudo|admin|ubuntu|root))'"

# --- AWS Marketplace ---
# момент первой загрузки: рождение каталога экземпляра cloud-init (если ФС не хранит время рождения — его mtime)
iid=$(cat /var/lib/cloud/data/instance-id 2>/dev/null || true)
idir=/var/lib/cloud/instances/$iid
first_boot=0
if [ -n "$iid" ] && [ -d "$idir" ]; then
  first_boot=$(stat -c %W "$idir"); [ "$first_boot" -gt 0 ] 2>/dev/null || first_boot=$(stat -c %Y "$idir")
fi

chk "у root нет пароля (заблокирован)"          bash -c "awk -F: '\$1==\"root\" && \$2 ~ /^[!*]/ {f=1} END {exit !f}' /etc/shadow"
chk "ни у одного пользователя нет пароля или пустого пароля (нет хешей в образе)" \
                                                bash -c "! awk -F: '\$2 !~ /^[!*]/ {print \$1; f=1} END {exit !f}' /etc/shadow"
chk "есть пользователь с правами sudo (клиент получает полные права)" \
                                                bash -c "getent group sudo admin | cut -d: -f4 | tr ',' '\n' | grep -q . || grep -rqsE '^[^#%]*ALL=\\(ALL' /etc/sudoers.d/"
# authorized_keys допустимы только от запуска: каждый ключ должен быть в данных cloud-init этой ВМ (ключевая пара AWS / user-data)
akeys_from_launch() {
  local f k bad_keys=0
  for f in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    [ -f "$f" ] || continue
    while read -r k; do
      [ -n "$k" ] || continue
      grep -rqaF -- "$k" /var/lib/cloud/instance/ /run/cloud-init/ 2>/dev/null || { echo "ключ не от запуска: $f" >&2; bad_keys=1; }
    done < <(grep -oE '(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp[0-9]+|sk-[a-z0-9@.-]+) [A-Za-z0-9+/=]+' "$f" | awk '{print $2}')
  done
  return $bad_keys
}
if [ "$first_boot" -gt 0 ]; then
  if akeys_from_launch; then ok "authorized_keys — только ключи, переданные при запуске (в образе ключей нет)"
  else bad "authorized_keys — есть ключ, не переданный при запуске (запечён в образ)"; fi
  host_keys_fresh() { local k; for k in /etc/ssh/ssh_host_*_key; do [ "$(stat -c %Y "$k")" -ge "$first_boot" ] || return 1; done; }
  if host_keys_fresh; then ok "ключи ssh-хоста созданы при первой загрузке, а не взяты из образа"
  else bad "ключи ssh-хоста старше первой загрузки — взяты из образа"; fi
  # закрытые ключи и ключи AWS в запечённых файлах; /var/lib/docker (слои образов контейнеров) не смотрим — их проверяет сканер образов
  baked_secrets() {
    find /etc /opt /root /home /usr/local /srv /var/lib -xdev -type f -size -1024k ! -newermt "@$first_boot" \
         -not -path '/var/lib/docker/*' -not -path '/var/lib/containerd/*' -not -path '/var/lib/cloud/*' -print0 2>/dev/null \
      | xargs -0 -r grep -lIsE -- '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----|AKIA[0-9A-Z]{16}|aws_secret_access_key' 2>/dev/null
  }
  found=$(baked_secrets)
  if [ -z "$found" ]; then ok "в запечённых файлах нет закрытых ключей и ключей AWS"
  else bad "в запечённых файлах есть закрытые ключи или ключи AWS:"; indent "$found"; fi
else
  skip "ключи и секреты образа: не найден каталог экземпляра cloud-init — нельзя отличить запечённое от принесённого"
fi
chk "нет зашифрованных файловых систем (dm-crypt/LUKS)"  bash -c "! lsblk -rno TYPE | grep -qx crypt && ! blkid -t TYPE=crypto_LUKS >/dev/null"
chk "архитектура x86-64 или arm64"                bash -c "case \$(uname -m) in x86_64|aarch64) ;; *) exit 1;; esac"
# площадка сканирует образ по ssh из 10.0.0.0/16, 10.2.0.0/16, 10.17.0.0/16: sshd на 22 на всех адресах, сетевой экран его не закрывает
chk "sshd слушает порт 22 на всех адресах (сканирование AWS)" bash -c "ss -ltnH | awk '{print \$4}' | grep -Eq '^(0\\.0\\.0\\.0|\\*|\\[::\\]):22\$'"
chk "сетевой экран ВМ не закрывает 22"           bash -c "! command -v ufw || ! ufw status | grep -q 'Status: active' || ufw status | grep -qE '^(22|OpenSSH)[ /].*ALLOW'"
if [ "$apt_update" = 1 ]; then
  if apt-get -o DPkg::Lock::Timeout=300 update -qq >/dev/null 2>&1; then
    pend=$(apt list --upgradable 2>/dev/null | grep -E -- '-security' | cut -d/ -f1)
    if [ -z "$pend" ]; then ok "нет ожидающих обновлений безопасности"
    else bad "ожидающие обновления безопасности ($(echo "$pend" | wc -l)):"; indent "$(head -20 <<< "$pend")"; fi
  else
    bad "нет ожидающих обновлений безопасности — не удалось обновить списки пакетов (нет сети? повторить или --no-apt-update)"
  fi
else
  skip "ожидающие обновления безопасности (--no-apt-update)"
fi

if [ -n "${1:-}" ]; then
  if bash "$1" -t; then ok "yc-image-cleanup.sh -t"; else bad "yc-image-cleanup.sh -t"; fi
fi
exit $rc
