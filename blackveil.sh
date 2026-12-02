#!/bin/bash
#==============================================================================
# Blacklist Manager v3.5 — Ubuntu 24.04+
# systemd + iptables-legacy + ipset, БЕЗ патча before.rules
#==============================================================================
set -uo pipefail

DIR="/opt/blacklist-manager"
URL="https://raw.githubusercontent.com/C24Be/AS_Network_List/main/blacklists"
LOCK="/var/lock/blacklist-manager.lock"
RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[1;33m'; BLU='\033[0;34m'; NC='\033[0m'

# Лог: в файл пишем без ANSI, на терминал — с цветом
log() {
    local msg="$1" plain
    plain=$(printf '%b' "$msg" | sed 's/\x1b\[[0-9;]*m//g')
    echo "[$(date '+%F %T')] $plain" >> "$DIR/manager.log" 2>/dev/null || true
    echo -e "$msg"
}
err()  { log "${RED}[-] ОШИБКА: $1${NC}"; exit 1; }
ok()   { log "${GRN}[+] $1${NC}"; }
warn() { log "${YLW}[!] $1${NC}"; }
pause(){ echo ""; read -rp "Нажмите Enter..." _; }

check_root() { [[ $EUID -eq 0 ]] || err "Запустите от root (sudo $0)"; }
take_lock()  { exec 9>"$LOCK"; flock -n 9 || { echo "Другой процесс уже работает. Выход."; exit 0; }; }

init_dirs() {
    mkdir -p "$DIR"/{lists,custom,stats} || err "Не удалось создать $DIR"
    chmod 750 "$DIR"
    touch "$DIR"/custom/ipv{4,6}_{manual,allow}.txt \
          "$DIR/manager.log" "$DIR/stats/expected_count"
}

ensure_backend() {
    if update-alternatives --query iptables 2>/dev/null | grep -q "Value:.*iptables-nft"; then
        warn "Обнаружен iptables-nft — переключаю на legacy (нужен для ipset)"
        update-alternatives --set iptables  /usr/sbin/iptables-legacy  || err "Не удалось переключить iptables"
        update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy || err "Не удалось переключить ip6tables"
        # ВАЖНО: заставляем UFW перезалить свои правила уже в legacy-стек
        ufw reload >/dev/null 2>&1 || true
        ok "Переключено на iptables-legacy"
    fi
    if ! command -v ipset &>/dev/null || ! command -v curl &>/dev/null; then
        warn "Установка зависимостей (ipset, curl)..."
        apt-get update -qq && apt-get install -y -qq ipset curl \
            || err "Не удалось установить зависимости"
    fi
}

#==============================================================================
# Списки и ipset
#==============================================================================
sync_lists() {
    log "${BLU}[+] Скачивание списков...${NC}"
    for v in v4 v6; do
        curl -fsSL --retry 3 --max-time 60 "$URL/blacklist-$v.txt" -o "$DIR/lists/bl-$v.txt.tmp" \
            || { rm -f "$DIR/lists/bl-$v.txt.tmp"; err "Не удалось скачать bl-$v.txt"; }
        sed -i 's/\r$//' "$DIR/lists/bl-$v.txt.tmp"
        mv "$DIR/lists/bl-$v.txt.tmp" "$DIR/lists/bl-$v.txt"
        log "  ↳ bl-$v.txt: $(grep -cE '^[0-9a-fA-F:]' "$DIR/lists/bl-$v.txt") записей"
    done
}

sync_ipsets() {
    log "${BLU}[+] Синхронизация ipset...${NC}"
    local specs=(
        "bl_scanners_v4|inet|65536|500000"  "bl_scanners_v6|inet6|65536|500000"
        "bl_manual_v4|inet|1024|65536"      "bl_manual_v6|inet6|1024|65536"
        "bl_allow_v4|inet|256|16384"        "bl_allow_v6|inet6|256|16384"
    )
    local name fam hs me
    for s in "${specs[@]}"; do
        IFS='|' read -r name fam hs me <<< "$s"
        ipset list "$name" &>/dev/null || \
            ipset create "$name" hash:net family "$fam" hashsize "$hs" maxelem "$me" -exist \
            || err "Не удалось создать $name"
    done

    local tmp; tmp=$(mktemp) || err "mktemp failed"
    for n in 4 6; do
        local kind src set
        for kind in scanners manual allow; do
            set="bl_${kind}_v${n}"
            case $kind in
                scanners) src="$DIR/lists/bl-v$n.txt" ;;
                manual)   src="$DIR/custom/ipv${n}_manual.txt" ;;
                allow)    src="$DIR/custom/ipv${n}_allow.txt" ;;
            esac
            ipset flush "$set"
            [[ -s "$src" ]] && grep -E '^[0-9a-fA-F:]' "$src" \
                | awk -v s="$set" '{print "add " s " " $1}' >> "$tmp"
        done
    done
    if [[ -s "$tmp" ]] && ! ipset restore -! < "$tmp"; then
        rm -f "$tmp"
        err "Ошибка ipset restore"
    fi
    rm -f "$tmp"

    # запоминаем эталонные количества для watchdog
    local c4 c6
    c4=$(ipset list bl_scanners_v4 2>/dev/null | awk '/Number of entries/{print $NF}')
    c6=$(ipset list bl_scanners_v6 2>/dev/null | awk '/Number of entries/{print $NF}')
    printf '%s\n%s\n' "${c4:-0}" "${c6:-0}" > "$DIR/stats/expected_count"

    for n in 4 6; do
        log "  ↳ v$n: сканеры=$(ipset list bl_scanners_v$n 2>/dev/null | awk '/Number of entries/{print $NF}') ручные=$(ipset list bl_manual_v$n 2>/dev/null | awk '/Number of entries/{print $NF}') allow=$(ipset list bl_allow_v$n 2>/dev/null | awk '/Number of entries/{print $NF}')"
    done
}

