# Требования маркетплейсов: где выполнены и что не проверено

Источники. **Yandex Cloud** — документация `github.com/yandex-cloud/docs` (ru/marketplace: `operations/create-product.md`,
`operations/create-new-version.md`, `concepts/compute-product.md`, `_includes/compute/image-create-requirements*.md`,
`_includes/marketplace/product-version-compute.md`, `product-info.md`, `links.md`, `terms.md`) и скрипт
`yandex-cloud/marketplace/products-prepare/linux/yc-image-cleanup.sh` (прочитано 2026-11-20). **AWS** — выписка из
документации AWS Marketplace от 20.11.2026 (`cloudformation.html`, `product-and-ami-policies.html`; сайт AWS с машины разработки
недоступен, выписку сделал человек, цитаты близко к тексту). Внешние зависимости — `aws/DEPENDENCIES.md`.

## Yandex Cloud Marketplace (продукт для Compute, образ Linux)
| Требование | Где выполнено | Проверено / не проверено |
|---|---|---|
| Образ на Linux, virtio-драйверы (`virtio-net/blk/pci`) | Ubuntu 24.04 (ядро с virtio) | `check-image.sh`: virtio загружены — PASS в ВМ из образа |
| Серийная консоль `ttyS0` | базовый cloud image Ubuntu | PASS (`/proc/cmdline`) |
| DHCP, cloud-init с сервисом метаданных Yandex | cloud-init Ubuntu; источник данных определяется сам | не проверено на Yandex (нужен аккаунт); в qemu — NoCloud |
| SSH стартует сам, порт 22 открыт, **вход по паролю запрещён** | `cleanup.sh` убирает `50-cloud-init.conf` | **дефект найден и исправлен (итер. 780):** образ после Packer имел `PasswordAuthentication yes`; после правки в ВМ `sshd -T` → no, `yc-image-cleanup.sh -t` → все PASS (правка проверена правкой на живой ВМ, не пересборкой образа — 21 мин) |
| В образе нет готовых ключей хоста ssh, паролей | `cleanup.sh`: `ssh_host_*`, `authorized_keys`, `cloud-init clean`; пароль админа задаётся при первом запуске из user-data | `yc-image-cleanup.sh -t`: ключи/пары в `.ssh` — PASS; в запечённом выпуске нет `.env` — PASS |
| Очищены `/tmp`, `/var/tmp`, `/var/log`, кэши менеджера пакетов, `.bash_history`, аренды DHCP, `/etc/machine-id` | `cleanup.sh` (часть — `cloud-init clean --logs --machine-id`, `apt-get clean`, история и аренды — добавлено в 780) | `/tmp`, `/var/tmp`, `/var/log` целиком — **не проверено** (чистятся только журналы cloud-init и journald); `yc-image-cleanup.sh -c` на образе не запускался |
| Нет лишних системных пользователей, нет лишних прав в sudoers | пользователей добавляет только Packer (удаляется `shutdown_command`) | `check-image.sh` (sudoers) PASS; список пользователей — `yc-image-cleanup.sh -t` PASS |
| В `fstab` нет swap; диск по UUID, не шифрован | `cleanup.sh` (`sed` по swap); диск данных монтируется по UUID скриптом установки | PASS в ВМ |
| Сервисы переживают перезагрузку | `onprem.service` + `Restart=on-failure` | проверено перезагрузкой в Q4.8 (`ONPREM_CLOUD.md` §8) |
| Загрузочный диск: MBR (Gen 1.x) или GPT (Gen 2) | базовый образ Ubuntu — GPT+BIOS/EFI гибрид; поколение не выбиралось | **не проверено** (платформа Yandex) |
| Продукт: постоянное имя, тип, имя ru/en, доступ | `yandex/product.yaml` → `product` | заполнено; подача — вручную, не проверено |
| Версия: логотип SVG, категории, тариф, образ, описание/инструкция/поддержка/сценарии (ru+en), ссылки, условия, ПО, ресурсы ВМ | `yandex/product.yaml` → `version` | текстами заполнено; **TODO**: логотип, точные категории, тариф, контакт поддержки, опубликованный EULA, ссылки (в репозитории их нет) |
| Лицензионные условия, ПО третьих сторон | `LICENSE` (EULA вендора), список в `third_party_terms` | лицензии версий Postgres/Redis/Traefik/Telegraf не сверены |
| Модерация (технические специалисты и редакторы) | — | вне нашего контроля |

