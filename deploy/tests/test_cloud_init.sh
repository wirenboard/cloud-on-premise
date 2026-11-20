#!/usr/bin/env bash
# Тест рендера user-data: tofu apply (без провайдеров) → cloud-init schema → shell-разбор env → shellcheck.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "${TOOLS_ENV:-/work/tools/env.sh}"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cp -r "$here/../../deploy" "$tmp/deploy"   # чтобы не оставлять .terraform в репозитории
cd "$tmp/deploy/tests/render"
tofu init -input=false >/dev/null
tofu apply -auto-approve -input=false >/dev/null
tofu output -raw user_data > "$tmp/user-data.yaml"
fail() { echo "FAIL: $*"; exit 1; }

head -1 "$tmp/user-data.yaml" | grep -qx '#cloud-config' || fail "нет #cloud-config"
cloud-init schema --config-file "$tmp/user-data.yaml" | grep -q 'Valid schema' || fail "cloud-init schema"
echo "ok schema"

python3 -I - "$tmp/user-data.yaml" "$tmp" <<'PY'
import sys, yaml, base64, gzip
d = yaml.safe_load(open(sys.argv[1])); out = sys.argv[2]
f = {w["path"]: w for w in d["write_files"]}
open(out + "/install.env", "w").write(f["/etc/onprem/install.env"]["content"])
open(out + "/acme.env", "w").write(f["/etc/onprem/acme.env"]["content"])
open(out + "/install.sh", "wb").write(gzip.decompress(base64.b64decode(f["/usr/local/sbin/install-onprem.sh"]["content"])))
print("size", len(open(sys.argv[1]).read()))
PY
# значения с кавычками, $ и пробелами доходят до shell без искажений
bash -c 'set -a; . "$1"; [ "$ADMIN_PASSWORD" = "p'"'"'a ss\$w\"d" ] && [ "$ABSOLUTE_SERVER" = cloud.example.com ] && [ "$EMAIL_ENABLED" = True ] && [ "$EMAIL_HOST" = smtp.example.com ] && [ "$EXTRA_ENV" = "WORKER_CONCURRENCY=2" ]' _ "$tmp/install.env" || fail "install.env разбор"
bash -c 'set -a; . "$1"; [ "$YANDEX_CLOUD_IAM_TOKEN" = "t\$ok'"'"'en" ]' _ "$tmp/acme.env" || fail "acme.env разбор"
echo "ok env-quoting"
cmp "$tmp/install.sh" "$here/../cloud-init/install-onprem.sh" || fail "скрипт в user-data отличается от файла"
[ "$(wc -c < "$tmp/user-data.yaml")" -lt 16000 ] || fail "user-data > 16 КБ (лимит AWS)"
echo "ok size"
# регрессия Q4.V: пароли Grafana/дашборда — случайные, а не копия ADMIN_PASSWORD (v2.0.1 запрещает в них / ? # [ ])
grep -q 'GRAFANA_ADMIN_PASSWORD=${GRAFANA_ADMIN_PASSWORD:-$(openssl rand' "$here/../cloud-init/install-onprem.sh" || fail "GRAFANA_ADMIN_PASSWORD не случайный"
grep -q 'TUNNEL_DASHBOARD_PASSWORD=${TUNNEL_DASHBOARD_PASSWORD:-$(openssl rand' "$here/../cloud-init/install-onprem.sh" || fail "TUNNEL_DASHBOARD_PASSWORD не случайный"
! grep -q ':-\$ADMIN_PASSWORD' "$here/../cloud-init/install-onprem.sh" || fail "пароль админа копируется в другие"
echo "ok random-service-passwords"
shellcheck -s bash "$here/../cloud-init/install-onprem.sh" || fail shellcheck
echo "ok shellcheck"
# регрессия Q4.3: автопоиск диска данных не берёт дисковод fd0, cdrom, seed-диск < 1 ГиБ
filt=$(grep -o "awk '\$2==\"disk\"[^']*'" "$here/../cloud-init/install-onprem.sh" | head -1 | sed "s/^awk '//; s/'\$//")
[ -n "$filt" ] || fail "фильтр дисков не найден в install-onprem.sh"
got=$(printf 'fd0 disk 1 4096\nsr0 rom 1 1073741312\nvda disk 0 32212254720\nvdb disk 0 26843545600\nvdc disk 0 395264\nloop0 disk 0 99999999999\n' | awk "$filt" | tr '\n' ' ')
[ "$got" = "vda vdb " ] || fail "фильтр дисков вернул: $got"
echo "ok disk-filter"
# регрессия Q4.8: юнит автозапуска вызывает compose через обёртку, которая берёт VERSION из файла (без неё — «invalid reference format»)
grep -q '^ExecStart=/usr/local/bin/onprem-compose up -d$' "$here/../cloud-init/install-onprem.sh" || fail "юнит не использует onprem-compose"
mkdir -p "$tmp/inst"; printf 'v9.9.9\n' > "$tmp/inst/VERSION"
body=$(sed -n '/<<WRAP$/,/^WRAP$/p' "$here/../cloud-init/install-onprem.sh" | sed '1d;$d')
INSTALL_DIR="$tmp/inst" eval "cat <<WRAP
$body
WRAP" | sed "s#/usr/bin/docker#$tmp/fakedocker#" > "$tmp/wrap.sh"
printf '#!/bin/sh\necho "VERSION=$VERSION args=$*"\n' > "$tmp/fakedocker"; chmod +x "$tmp/fakedocker"
[ "$(sh "$tmp/wrap.sh" up -d)" = "VERSION=v9.9.9 args=compose up -d" ] || fail "обёртка не передаёт VERSION"
grep -q "^Restart=on-failure$" "$here/../cloud-init/install-onprem.sh" || fail "у юнита нет повтора при сбое"
echo "ok compose-wrapper"
# регрессия Q4.8: образы Docker не уходят мимо диска данных (containerd-snapshotter выключен, data-root на диске данных)
grep -q '"features": { "containerd-snapshotter": false }' "$here/../cloud-init/install-onprem.sh" || fail "containerd-snapshotter не выключен"
echo "ok docker-root"
# Q4.9: режим образа — без конфига и секретов, образы переносятся на диск данных, запечённый выпуск используется
inst="$here/../cloud-init/install-onprem.sh"
grep -q 'BAKE=${ONPREM_BAKE:-0}' "$inst" || fail "нет режима ONPREM_BAKE"
grep -q 'cp -a /var/lib/docker/. "$root"/' "$inst" || fail "нет переноса образов на диск данных"
grep -q 'cp -a "$BAKE_DIR" "$INSTALL_DIR"' "$inst" || fail "нет использования запечённого выпуска"
bake_body=$(sed -n '/^bake() {/,/^}/p' "$inst")
echo "$bake_body" | grep -qiE 'password|ABSOLUTE_SERVER|ACME' && fail "bake() трогает секреты/домен"
if command -v packer >/dev/null; then
  ( cd "$here/../packer" && packer validate -syntax-only . >/dev/null ) || fail "packer validate"
  echo "ok packer-syntax"