#==============================================================================
# Правила firewall
#==============================================================================
apply_rules() {
    ufw status 2>/dev/null | grep -q "Status: active" || err "UFW не активен. Включите: sudo ufw enable"

    local n cmd set
    for n in 4 6; do
        [[ $n == 4 ]] && cmd=iptables || cmd=ip6tables
        $cmd -N BLACKLIST_MANAGER 2>/dev/null || $cmd -F BLACKLIST_MANAGER
        # 1. Whitelist — RETURN (обход блокировки)
        for set in bl_allow_v$n bl_manual_v$n bl_scanners_v$n; do
            if [[ $set == bl_allow_v$n ]]; then
                $cmd -A BLACKLIST_MANAGER -m set --match-set "$set" src -j RETURN || err "$cmd: $set RETURN"
            else
                $cmd -A BLACKLIST_MANAGER -m set --match-set "$set" src -j DROP   || err "$cmd: $set DROP"
            fi
        done
        $cmd -C INPUT -j BLACKLIST_MANAGER 2>/dev/null || $cmd -I INPUT 1 -j BLACKLIST_MANAGER
    done
    ok "Правила применены (IPv4 + IPv6)"
}

watchdog_check() {
    local broken=0 n cmd exp4=0 exp6=0 a4 a6
    for n in 4 6; do
        [[ $n == 4 ]] && cmd=iptables || cmd=ip6tables
        $cmd -C INPUT -j BLACKLIST_MANAGER 2>/dev/null || broken=1
        [[ $($cmd -S BLACKLIST_MANAGER 2>/dev/null | grep -c 'match-set') -eq 3 ]] || broken=1
        ipset list "bl_scanners_v$n" &>/dev/null || broken=1
    done

    # проверка, что наборы не пустые (сравнение с эталоном)
    if [[ -f "$DIR/stats/expected_count" ]]; then
        { read -r exp4; read -r exp6; } < "$DIR/stats/expected_count" || true
        exp4=${exp4:-0}; exp6=${exp6:-0}
        a4=$(ipset list bl_scanners_v4 2>/dev/null | awk '/Number of entries/{print $NF}'); a4=${a4:-0}
        a6=$(ipset list bl_scanners_v6 2>/dev/null | awk '/Number of entries/{print $NF}'); a6=${a6:-0}
        (( a4 < exp4 )) && broken=1
        (( a6 < exp6 )) && broken=1
    fi

    if [[ $broken == 1 ]]; then
        warn "[watchdog] Правила/наборы повреждены — восстанавливаю"
        sync_ipsets >/dev/null 2>&1 || true
        apply_rules  || true
        ok "[watchdog] Восстановлено"
    fi
}

#==============================================================================
# Управление IP
#==============================================================================
validate_ip() {
    local ip="$1"
    local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    if [[ "$ip" =~ ^${o}(\.${o}){3}(/(3[0-2]|[12]?[0-9]))?$ ]]; then
        echo 4; return 0
    fi
    if [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ ]]; then
        if [[ "$ip" == */* ]]; then
            local suf="${ip##*/}"
            (( suf <= 128 )) || return 1
        fi
        echo 6; return 0
    fi
    return 1
}

