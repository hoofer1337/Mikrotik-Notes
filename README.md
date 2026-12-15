<img width="768" height="680" alt="image" src="https://github.com/user-attachments/assets/cc3d5e31-300d-4722-9eaf-684aa63d7c5c" />
<br>
Конфигурация AWG-сервера: `server-tun.conf`
Сохраните рабочие ключи, Endpoint, AWG-параметры и `Address` своего внешнего сервера. Внесите ключевые изменения:

```ini
[Interface]
Address = 10.8.0.1/24
ListenPort = 25565
PrivateKey = <SERVER_PRIVATE_KEY>
MTU = 1280
# Сюда перенести рабочие параметры Jc/Jmin/Jmax/S1/S2/S3/S4/H1/H2/H3/H4.

# Трафик клиентов, уходящий к MikroTik, маскируем IP-адресом VETH:
PostUp = iptables -t nat -A POSTROUTING -s 10.8.0.0/24 -o awg-veth -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -s 10.8.0.0/24 -o awg-veth -j MASQUERADE

# MSS для TCP:
PostUp = iptables -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = iptables -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

# Только пересылаемые пакеты, поступившие с этого AWG-интерфейса:
PostUp = ip rule add priority 320 iif %i lookup 101
PostDown = ip rule del priority 320 iif %i lookup 101 || true

[Peer]
PublicKey = <REMOTE_CLIENT_PUBLIC_KEY>
PresharedKey = <REMOTE_CLIENT_PRESHARED_KEY_IF_USED>
AllowedIPs = 10.8.0.2/32
```

Замените `awg-veth`, адреса, порт и ключи.

Конфигурация исходящего AWG-клиента: `exit-tun.conf`

Сохраните рабочие ключи, Endpoint, AWG-параметры и `Address` своего внешнего сервера. Внесите ключевые изменения:

```ini
[Interface]
Address = 10.8.1.5/32
PrivateKey = <UPSTREAM_CLIENT_PRIVATE_KEY>
# Перенесите согласованные J*, S*, H* и другие параметры вашего AWG-клиента.

# Не создаём автоматический default route в main или отдельной VPN-таблице:
Table = off

# NAT к внешнему VPN; %i = имя интерфейса из имени этого .conf:
PostUp = iptables -t nat -A POSTROUTING -o %i -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -o %i -j MASQUERADE

[Peer]
PublicKey = <UPSTREAM_SERVER_PUBLIC_KEY>
PresharedKey = <UPSTREAM_PRESHARED_KEY_IF_USED>
AllowedIPs = 0.0.0.0/0
Endpoint = <UPSTREAM_HOST>:<UPSTREAM_PORT>
PersistentKeepalive = 25
```

`Table = off` означает, что **клиентский AWG не добавляет default route**. Нужные назначения будут отдельно добавляться в таблицу `101` скриптом. В исходной конфигурации было `Table = awg` и устаревшее `iif AMNEZIAWG2`: удалите старые `PostUp`/`PostDown`, работающие с `AMNEZIAWG2` или направляющие **весь трафик** в VPN. Для IPv6 эта инструкция не настраивает split routing: сначала используйте только IPv4 и отдельно определите политику IPv6/утечек.


## 6. Скрипт RouterOS: `SyncVpnList`

В `System → Scripts` создайте скрипт `SyncVpnList`, вставьте код ниже. **Поменяйте только три переменные** в начале: имя контейнера, имя списка RouterOS и имя *клиентского AWG-интерфейса*, которое совпадает с названием `exit-tun.conf` без `.conf`.

```routeros
:local containerName "awg-box"
:local listName "vpnList"
:local clientIf "exit-tun"
:local syncPath "/etc/amnezia/amneziawg/vpn-sync.sh"

:local containerId [/container find where name=$containerName]
:if ([:len $containerId] != 1) do={ :error "AWG container not found" }

/container/shell $containerId cmd=("sh " . $syncPath . " begin") no-sh

:local count 0
:foreach item in=[/ip/firewall/address-list/find where list=$listName and disabled=no] do={
    :local addr [/ip/firewall/address-list/get $item address]
    # Only IPv4-like characters. Domains and IPv6 are deliberately skipped.
    # RouterOS \$ is the literal regex end anchor inside the string.
    :if ($addr ~ "^[0-9][0-9./]*\$") do={
        /container/shell $containerId cmd=("sh " . $syncPath . " add " . $addr) no-sh
        :set count ($count + 1)
    }
}

:if ($count = 0) do={
    :log warning "SyncVpnList: no IPv4 entries; old Linux routes preserved"
    :error "SyncVpnList: empty resolved IPv4 list"
}
/container/shell $containerId cmd=("sh " . $syncPath . " apply " . $clientIf) no-sh
:log info ("SyncVpnList: submitted " . $count . " IPv4 routes")
:put ("Processed IPv4 entries: " . $count)
```

Здесь символ `\$` в редакторе RouterOS должен остаться **одной обратной косой чертой и долларом** — он экранирует `$` как конец регулярного выражения. Это устраняет прежнюю ошибку `syntax error (line … column …)`.

Domain-имена в `address-list` сами не являются IP-маршрутами. RouterOS **обычно** создаёт для них динамические IPv4-записи после разрешения DNS; эти динамические адреса проходят фильтр и отправляются в Linux. Маршрутизация выполняется **по IP**, а не по имени/SNI. Записи-диапазоны вида `1.1.1.1-1.1.1.10` данный скрипт не поддерживает — предварительно переведите их в CIDR.

Выполните:

```routeros
/ip/firewall/address-list/print where list="vpnList"
/system/script/run SyncVpnList
/container/shell awg-box cmd="ip -4 route show table 101" no-sh
```

Если до синхронизации таблица 101 не существует и `ip route show table 101` пишет `FIB table does not exist`, это нормально. **После успешной** синхронизации в ней должны появиться выбранные маршруты через `exit-tun`.

> Заметка о диагностике: сообщения типа `Processed IPv4 entries: N` означают, что RouterOS **передал** N адресов на обработку. После них обязательно проверьте таблицу 101: количество маршрутов может отличаться при дублирующихся/перекрывающихся адресах или ошибках внутри контейнера.

## 7. Автоматическое обновление `vpnList`

После успешной ручной проверки запускайте скрипт раз в 2 минуты (для небольших/средних списков):

```routeros
/system/scheduler/add name=SyncVpnListEvery2m interval=2m \
    on-event="/system/script/run SyncVpnList"
```

Проверка: `/system/scheduler/print detail where name="SyncVpnListEvery2m"`. При первом запуске после перезагрузки таблица `101` сначала будет пустой, пока контейнер не запустится и Scheduler не выполнит синхронизацию. Для гарантированной политики без утечки при недоступном VPN понадобится отдельный kill-switch, здесь он **не реализован**. Для очень больших списков сотни/тысячи вызовов `/container/shell` могут быть тяжёлыми: нужен пакетный импорт, а не схема «один адрес — один вызов».
