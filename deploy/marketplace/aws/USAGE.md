# Wiren Board Cloud on-premise в AWS: инструкция использования

Схема: `architecture.png` (1560×878; исходник `architecture.svg`, сборка `render-architecture.sh`). Значки на схеме свои,
простые; официальные AWS Architecture Icons не использованы (скачать их с этой машины нельзя) — перед публикацией заменить.
Внешние сервисы, к которым ходит продукт: `DEPENDENCIES.md`.

## 1. Запуск

1. В карточке продукта в AWS Marketplace — Subscribe, затем Launch CloudFormation (регион любой из поддерживаемых).
2. Форма стека (группы параметров `AWS::CloudFormation::Interface`):

| Группа | Параметр | Что вписать |
|---|---|---|
| Domain and administrator | `Domain` | домен, например `cloud.example.com` (строчные буквы) |
| | `AdminEmail` | e-mail — это логин первого администратора |
| | `HostedZoneId` | ID зоны Route53 этого домена; пусто = создать новую зону |
| Instance | `ImageId` | подставляет Marketplace |
| | `InstanceType` | по умолчанию `m6i.xlarge` (4 vCPU / 16 ГиБ, проверенный размер) |
| | `DataDiskGb` | том данных, 50–16000 ГиБ, по умолчанию 100 |
| | `KeyName` | пара ключей EC2 для SSH; пусто = входа по SSH нет |
| Network | `SshCidr` | **без значения по умолчанию**; адрес вида `203.0.113.7/32`; префиксы /0–/7 (в т. ч. `0.0.0.0/0`) отклоняются |
| | `ExistingVpcId`, `ExistingSubnetId` | свои VPC и публичная подсеть, только вместе; пусто = создать новые |
| Usage reporting | `UsageReportingConsent` | единственное значение `Accept`, без умолчания: согласие на отправку обезличенных метрик |

3. Отметить «I acknowledge that AWS CloudFormation might create IAM resources» (стек создаёт роль ВМ) и создать стек.
   Согласие на метрики обязательно: продукт отправляет их всегда и без них не даёт добавить контроллер (состав — `DEPENDENCIES.md` §4).

## 2. Делегирование домена

Если зона создана стеком (`HostedZoneId` пуст), в Outputs появятся `NameServers`. Эти четыре сервера впишите у регистратора домена как NS.
Установка не падает без делегирования, а ждёт: проверка раз в 10 минут, не больше 3 суток (`DNS_WAIT_HOURS`); потом состояние `failed`.

Состояние установки — Outputs `Status` (страница параметра SSM) или `StatusCommand`:

| Значение | Смысл |
|---|---|
| `waiting-dns-delegation` | ждёт, пока домен начнёт отвечать с серверов зоны; ничего делать, кроме делегирования, не нужно |
| `installing` | сертификат получен, поднимаются контейнеры (≈17 мин на замере во вложенной ВМ) |
| `running` | готово: открывайте `Url` |
| `failed` | не дождалась делегирования или установка упала; журнал `/var/log/onprem-install.log` по SSH |

Если зона уже ваша и домен в ней делегирован — ожидания нет, до `running` ≈20 мин.

## 3. Пароль администратора

Пароль в форму не вводится (правило площадки). Установка генерирует случайный на каждую ВМ (24 символа) и кладёт в SSM Parameter Store
как SecureString `/onprem/<имя стека>/admin-password`. Прочитать: Output `AdminPasswordCommand`
(`aws ssm get-parameter --with-decryption …`) или страница из `AdminPasswordParameter`. Параметр появляется после старта установки.
Резерв: файл `/root/onprem-admin-password` (0600, root) на ВМ, если SSM недоступен. В журналах пароля нет (проверено).
Смену пароля после входа делает сам клиент (`PUT /api/v1/auth/password/change/`, замер — `notes/q4b-password-product.md`);
принудительной смены при первом входе в продукте нет — доработка продукта, решение человека.

## 4. Доступ к машине

- SSH: только с `SshCidr`, нужен `KeyName`; вход по паролю в образе выключен.
- **Session Manager из коробки не работает**: роль ВМ даёт только Route53 (своя зона) и `ssm:PutParameter` под `/onprem/<стек>/*`;
  политики `AmazonSSMManagedInstanceCore` нет и добавлена не будет без решения человека (шире права → сложнее проверка площадки).
  Клиент может прикрепить её к роли сам.

## 5. Права IAM

Для запуска стека (пользователь или роль клиента), ориентир: `cloudformation:*` на свой стек, `ec2:*` на VPC/подсеть/группу/EIP/том/ВМ,
`route53:CreateHostedZone`, `ChangeResourceRecordSets`, `GetChange`, `ListHostedZonesByName`, `iam:CreateRole`, `PutRolePolicy`, `CreateInstanceProfile`,
`AddRoleToInstanceProfile`, `PassRole` (и парные удаления), `ssm:GetParameter` для чтения пароля и состояния, `kms:Decrypt` на ключ SSM. Точный минимум
мерить по CloudTrail на реальном аккаунте — здесь не проверено.

Роль ВМ (создаёт стек, ключей доступа нигде нет):

| Политика | Права |
|---|---|
| `route53-certificate-dns01` | `ListHostedZonesByName`, `GetChange` на `*`; `ChangeResourceRecordSets`, `ListResourceRecordSets` только на свою зону |
| `own-ssm-parameters` | `ssm:PutParameter` только под `/onprem/<стек>/*` |

## 6. Удаление

Удаление стека убирает ВМ, EIP, сеть и (если создана стеком) зону. Том данных получает `DeletionPolicy: Snapshot` — остаётся снимок, платный; удалять вручную.
Параметры SSM (`admin-password`, `status`) создаёт ВМ, а не стек, поэтому после удаления они остаются — удалить вручную.

## 7. Для публикатора: сборка образа

`deploy/packer/onprem.pkr.hcl`, источник `amazon-ebs.onprem` (us-east-1, без шифрования снимка и файловых систем, IMDSv2). Если в аккаунте сборки включено
«EBS encryption by default», оно перебивает `encrypt_boot=false` — выключить в этом аккаунте и регионе перед сборкой, иначе AMI получится
зашифрованным и площадка его не примет. Проверка образа — `deploy/marketplace/check-image.sh`.

## 8. Проверки без аккаунта

`bash deploy/tests/run_all.sh` — cfn-lint, cfn-guard (правила площадки), moto, UserData против Terraform, cloud-init; установка проверена во вложенной ВМ
(`checks/q4b_vm.sh`). Не проверено без аккаунта: TaskCat по регионам, сканирование AMI, публикация.