ip_add() {   # $1=manual|allow
    command -v ipset &>/dev/null || { warn "ipset не установлен — выполните полную установку (пункт 1)"; return; }
    local kind="$1" ip n file set
    echo -e "\n${BLU}$([[ $kind == allow ]] && echo 'Добавление в WHITELIST (исключение)' || echo 'Добавление в чёрный список')${NC}"
    read -rp "IP или CIDR: " ip; [[ -z "$ip" ]] && return
    n=$(validate_ip "$ip") || { warn "Неверный формат: $ip"; return; }
    file="$DIR/custom/ipv${n}_${kind}.txt"; set="bl_${kind}_v${n}"
    grep -qxF "$ip" "$file" && { warn "$ip уже в списке"; return; }
    ipset add "$set" "$ip" -exist || { warn "ipset отверг адрес $ip"; return; }
    echo "$ip" >> "$file"; sort -u -o "$file" "$file"
    ok "$ip добавлен в $set"
}

ip_del() {   # $1=manual|allow
    command -v ipset &>/dev/null || { warn "ipset не установлен"; return; }
    local kind="$1" ip n file set
    echo -e "\n${BLU}Удаление из $([[ $kind == allow ]] && echo WHITELIST || echo 'чёрного списка')${NC}"
    for n in 4 6; do
        echo "  IPv$n:"; [[ -s "$DIR/custom/ipv${n}_${kind}.txt" ]] \
            && sed 's/^/    /' "$DIR/custom/ipv${n}_${kind}.txt" || echo "    (пусто)"
    done
    read -rp "IP или CIDR: " ip; [[ -z "$ip" ]] && return
    n=$(validate_ip "$ip") || { warn "Неверный формат"; return; }
    file="$DIR/custom/ipv${n}_${kind}.txt"; set="bl_${kind}_v${n}"
    ipset del "$set" "$ip" -exist 2>/dev/null || true
    sed -i "\|^${ip}$|d" "$file"
    ok "$ip удалён из $set"
}

ip_check() {
    command -v ipset &>/dev/null || { warn "ipset не установлен"; return; }
    echo -e "\n${BLU}Проверка IP${NC}"; read -rp "IP: " ip; [[ -z "$ip" ]] && return
    local n; n=$(validate_ip "$ip") || { warn "Неверный формат"; return; }
    if ipset test "bl_allow_v$n" "$ip" 2>/dev/null; then
        echo -e "  ${GRN}✓ WHITELIST — доступ разрешён${NC}"
    elif ipset test "bl_manual_v$n" "$ip" 2>/dev/null; then
        echo -e "  ${RED}⛔ Заблокирован (ручной список)${NC}"
    elif ipset test "bl_scanners_v$n" "$ip" 2>/dev/null; then
        echo -e "  ${RED}⛔ Заблокирован (список сканеров)${NC}"
        echo -e "  ${YLW}Чтобы разблокировать навсегда — добавьте в whitelist${NC}"
    else
        echo -e "  ${GRN}✓ Не в списках — проходит${NC}"
    fi
}

#==============================================================================
# Статистика
#==============================================================================
show_stats() {
    echo -e "\n${BLU}══════════ 📊 СТАТИСТИКА ══════════${NC}"
    local n cmd total k
    for n in 4 6; do
        [[ $n == 4 ]] && cmd=iptables || cmd=ip6tables
        echo -e "\n${BLU}IPv$n — счётчики цепочки:${NC}"
        $cmd -L BLACKLIST_MANAGER -v -n 2>/dev/null | sed 's/^/  /' || echo "  (цепочка отсутствует)"
        total=$($cmd -L BLACKLIST_MANAGER -v -n 2>/dev/null | awk '/DROP/{p+=$1; b+=$2} END{printf "%d пакетов / %d байт", p, b}')
        echo -e "  ${GRN}Итого заблокировано: ${total:-0}${NC}"
        echo -e "${BLU}IPv$n — наборы:${NC}"
        for k in scanners manual allow; do
            printf "  %-12s %s\n" "$k:" "$(ipset list bl_${k}_v$n 2>/dev/null | awk '/Number of entries/{print $NF}')"
        done
    done
    echo -e "\n${BLU}Последние события:${NC}"
    tail -8 "$DIR/manager.log" 2>/dev/null | sed 's/^/  /'
    echo -e "\n${BLU}Топ-10 IP из лога UFW${NC} ${YLW}(это блокировки самого UFW, не нашего блэклиста)${NC}:"
    if [[ -f /var/log/ufw.log ]]; then
        grep -oP 'SRC=\K[0-9a-fA-F:.]+' /var/log/ufw.log 2>/dev/null \
            | sort | uniq -c | sort -rn | head -10 | awk '{printf "  %7d  %s\n",$1,$2}'
    else
        echo "  (нет лога)"
    fi
    echo ""
}

