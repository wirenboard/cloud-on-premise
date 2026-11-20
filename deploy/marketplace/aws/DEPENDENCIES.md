# Внешние зависимости On-Premise в AWS (раскрытие для листинга)

Выписка AWS Marketplace (20.11.2026): внешние зависимости при развёртывании (скачивания) и постоянные внешние сервисы
(API продавца и третьих сторон) должны быть раскрыты в описании/инструкции, не требовать доплаты, а продавец отвечает за
их доступность; данные клиента нельзя собирать и вывозить без согласия.

Ссылки — на ветку `rnd/cloud-deploy-aws` этого репозитория и на `cloud-backend` `main` 425bd0c0 (из него собираются образы
`wbc-backend`/`wbc-worker`/`wbc-scheduler` выпуска — вывод по `.github/workflows/build_onpremise_*.yml`).

## 1. При сборке AMI (у продавца, клиент не затрагивается)
| Куда | Зачем | Где в коде |
|---|---|---|
| Canonical AMI `099720109477` `ubuntu-noble-24.04-amd64` | исходный образ | `deploy/packer/onprem.pkr.hcl:172-178` |
| зеркало Ubuntu (`*.ec2.archive.ubuntu.com`) | `apt-get full-upgrade` | `deploy/packer/onprem.pkr.hcl:199-200` |
| `download.docker.com` | Docker Engine и compose | `deploy/cloud-init/install-onprem.sh:72-81` (`bake` → `install_docker`) |
| `github.com/go-acme/lego` (релизы) | клиент ACME | `install-onprem.sh:332-336` |
| `github.com/wirenboard/cloud-on-premise` | код выпуска | `install-onprem.sh:428` |
| `ghcr.io/wirenboard/on-premise/*`, Docker Hub (`postgres`, `timescale/timescaledb-ha`, `redis`, `telegraf`, `traefik`, `grafana/grafana`) | образы контейнеров, запекаются в AMI | `install-onprem.sh:432`, `docker-compose.yml:86-545` |

## 2. При первом запуске ВМ (у клиента)
| Куда | Зачем | Обязательно? | Где в коде |
|---|---|---|---|
| IMDSv2 `169.254.169.254` | ключи роли ВМ, регион | да (внутри AWS) | `install-onprem.sh:126` |
| AWS SSM `ssm.<регион>.amazonaws.com` | пароль администратора и состояние установки в Parameter Store | нет: без доступа пароль остаётся в `/root/onprem-admin-password` | `install-onprem.sh:163` |
| публичный резолвер `1.1.1.1` (Cloudflare), DNS-запрос | проверка делегирования домена | да для `letsencrypt-dns`; меняется `DNS_CHECK_RESOLVER` | `install-onprem.sh:204` |
| Let's Encrypt ACME API (`acme-v02.api.letsencrypt.org`, по умолчанию lego) | сертификат TLS | да для `letsencrypt-dns`; свой ACME — `ACME_SERVER_URL` | `install-onprem.sh:318-319` |
| AWS Route53 API | запись DNS-01 для сертификата (роль ВМ — только своя зона) | да для `letsencrypt-dns` | `deploy/cloudformation/onprem.template.yaml:164-174` |
| `github.com/wirenboard/cloud-on-premise` | **не нужен**, если версия запечена в AMI (исправлено в 812: раньше `git fetch --tags` шёл всегда и без GitHub установка падала) | только для версии, которой нет в образе | `install-onprem.sh:112-115`, тест `ok release-offline` |
| зеркало Ubuntu | `bind9-dnsutils`, если нет `dig` (в образе есть — вывод) | нет (`|| true`) | `install-onprem.sh:214` |