fi
echo "$bake_body" | grep -q '"containerd-snapshotter": false' || fail "bake() не выключает containerd-snapshotter (образы уйдут мимо /var/lib/docker)"
echo "ok bake-mode"
# Q4.10: из образа убран конфиг cloud-init сборки с ssh_pwauth (иначе вход по паролю включён, находка yc-image-cleanup -t)
cl="$here/../packer/cleanup.sh"
grep -q 'rm -f /etc/ssh/sshd_config.d/50-cloud-init.conf' "$cl" || fail "cleanup.sh не убирает 50-cloud-init.conf (вход по паролю в образе)"
grep -q 'bash_history' "$cl" && grep -q 'swap' "$cl" || fail "cleanup.sh: нет очистки истории/swap"
echo "ok image-cleanup"
for f in yandex/product.yaml aws/product.yaml check-image.sh REQUIREMENTS.md; do [ -s "$here/../marketplace/$f" ] || fail "нет marketplace/$f"; done
python3 -I -c "import yaml,sys;[yaml.safe_load(open(sys.argv[1]+'/'+f)) for f in ('yandex/product.yaml','aws/product.yaml')]" "$here/../marketplace" || fail "marketplace yaml"
shellcheck "$here/../marketplace/check-image.sh" || fail "shellcheck check-image.sh"
echo "ok marketplace"
# Q4b.4a: пароль генерируется на ВМ; файл 0600; SSM по подписи sigv4 через ключи роли; мягкий отказ; пароль не в выводе
gen_body=$(sed -n '/^PASSWORD_FILE=/,/^# ---------- 4\. \.env/p' "$inst" | sed '$d')
[ -n "$gen_body" ] || fail "не нашёл блок пароля в install-onprem.sh"
stub=$tmp/stub; mkdir -p "$stub"
cat > "$stub/curl" <<'STUB'
#!/usr/bin/env bash
# заглушка IMDSv2 и SSM: пишет вызовы в $STUB_LOG; STUB_MODE: ok | noimds | ssm403
echo "curl $*" >> "$STUB_LOG"
url=${*: -1}
for a in "$@"; do case $a in http*) url=$a ;; esac; done
[ "${STUB_MODE:-ok}" = noimds ] && exit 7
case $url in
  */latest/api/token) echo TOKEN123 ;;
  */security-credentials/) echo test-role ;;
  */security-credentials/test-role) printf '{\n  "AccessKeyId" : "AKIATEST",\n  "SecretAccessKey" : "SECRETKEY",\n  "Token" : "SESSTOKEN"\n}\n' ;;
  */placement/region) echo eu-west-1 ;;
  https://ssm.*)
    # тело берём из файла --data-binary @file и сохраняем для проверки
    for a in "$@"; do case $a in @*) cp "${a#@}" "$STUB_BODY" ;; esac; done
    cfg=""; prev=""; for a in "$@"; do [ "$prev" = --config ] && cfg=$a; prev=$a; done
    cp "$cfg" "$STUB_CONF"
    out=""; prev=""; for a in "$@"; do [ "$prev" = -o ] && out=$a; prev=$a; done
    if [ "${STUB_MODE:-ok}" = ssm403 ]; then echo '{"__type":"AccessDeniedException"}' > "$out"; printf 403
    else echo '{"Version":1}' > "$out"; printf 200; fi ;;
  *) exit 22 ;;