#==============================================================================
# Мастер UFW
#==============================================================================
ufw_wizard() {
    echo -e "\n${BLU}🧙 Мастер настройки UFW${NC}"
    local ssh_port
    # Ubuntu 24.04 часто держит порт в drop-in'ах sshd_config.d/
    ssh_port=$(grep -hE '^[Pp]ort ' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
               | awk '{print $2; exit}')
    if [[ -z "$ssh_port" ]]; then
        read -rp "Порт SSH не найден в sshd_config. Введите порт [22]: " ssh_port; ssh_port=${ssh_port:-22}
    fi
    echo -e "  SSH-порт: ${YLW}$ssh_port${NC}"
    echo -e "\n  ${BLU}Слушающие службы:${NC}"
    ss -tulnp 2>/dev/null | awk 'NR>1{split($5,a,":"); print a[length(a)]"/"$1" "$7}' \
        | sort -u | sed 's/^/    /'
    local cnt; cnt=$(ufw status 2>/dev/null | grep -cE "ALLOW|DENY")
    if ufw status 2>/dev/null | grep -q active && [[ "$cnt" -lt 1 ]]; then
        warn "UFW активен, но правил нет ($cnt) — риск потери доступа!"
        read -rp "Добавить SSH $ssh_port прямо сейчас? [Y/n]: " a
        [[ "$a" =~ ^[nN]$ ]] || ufw allow "$ssh_port/tcp" comment "SSH"
    fi
    read -rp "Включить IPv6 в UFW? [y/N]: " v6
    read -rp "Сбросить UFW и настроить заново? [y/N]: " ans
    [[ "$ans" =~ ^[yY]$ ]] || return
    ufw --force reset >/dev/null
    sed -i "s/^IPV6=.*/IPV6=$([[ "$v6" =~ ^[yY]$ ]] && echo yes || echo no)/" /etc/default/ufw
    ufw default deny incoming >/dev/null; ufw default allow outgoing >/dev/null
    ufw allow "$ssh_port/tcp" comment "SSH" >/dev/null
    local p pa
    for p in $(ss -tulnp 2>/dev/null | awk 'NR>1{split($5,a,":"); print a[length(a)]}' | grep -E '^[0-9]+$' | sort -un); do
        [[ "$p" == "$ssh_port" ]] && continue
        read -rp "  Разрешить порт $p? [y/N]: " pa
        [[ "$pa" =~ ^[yY]$ ]] && ufw allow "$p" comment "auto" >/dev/null
    done
    read -rp "Доп. порты через пробел (или Enter): " extra
    for p in $extra; do [[ "$p" =~ ^[0-9]+$ ]] && ufw allow "$p" >/dev/null; done
    ufw --force enable && { ok "UFW настроен"; ufw status numbered; }
}

