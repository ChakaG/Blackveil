<div align="center">

# 🛡️ Blackveil

### UFW Blacklist Manager

**Периметр под контролем. Сканеры — мимо.**

Лёгкий менеджер блэклистов для Ubuntu 24.04+, который превращает «голый» UFW
в активную систему защиты от массовых сканеров, парсеров и ботов.

[![Ubuntu](https://img.shields.io/badge/Ubuntu-24.04%20%7C%2022.04-E95420?logo=ubuntu&logoColor=white)](https://ubuntu.com)
[![Bash](https://img.shields.io/badge/Bash-5.x-4EAA25?logo=gnu-bash&logoColor=white)](https://www.gnu.org/software/bash/)
[![UFW](https://img.shields.io/badge/UFW-compatible-brightgreen)]()
[![ipset](https://img.shields.io/badge/ipset-hash%3Anet-blue)]()
[![License](https://img.shields.io/badge/License-MIT-yellow.svg)](./LICENSE)

[Возможности](#-возможности) · [Установка](#-установка) · [Сравнение](#-сравнение-с-аналогами) · [FAQ](#-faq)

</div>

---

## 📖 О проекте

**Blackveil** — менеджер блэклистов для Ubuntu 24.04+, который автоматически
подтягивает обновляемые списки IP-адресов сканеров и ботов, загружает их в
`ipset` и блокирует на уровне `iptables-legacy` через UFW — **без правки
`before.rules`**, без конфликтов с fail2ban и Docker, с самовосстановлением
через `systemd`-watchdog.

Вместо пассивного лога «UFW заблокировал N обращений» вы получаете
**проактивную фильтрацию**: адреса известных сканеров дропаются на входе, ещё
до того, как они достучатся до SSH, веб-сервера или панели управления.
```text
   Internet
       │
       ▼
┌──────────────┐
│ INPUT chain  │
└──────┬───────┘
       │
       ▼
┌───────────────────────┐       ┌──────────────────────────────────┐
│ BLACKLIST_MANAGER     │ ───▶ │ bl_allow_* │ RETURN (whitelist)  │
│ (our chain)           │ ───▶ │ bl_manual_* │ DROP               │
│                       │ ───▶ │ bl_scanners_*│ DROP              │
└───────────────────────┘       └──────────────────────────────────┘
       │
       ▼
┌──────────────┐
│ UFW rules    │
└──────────────┘
```

## ✨ Возможности

| | Возможность |
|---|---|
| 📥 | **Синхронизация блэклистов** — `IPv4` + `IPv6` из [`C24Be/AS_Network_List`](https://github.com/C24Be/AS_Network_List) каждые 6 часов по `cron` |
| 🧠 | **`ipset` (`hash:net`)** — поиск по адресу за O(1) вместо перебора правил `iptables` |
| 🔥 | **Собственная цепочка `BLACKLIST_MANAGER`** в `iptables-legacy` и `ip6tables-legacy`, подключённая к `INPUT` перед UFW |
| ⚪ | **Whitelist** — адреса, которые гарантированно проходят, даже если попали в чужой блэклист (мониторинг, VPN, офисный IP) |
| ✍️ | **Ручное управление** — добавление/удаление IP и CIDR в чёрный или белый список из интерактивного меню |
| 🔍 | **Проверка IP** — в каком наборе адрес и почему блокируется |
| 📊 | **Статистика** — счётчики пакетов/байт по каждому правилу, топ-10 источников из `ufw.log` |
| 🩺 | **Самовосстановление** — `systemd`-таймер раз в 5 минут проверяет целостность цепочки, наборов и непустоту блэклиста |
| 🧙 | **Мастер настройки UFW** — находит порт SSH (включая `sshd_config.d/*` в 24.04), перечисляет слушающие порты, генерирует безопасный набор правил |

---

## 🔍 Сравнение с аналогами

| | Blackveil | fail2ban | CrowdSec | ufw + ручные правила |
|---|:---:|:---:|:---:|:---:|
| Реакция на **известных** сканеров | ✅ мгновенно | ❌ после N попыток | ⚠️ зависит от сценариев | ❌ вручную |
| Правка `before.rules` UFW | **не нужна** | нужна | нужна | нужна |
| Совместимость с fail2ban / Docker / K8s | ✅ | — | ✅ | ⚠️ конфликтует |
| Потребление RAM | ~10–20 МБ | ~50 МБ | ~100 МБ | 0 |
| Автовосстановление правил | ✅ systemd-watchdog | ⚠️ частично | ✅ | ❌ |
| IPv6 из коробки | ✅ | ⚠️ через `[DEFAULT]` | ✅ | ⚠️ |
| Интерактивное меню | ✅ | ❌ | ❌ (web UI) | ❌ |

---

## 🎯 Для кого

- 👨‍💻 **Сисадмины** небольших VPS и bare-metal серверов, уставшие от шума
  SSH-сканеров в логах.
- ⚙️ **DevOps-инженеры**, которым нужна простая защита периметра без
  полноценного SIEM.
- 🏢 **Хостеры и владельцы панельных серверов** (ISPManager, HestiaCP,
  FastPanel), где важно не задеть чужие правила.
- 🧰 **Те, кто уже использует UFW** и не хочет менять привычный стек ради
  блэклиста.

---

## 🧱 Технический стек

| Компонент | Значение |
|---|---|
| **OS** | Ubuntu 24.04 LTS (проверено), 22.04 (совместимо) |
| **Firewall** | UFW + `iptables-legacy` + `ipset` (`hash:net`) |
| **Планировщик** | `systemd` (service + timer) + `cron` (каждые 6 часов) |
| **Сеть** | `curl` с ретраями, атомарная загрузка через `mktemp` + `ipset restore` |
| **Зависимости** | нет (только `bash`, `ipset`, `curl`) |
| **Размер** | ~20 КБ shell |

---

## 💡 Ключевые принципы

1. **Никакой магии в `before.rules`.**
   Своя цепочка подключается к `INPUT` через `iptables -I` — UFW её просто
   пропускает.
2. **Идемпотентность.**
   Повторный запуск безопасен: `ipset flush` + `restore -!`,
   `iptables -C … || -I`.
3. **Watchdog важнее красоты.**
   Цепочка повреждена? Пустой набор? Таймер вернёт всё в рабочее состояние
   за ≤ 5 минут.
4. **Whitelist всегда возвращает трафик.**
   Ваш мониторинг и VPN не окажутся в бане из-за чужой ошибки в публичном
   списке.

---

## 🚀 Установка

### Требования

- Ubuntu 24.04 LTS (или 22.04)
- Активный UFW (`sudo ufw enable`)
- Root-доступ

### Быстрый старт

```bash
git clone https://github.com/<your-username>/blackveil.git
cd blackveil
sudo bash manager.sh --setup
```

Или интерактивно (меню со статусом системы и всеми действиями):
```bash
sudo bash manager.sh
```

CLI-опции
```bash
sudo bash manager.sh --setup       # полная установка (списки + ipset + правила + systemd)
sudo bash manager.sh --update      # обновить списки и пересобрать правила
sudo bash manager.sh --stats       # показать статистику блокировок
sudo bash manager.sh --wizard      # мастер настройки UFW
sudo bash manager.sh --restore     # восстановить правила (используется systemd при boot)
sudo bash manager.sh --watchdog    # проверить и восстановить правила (вызывается таймером)
sudo bash manager.sh --uninstall   # полное удаление
sudo bash manager.sh --help
```

## 🗑️ Удаление

```bash
sudo bash manager.sh --uninstall
```
Удаляет: правила iptables/ip6tables, ipset-наборы, systemd-юниты,
cron-задание и каталог /opt/blacklist-manager.

## 🩺 Что происходит после установки

```text
┌──────────────────────────────────────────────────────────┐
│  cron: 0 */6 * * *    →  manager.sh --update             │
│  systemd service      →  manager.sh --restore (at boot)  │
│  systemd timer        →  manager.sh --watchdog (5 min)   │
└──────────────────────────────────────────────────────────┘
```
При загрузке systemd восстанавливает ipset-наборы и правила из
локальных файлов (не требует сети).

Каждые 6 часов cron тянет свежие списки и пересобирает правила.

Каждые 5 минут watchdog проверяет целостность и, если надо,
восстанавливает всё автоматически.

## ❓ FAQ

<details>
<summary><b>Почему iptables-legacy, а не nftables?</b></summary>

<br>

`ipset` (в отличие от `nft set`) не работает с nftables-бэкендом. Скрипт
автоматически переключает alternatives на `iptables-legacy` / `ip6tables-legacy`
и перезагружает UFW, чтобы правила остались в одном стеке.

</details>

<details>
<summary><b>Не сломает ли это Docker / Kubernetes?</b></summary>

<br>

Нет. Скрипт **не трогает** `nft flush ruleset` и не вмешивается в чужие
цепочки. Если при установке обнаружены `DOCKER-*` или `KUBE-*`, будет
выведено предупреждение — проверьте итоговые правила вручную.

</details>

<details>
<summary><b>Совместим ли с fail2ban?</b></summary>

<br>

Да. `fail2ban` работает через собственные цепочки (`f2b-*`) в `before.rules`,
Blackveil — через отдельную `BLACKLIST_MANAGER` в `iptables-legacy`.
Конфликтов нет.

</details>

<details>
<summary><b>Что будет, если я заблокирую сам себя?</b></summary>

<br>

Добавьте свой IP в whitelist **заранее**:

```bash
sudo bash manager.sh    # пункт 7 — добавить в WHITELIST
```

Whitelist обрабатывается первым (`RETURN`), поэтому трафик пройдёт, даже
если адрес есть в блэклисте.

</details>

<details>
<summary><b>Как обновить списки вручную?</b></summary>

<br>

```bash
sudo bash manager.sh --update
```

</details>

---

## 🤝 Contributing

PR и issues приветствуются.

```bash
git clone https://github.com/ChakaG/blackveil.git
cd blackveil
# правки, тесты на чистой VM
```

Если нашли баг — откройте issue с:

- версией Ubuntu (`lsb_release -a`);
- выводом `sudo bash manager.sh --stats`;
- последними 40 строками `/opt/blacklist-manager/manager.log`.

---

## 📄 Лицензия

MIT — см. файл [LICENSE](./LICENSE).

---

<div align="center">

**Blackveil** — невидимая стена для сканеров.

Сделано с ❤️ для тех, кто устал от шума в логах.

</div>