## 3. Во время работы
| Куда | Зачем | Можно выключить? | Где в коде |
|---|---|---|---|
| **`on-premise-metrics.wirenboard.cloud`** (Wiren Board) | метрики использования, каждые 5 мин | **нет** (см. §4) | `cloud-backend: src/app/conf/on_premise.py:16-19`, `src/app/celery.py:152-154` |
| Let's Encrypt + Route53 | продление сертификата (таймер) | только сменой режима TLS | `install-onprem.sh:362` |
| SMTP клиента | письма-приглашения | да, `EMAIL_ENABLED=False` | `doc/SECURITY_NETWORK.md:149` |
| `download.db-ip.com` | база геолокации сессий | да, выключено по умолчанию (`#GEOIP_ENABLED`) | `scripts/fetch-geoip.sh:29`, `.env.example:82` |
| `ghcr.io`, Docker Hub, GitHub | только при обновлении выпуска (`make update`) | да (не обновлять) | `Makefile:456` |
| зеркало Ubuntu, `motd.ubuntu.com`, Ubuntu Pro apt news | автообновления безопасности ОС и новости Canonical — поведение базового образа Ubuntu, нами не менялось | да (`unattended-upgrades`, `/etc/default/motd-news`) — не выключено (вывод: стандарт образов Canonical в AWS) | — |
| ссылки `wirenboard.com` в подвале и справке | только ссылки в браузере пользователя | `FOOTER_SITE_URL`, `SERVICE_DOCS_URL` | `docker-compose.yml:309-315` |
| Traefik Labs (проверка версии **со сбором данных об использовании**) | **выключено в 812** | — | `traefik/traefik.toml:1-5`; замер: до правки журнал «Version check is enabled… It also collects usage data», после — нет |
| Timescale (телеметрия расширения TimescaleDB, `telemetry_level=basic` по умолчанию) | **выключено в 812** | — | `timescale/10-apply-init.sh` (`ALTER SYSTEM … 'off'`); замер: было `basic`, стало `off`, держится после перезапуска и повторного init |
| Grafana Labs (аналитика, обновления, gravatar) | выключено ранее | — | `grafana/clients-grafana.ini:22-41` |

Регрессия по выключателям сторонней телеметрии — `tests/test-no-phone-home.sh` (в `make test`).

## 4. Метрики Wiren Board — ответ для решения человека
- **Отправляются по умолчанию и выключить нельзя.** Публичные образы собираются с `LOCAL_METRICS_MODE=False`
  (`cloud-backend: .github/workflows/build_onpremise_manual.yml:44`, `Dockerfile:20,29`); адрес зашит в код, не из `.env`
  (`src/app/conf/on_premise.py:16`); задача `send_metrics` каждые 5 мин (`src/app/celery.py:152-154`).
- **Без отправки нельзя добавлять контроллеры**: `validate_controller_adding` → «Metrics are not being sent»
  (`src/on_premise/services/controller_validator.py:66-82`, проверка `is_metrics_sending` `:85`), вызывается при активации
  (`src/controllers/services/controller_activator.py:104`).
- **Состав** (`src/on_premise/services/metrics/metrics.py:21-83`, `collector.py:29-51`): UUID инсталляции, время, лимит
  лицензии, число контроллеров/организаций/пользователей/групп, число SSH/HTTP-туннелей и гистограммы времени открытия и
  жизни туннелей. Имён, адресов, e-mail, данных контроллеров нет (по коду). Состав виден в админке «On-Premise → Metrics»
  (`doc/SECURITY_NETWORK.md:170-172`).
- **Согласия в продукте нет** (в `cloud-backend/src` слова consent нет). Это сведения об использовании, вывозимые без
  согласия, — под правило площадки попадает (вывод: агрегаты, но о данных клиента).
- **Сделано (813, вариант а в шаблоне):** параметр `UsageReportingConsent` (одно значение `Accept`, без умолчания) с
  раскрытием состава в описании; стек без выбора не создаётся; согласие записано тегом ВМ `onprem:usage-reporting-consent`.
  Проверки: правило `usage_consent_required` в `cloudformation/guard/marketplace.guard` (порча: умолчание, второе значение,
  нет параметра → FAIL, `tests/test_guard.sh`), тег — `tests/test_moto.sh`. EULA и выбор (б)/(в) — по-прежнему за человеком.
- Варианты (решает человек): (а) раскрыть в описании и EULA **и** взять явное согласие в форме CloudFormation — параметр
  `UsageReportingConsent` с единственным допустимым значением (стек без согласия не создаётся); (б) для AWS собирать
  образы backend с `LOCAL_METRICS_MODE=True` — метрики только локально, лимит контроллеров тогда должен считаться иначе
  (платная версия через площадку — учёт ведёт AWS); (в) переключатель в продукте. Попутно: ключ подписи метрик
  `VERIFICATION_KEY` зашит в образ backend (`src/app/conf/on_premise.py:15`) — не учётные данные клиента, но «зашитый
  секрет» по формулировке выписки; сканер AMI его, вероятно, не увидит (код в образе контейнера обфусцирован — вывод).