#==============================================================================
# Статус
#==============================================================================
show_status() {
    local prot="${RED}нет${NC}" n cmd all=1
    for n in 4 6; do
        [[ $n == 4 ]] && cmd=iptables || cmd=ip6tables
        $cmd -C INPUT -j BLACKLIST_MANAGER 2>/dev/null || all=0
    done
    [[ $all == 1 ]] && prot="${GRN}да (v4+v6)${NC}"
    local ufw_s="${RED}inactive${NC}"
    ufw status 2>/dev/null | grep -q "Status: active" && ufw_s="${GRN}active${NC}"
    local cnt; cnt=$(ufw status 2>/dev/null | grep -cE "ALLOW|DENY")
    local e4 e6 w4 w6 cron_s sys_s wd_s
    e4=$(ipset list bl_scanners_v4 2>/dev/null | awk '/Number of entries/{print $NF}'); e4=${e4:-0}
    e6=$(ipset list bl_scanners_v6 2>/dev/null | awk '/Number of entries/{print $NF}'); e6=${e6:-0}
    w4=$(ipset list bl_allow_v4    2>/dev/null | awk '/Number of entries/{print $NF}'); w4=${w4:-0}
    w6=$(ipset list bl_allow_v6    2>/dev/null | awk '/Number of entries/{print $NF}'); w6=${w6:-0}
    [[ -f /etc/cron.d/blacklist-auto-updater ]] && cron_s="${GRN}настроен (6ч)${NC}" || cron_s="${RED}нет${NC}"
    systemctl is-active blacklist-manager.service &>/dev/null && sys_s="${GRN}active${NC}" || sys_s="${RED}нет${NC}"
    systemctl is-active blacklist-manager-watchdog.timer &>/dev/null && wd_s="${GRN}active (5мин)${NC}" || wd_s="${RED}нет${NC}"

    echo -e "${BLU}╔═══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BLU}║  🛡️  BLACKLIST MANAGER v3.5                                    ║${NC}"
    echo -e "${BLU}║     Защита от сканеров | Ubuntu 24.04+                        ║${NC}"
    echo -e "${BLU}╚═══════════════════════════════════════════════════════════════╝${NC}"
    echo -e "\n 📊 Статус системы:"
    echo -e " ─────────────────────────────────────────"
    echo -e " UFW:           $ufw_s ($cnt правил)"
    echo -e " Защита:        $prot"
    echo -e " Блэклист:      $e4 IPv4 / $e6 IPv6"
    echo -e " Whitelist:     $w4 IPv4 / $w6 IPv6"
    echo -e " Метод:         systemd (без патча before.rules)"
    echo -e " Cron:          $cron_s"
    echo -e " Systemd:       $sys_s"
    echo -e " Watchdog:      $wd_s"
    echo -e " ─────────────────────────────────────────\n"
}

#==============================================================================
# Установка / удаление
#==============================================================================
install_units() {
    cat > /etc/systemd/system/blacklist-manager.service << 'EOF'
[Unit]
Description=Blacklist Manager — restore ipset & rules
After=ufw.service network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/opt/blacklist-manager/manager.sh --restore
RemainAfterExit=yes
TimeoutStartSec=300
[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/blacklist-manager-watchdog.service << 'EOF'
[Unit]
Description=Blacklist Manager Watchdog
After=blacklist-manager.service
[Service]
Type=oneshot
ExecStart=/opt/blacklist-manager/manager.sh --watchdog
EOF
    cat > /etc/systemd/system/blacklist-manager-watchdog.timer << 'EOF'
[Unit]
Description=Blacklist Manager Watchdog Timer
[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
[Install]
WantedBy=timers.target
EOF
    echo "0 */6 * * * root /opt/blacklist-manager/manager.sh --update >> $DIR/stats/cron.log 2>&1" \
        > /etc/cron.d/blacklist-auto-updater
    chmod 644 /etc/cron.d/blacklist-auto-updater
    systemctl daemon-reload
    systemctl enable --now blacklist-manager.service 2>/dev/null || true
    systemctl enable --now blacklist-manager-watchdog.timer 2>/dev/null || true
    ok "systemd + cron установлены и запущены"
}

full_setup() {
    show_status
    # Сначала проверяем UFW — иначе бессмысленно качать списки и лить правила
    if ! ufw status 2>/dev/null | grep -q "Status: active"; then
        warn "UFW не активен — включите его (sudo ufw enable) или запустите мастер (пункт 9)"
        return 1
    fi
    read -rp "Начать полную установку? [y/N]: " a; [[ "$a" =~ ^[yY]$ ]] || return 0
    grep -qE "f2b-|fail2ban" /etc/ufw/before.rules 2>/dev/null && \
        log "${BLU}[i] fail2ban обнаружен — работает параллельно, конфликтов нет${NC}"
    grep -qE "DOCKER-|KUBE-" /etc/ufw/before.rules 2>/dev/null && \
        warn "Docker/K8s обнаружен — проверьте правила вручную после установки"
    ensure_backend && sync_lists && sync_ipsets && apply_rules && install_units \
        || return 1
    echo -e "\n${GRN}  ✅ Установка завершена!${NC}\n"
}

uninstall() {
    read -rp "Удалить Blacklist Manager и все правила? [y/N]: " a; [[ "$a" =~ ^[yY]$ ]] || return 1
    systemctl disable --now blacklist-manager-watchdog.timer 2>/dev/null || true
    systemctl disable --now blacklist-manager.service 2>/dev/null || true
    # ИСПРАВЛЕНО: без brace-expansion, иначе watchdog.service не удалялся
    rm -f /etc/systemd/system/blacklist-manager.service \
          /etc/systemd/system/blacklist-manager-watchdog.service \
          /etc/systemd/system/blacklist-manager-watchdog.timer \
          /etc/cron.d/blacklist-auto-updater
    systemctl daemon-reload
    local cmd
    for cmd in iptables ip6tables; do
        while $cmd -D INPUT -j BLACKLIST_MANAGER 2>/dev/null; do :; done
        $cmd -F BLACKLIST_MANAGER 2>/dev/null; $cmd -X BLACKLIST_MANAGER 2>/dev/null
    done
    for s in bl_scanners_v4 bl_scanners_v6 bl_manual_v4 bl_manual_v6 bl_allow_v4 bl_allow_v6; do
        ipset destroy "$s" 2>/dev/null
    done
    rm -rf "$DIR"
    echo -e "${GRN}[+] Удаление завершено${NC}"
    return 0
}

#==============================================================================
# Точка входа
#==============================================================================
case "${1:-menu}" in
    --restore)   check_root; take_lock; init_dirs; ensure_backend; sync_ipsets; apply_rules; exit 0 ;;
    --update)    check_root; take_lock; init_dirs; ensure_backend; sync_lists; sync_ipsets; apply_rules; exit 0 ;;
    --watchdog)  check_root; take_lock; init_dirs; watchdog_check; exit 0 ;;
    --setup)     check_root; take_lock; init_dirs; full_setup; exit 0 ;;
    --uninstall) check_root; uninstall; exit 0 ;;
    --stats)     check_root; init_dirs; show_stats; exit 0 ;;
    --wizard)    check_root; init_dirs; ufw_wizard; exit 0 ;;
    --help|-h)   echo "Опции: --setup --update --stats --wizard --restore --watchdog --uninstall --help"; exit 0 ;;
