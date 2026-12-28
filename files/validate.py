import ipaddress
import json
import re
import socket
import sys

host, address, gateway, dns, admin, wan = json.load(sys.stdin)
interface = ipaddress.IPv4Interface(address)
if '/' not in address or not re.fullmatch(r'[0-9.]+/[0-9]{1,2}', address):
    sys.exit('Specify rescue IPv4 with numeric prefix length')
try:
    addresses = {entry[4][0] for entry in socket.getaddrinfo(host, 22, type=socket.SOCK_STREAM)}
except (OSError, UnicodeError) as exc:
    sys.exit(f'Cannot resolve ansible_host {host}: {exc}')
if addresses != {str(interface.ip)}:
    sys.exit(f'ansible_host must resolve only to rescue IPv4 {interface.ip}; got {", ".join(sorted(addresses))}')
ipaddress.IPv4Address(gateway)
if not isinstance(dns, list) or not dns or any(
    ipaddress.IPv4Address(server).is_loopback for server in dns
):
    sys.exit('Specify non-loopback IPv4 DNS servers for rescue')
if '/' not in admin or ipaddress.IPv4Network(admin).prefixlen == 0:
    sys.exit('Specify a restricted IPv4 admin CIDR')
if wan == 'static' and ipaddress.IPv4Address(gateway) not in interface.network:
    sys.exit('Static WAN requires an on-subnet gateway; use an explicit routing setup for off-subnet gateways')
print(interface.netmask)