esac
STUB
chmod +x "$stub/curl"
run_gen() { # $1 режим заглушки, $2 путь SSM; печатает вывод, пароль — в $tmp/pw/file
  rm -rf "$tmp/pw"; mkdir -p "$tmp/pw"; : > "$tmp/pw/log"
  STUB_MODE=$1 STUB_LOG=$tmp/pw/log STUB_BODY=$tmp/pw/body STUB_CONF=$tmp/pw/conf PATH="$stub:$PATH" \
  ONPREM_PASSWORD_FILE=$tmp/pw/file ONPREM_IMDS=http://imds.test ADMIN_PASSWORD_MODE=generate ADMIN_PASSWORD="" \
  ADMIN_PASSWORD_SSM_PATH=$2 bash -c 'log() { echo "[log] $*"; }; die() { echo "[die] $*"; exit 1; }
    eval "$1"; setup_admin_password; echo "$ADMIN_PASSWORD" > "$2/result"' _ "$gen_body" "$tmp/pw"
}
out=$(run_gen ok /onprem/st1/admin-password) || fail "генерация: сбой"
pw=$(cat "$tmp/pw/result")
[ "${#pw}" = 24 ] && [[ $pw =~ ^[A-Za-z0-9]{24}$ && $pw =~ [a-z] && $pw =~ [A-Z] && $pw =~ [0-9] ]] || fail "пароль не 24 символа [A-Za-z0-9] со всеми классами: ${#pw}"
[ "$(stat -c %a "$tmp/pw/file")" = 600 ] && [ "$(tr -d '\n' < "$tmp/pw/file")" = "$pw" ] || fail "файл пароля не 0600 или не совпал"
grep -q '"Name":"/onprem/st1/admin-password"' "$tmp/pw/body" && grep -q "\"Value\":\"$pw\"" "$tmp/pw/body" && grep -q '"Type":"SecureString"' "$tmp/pw/body" || fail "тело запроса SSM"
grep -q 'aws-sigv4 aws:amz:eu-west-1:ssm' "$tmp/pw/log" && grep -q 'X-Amz-Target: AmazonSSM.PutParameter' "$tmp/pw/log" || fail "подпись/цель запроса SSM"
grep -q 'X-aws-ec2-metadata-token-ttl-seconds' "$tmp/pw/log" || fail "нет IMDSv2 (токен)"
grep -q 'user = "AKIATEST:SECRETKEY"' "$tmp/pw/conf" && grep -q 'x-amz-security-token: SESSTOKEN' "$tmp/pw/conf" || fail "ключи роли не в конфиге curl"
grep -q 'SECRETKEY\|SESSTOKEN' "$tmp/pw/log" && fail "ключи роли в аргументах curl (видны в ps)"
grep -qF "$pw" "$tmp/pw/log" && fail "пароль в аргументах curl"
echo "$out" | grep -qF "$pw" && fail "пароль напечатан в журнал"
echo "$out" | grep -q 'записан в SSM' || fail "нет сообщения об успешной записи"
echo "ok password-generate-ssm"
# повтор запуска: тот же пароль из файла
cp "$tmp/pw/file" "$tmp/pw/file.keep"
out2=$(STUB_MODE=ok STUB_LOG=$tmp/pw/log STUB_BODY=$tmp/pw/body STUB_CONF=$tmp/pw/conf PATH="$stub:$PATH" ONPREM_PASSWORD_FILE=$tmp/pw/file ONPREM_IMDS=http://imds.test \
  ADMIN_PASSWORD_MODE=generate ADMIN_PASSWORD="" ADMIN_PASSWORD_SSM_PATH="" bash -c 'log() { echo "[log] $*"; }; die() { exit 1; }; eval "$1"; setup_admin_password; echo "$ADMIN_PASSWORD"' _ "$gen_body")