esac

check_root; init_dirs
while true; do
    clear; show_status
    echo -e "  ${GRN}1)${NC} 🚀 Полная установка"
    echo -e "  ${GRN}2)${NC} 🔄 Обновить списки и правила"
    echo -e "  ${GRN}3)${NC} 📊 Статистика"
    echo -e "  ${GRN}4)${NC} 🔍 Проверить IP"
    echo -e "  ${GRN}5)${NC} ➕ Добавить IP в чёрный список"
    echo -e "  ${GRN}6)${NC} ➖ Удалить IP из чёрного списка"
    echo -e "  ${GRN}7)${NC} ✅ Добавить IP в WHITELIST (исключение)"
    echo -e "  ${GRN}8)${NC} ❌ Удалить IP из WHITELIST"
    echo -e "  ${GRN}9)${NC} 🧙 Мастер настройки UFW"
    echo -e " ${GRN}10)${NC} 📋 Логи (последние 40 строк)"
    echo -e " ${GRN}11)${NC} 🩺 Проверить/восстановить правила (watchdog)"
    echo -e " ${GRN}12)${NC} 🗑️  Полное удаление"
    echo -e "  ${RED}0)${NC} Выход"
    read -rp "Выбор [0-12]: " ch
    # Все mutating-пункты меню выполняются в subshell под flock,
    # чтобы не пересекаться с cron --update; exit внутри err() не убивает меню.
    case "$ch" in
        1)  full_setup ;;
        2)  ( flock -n 9 || { echo "Уже работает другой процесс"; exit 1; }
              ensure_backend && sync_lists && sync_ipsets && apply_rules ) 9>"$LOCK" || true ;;
        3)  show_stats ;;
        4)  ip_check ;;
        5)  ( flock -n 9 || { echo "Уже работает другой процесс"; exit 1; }
              ip_add manual ) 9>"$LOCK" || true ;;
        6)  ( flock -n 9 || { echo "Уже работает другой процесс"; exit 1; }
              ip_del manual ) 9>"$LOCK" || true ;;
        7)  ( flock -n 9 || { echo "Уже работает другой процесс"; exit 1; }
              ip_add allow ) 9>"$LOCK" || true ;;
        8)  ( flock -n 9 || { echo "Уже работает другой процесс"; exit 1; }
              ip_del allow ) 9>"$LOCK" || true ;;
        9)  ufw_wizard ;;
        10) echo ""; tail -40 "$DIR/manager.log" 2>/dev/null || echo "(пусто)" ;;
        11) ( flock -n 9 || { echo "Уже работает другой процесс"; exit 1; }
              watchdog_check ) 9>"$LOCK" || true ;;
        12) uninstall && exit 0 ;;   # ИСПРАВЛЕНО: «n» больше не выкидывает из меню
        0)  exit 0 ;;
        *)  warn "Неверный выбор" ;;
    esac
    pause
done
