# Blackveil
Blackveil — менеджер блэклистов для Ubuntu 24.04+, который автоматически подтягивает обновляемые списки IP-адресов сканеров и ботов, загружает их в ipset и блокирует на уровне iptables-legacy через UFW — без правки before.rules, без конфликтов с fail2ban и Docker, с самовосстановлением через systemd-watchdog.