echo "$out2" | tail -1 | grep -qx "$pw" || fail "повтор: пароль изменился"
echo "ok password-idempotent"
# нет IMDS / SSM отказал: установка не падает, пароль в файле, в журнале понятная причина
for mode in noimds ssm403; do
  out=$(run_gen $mode /onprem/st1/admin-password) || fail "$mode: установка упала"
  pw=$(cat "$tmp/pw/result"); [ "${#pw}" = 24 ] && [ -s "$tmp/pw/file" ] || fail "$mode: нет пароля"
  echo "$out" | grep -q 'SSM:' || fail "$mode: нет объяснения"
  echo "$out" | grep -qF "$pw" && fail "$mode: пароль в журнале"
done
echo "ok password-soft-failure"
# режим given: пароль из конфига, пустой — ошибка; неизвестный режим — ошибка
out=$(ADMIN_PASSWORD_MODE=given ADMIN_PASSWORD="" bash -c 'log() { :; }; die() { echo "[die] $*"; exit 1; }; eval "$1"; setup_admin_password' _ "$gen_body") && fail "given с пустым паролем принят"
echo "$out" | grep -q die || fail "given: нет ошибки"
ADMIN_PASSWORD_MODE=given ADMIN_PASSWORD="x y" bash -c 'log() { :; }; die() { exit 1; }; eval "$1"; setup_admin_password; [ "$ADMIN_PASSWORD" = "x y" ]' _ "$gen_body" || fail "given: пароль искажён"
echo "ok password-given"
grep -q 'ADMIN_PASSWORD_MODE' "$tmp/install.env" || fail "в install.env нет ADMIN_PASSWORD_MODE"
echo PASS