## AWS Marketplace (AMI + CloudFormation) — по выписке 20.11.2026
Проверки: `deploy/tests/run_all.sh` (cloud_init, cfn, guard, moto, tofu test), `check-image.sh` в ВМ из образа,
опыт во вложенной ВМ с UserData из собранного `onprem.yaml` (`/work/checks/q4b_vm.sh`, итерации 808–810).
| Требование | Где выполнено | Проверено / не проверено |
|---|---|---|
| До 3 шаблонов, без вложенных — не нужны `MPS3*` | один шаблон `cloudformation/onprem.yaml` | — |
| UserData с комментариями; один источник с Terraform | `onprem.template.yaml` + `build.sh` рендерит тот же `user-data.yaml.tpl` | `test_cfn`: `built-is-current`, побайтная сверка с рендером Terraform |
| ImageId — параметр `AWS::EC2::Image::Id`, без таблиц AMI | параметр `ImageId` | guard `imageid_is_parameter` (+ нет `Mappings`) |
| Только AMI продукта | одна ВМ из `ImageId` | guard |
| Не зависеть от зоны доступности | подсеть в `!Select [0, !GetAZs ""]`, том — в зоне ВМ | cfn-lint; moto `CREATE_COMPLETE` |
| Параметры без учётных данных клиента; пароли NoEcho+regex | паролей в форме нет (генерируются на ВМ) | guard `no_secret_or_cidr_defaults` |
| Нет значения по умолчанию у CIDR доступа извне; 22 не на `0.0.0.0/0` | `SshCidr` без Default, шаблон запрещает /0–/7 | guard `ssh_not_world`, `sshcidr_has_pattern` |
| Своя VPC, а не VPC по умолчанию (рекомендация) | своя VPC или существующая по параметру | moto |
| Нет долгоживущих ключей; роль ВМ с минимумом прав | роль: Route53 только на свою зону, `ssm:PutParameter` только на `/onprem/<стек>/*` | guard `no_access_keys`; права — чтение шаблона |
| `AWS::CloudFormation::Interface` | есть | cfn-lint |
| Группа автомасштабирования (рекомендация) | **не используется**: одна ВМ с EIP и отдельным томом данных | решение — `QUESTIONS.md` (802) |
| Запуск в каждом включённом регионе (TaskCat) | — | **не проверено**: нужен аккаунт |
| Нет входа по паролю к службам ОС; исключение — веб-приложение: случайный пароль на ВМ, сменить после первого входа | SSH только по ключу; пароль админа веб-приложения генерируется на ВМ (`ADMIN_PASSWORD_MODE=generate`), в SSM клиента | ВМ: пароль 0600, нет в журналах, вход 200; смена → переживает перезапуск и reboot. **Принудительной смены при первом входе в продукте нет** — `/work/notes/q4b-password-product.md` |
| Нет зашитых секретов, хешей, закрытых ключей, `authorized_keys`; `PasswordAuthentication no`, root без пароля | `packer/cleanup.sh` | `check-image.sh` — PASS на образе qemu-811, порча 7 видов → FAIL |
| Не запрашивать ключи AWS; инструкция о минимальных ролях | роль ВМ из шаблона | инструкция — шаг Q4b.10 |
| Продавец без доступа к ВМ клиента | ключей продавца в образе нет | `check-image.sh` (authorized_keys) |
| sshd доступен для сканирования AWS (10.0/16, 10.2/16, 10.17/16) | sshd на 22 на всех адресах; группа безопасности при сканировании — у AWS | `check-image.sh` |
| sudo для пользователя | пользователь `ubuntu` из cloud-init | `check-image.sh` |
| Без критичных уязвимостей, поддерживаемая ОС, образ ≤ 2 лет | Ubuntu 24.04 LTS + `full-upgrade` при сборке | `check-image.sh`: 0 ожидающих обновлений безопасности (было 30 в старом образе); сканер AWS — **не проверено** |
| Исходный AMI в us-east-1, HVM, x86-64, EBS, **снимок без шифрования**, нет шифрованных ФС | `packer/onprem.pkr.hcl` amazon-ebs: `encrypt_boot=false`, `encrypted=false` | `packer validate`, тест `aws-image`; `check-image.sh` (нет LUKS). Шифрование EBS по умолчанию в аккаунте сборки его перебивает — выключить там. Сборка amazon-ebs — **не проверено** |
| Данные клиента не вывозить без согласия | сторонняя телеметрия выключена (Traefik, TimescaleDB — 812; Grafana — ранее) | `tests/test-no-phone-home.sh`; метрики Wiren Board не выключаются — согласие обязательным параметром `UsageReportingConsent` (guard `usage_consent_required`, 813); EULA и выключаемость — **решение человека**, `aws/DEPENDENCIES.md` §4 |
| Внешние зависимости раскрыты, без доплаты | `aws/DEPENDENCIES.md`, `aws/product.yaml` → `external_dependencies` | установка из запечённого выпуска больше не ходит в GitHub (тест `release-offline`) |
| «Launch from Website» только для AMI без данных при запуске | не включаем: нужен UserData | `aws/product.yaml` → `delivery_options` |
| Не только BYOL; без ограничений по времени/пользователям | — | **решение человека** (модель оплаты); лимит 100 контроллеров в бесплатной версии продукта — тоже к нему |
| Схема архитектуры 1560×878 | — | шаг Q4b.10 |
| Нет текста, уводящего в другие облака/продажи вне площадки | — | проверить в описании и подвале (`FOOTER_SITE_URL`) при подаче |

## Как проверить образ
`sudo bash deploy/marketplace/check-image.sh /path/to/yc-image-cleanup.sh` — внутри ВМ, запущенной из собранного образа.
Итог в ВМ из образа Q4.9 (после правки sshd): 13 проверок PASS + `yc-image-cleanup.sh -t` PASS.
