# openwrt

Одноразовая установка OpenWrt x86/64 поверх Debian или Ubuntu по варианту A: роль собирает минимальную RAM rescue из текущего ядра, загружает её через `kexec`, скачивает образ на контроллере с `downloads.openwrt.org`, передаёт в rescue по SSH, проверяет SHA-256 и записывает образ на диск, расширяет ext4 и настраивает WAN, firewall и SSH до первой загрузки. BIOS/UEFI определяется в исходной системе. LuCI не устанавливается и наружу не открывается.

**Роль стирает весь указанный диск.** Нужны снимок/резервная копия, консоль гипервизора, около 1 ГиБ RAM, доступный `kexec`, SSH на порту 22 и `sudo` в исходной ОС. Запускайте только для одного хоста. До запуска внесите проверенный host key исходной ОС в `known_hosts`; роль не меняет этот файл. После записи не перезагружайтесь при ошибке: rescue остаётся доступен, пока ВМ не выключена или не перезагружена.

## Подготовка рабочего каталога

Репозиторий: https://git.r4ven.me/ansible/openwrt

Клонируйте репозиторий под именем роли `openwrt` и скопируйте готовый плейбук:

```sh
mkdir -p ~/openwrt-vps/roles ~/openwrt-vps/playbooks
cd ~/openwrt-vps
git clone https://git.r4ven.me/ansible/openwrt.git ./roles/openwrt
cp ./roles/openwrt/playbooks/openwrt.yml ./playbooks/openwrt.yml
```

Создайте `ansible.cfg` в этом рабочем каталоге:

```ini
[defaults]
roles_path = ./roles
host_key_checking = True
```

Все команды ниже запускайте из `~/openwrt-vps`. Для исходного SSH-подключения при необходимости передайте `--private-key /путь/к/ключу`, а для `sudo` с паролем - `--ask-become-pass`.

## Запуск

Пример `openwrt-install-vars.yml` (замените адреса, диск и пути):

```yaml
ansible_user: admin
openwrt_disk: /dev/vda
openwrt_interface: ens3
openwrt_address: 203.0.113.10/24
openwrt_gateway: 203.0.113.1
openwrt_dns: [9.9.9.9]
openwrt_admin_cidr: 198.51.100.25/32
openwrt_wan: static
openwrt_wan_device: eth0
openwrt_identity_file: /home/admin/.ssh/id_ed25519
openwrt_public_key_file: /home/admin/.ssh/id_ed25519.pub
```

```sh
ansible-playbook -i '203.0.113.10,' playbooks/openwrt.yml -e @openwrt-install-vars.yml --check
ansible-playbook -i '203.0.113.10,' playbooks/openwrt.yml -e @openwrt-install-vars.yml -e openwrt_confirm=203.0.113.10:/dev/vda
```

Подтверждение `IPv4:диск` требуется только для реальной установки. `--check` проверяет параметры и исходную ОС, но не загружает rescue и не скачивает образ. `openwrt_address` должен совпадать с уже настроенным IPv4/префиксом исходного интерфейса. `ansible_host` должен быть этим IPv4 или DNS-именем, которое разрешается только в этот адрес. Для статического WAN шлюз должен быть в той же подсети. При `openwrt_wan: dhcp` rescue всё равно использует статические параметры, а DHCP должен выдать OpenWrt тот же IPv4 для финальной проверки. CIDR администратора задавайте по адресу, который сервер видит как источник SSH. Приватный ключ остаётся на контроллере; если он запаролен, заранее добавьте его в `ssh-agent`.

Роль выводит каталог на контроллере с закреплёнными SSH host keys: `rescue` и `openwrt`. Для ручного подключения используйте `ssh -o StrictHostKeyChecking=yes -o UserKnownHostsFile=ПУТЬ/openwrt -i ПРИВАТНЫЙ_КЛЮЧ root@АДРЕС`. Сохраните ключ OpenWrt в постоянный `known_hosts` перед подключением через обычный inventory. Роль не идемпотентна: для последующих изменений используйте обычные роли настройки OpenWrt.
