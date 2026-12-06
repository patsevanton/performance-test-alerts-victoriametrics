# Ресурс для создания сети VPC в Yandex Cloud
resource "yandex_vpc_network" "vmalert" {
  name = "vpc" # Имя сети VPC
}

# Подсеть в зоне "ru-central1-a".
# Рабочие зоны — ru-central1-a, ru-central1-d и ru-central1-e: ru-central1-b
# выключена ("zone ... is disabled. No new resources could be allocated"),
# ru-central1-k недоступна. В ru-central1-e capacity под worker nodes ограничена,
# поэтому terraform apply может не создать там worker nodes (см. k8s.tf).
# CIDR 10.0.1.0/24 в ru-central1-a уже занят подсетью elastic-chaos-a в этом же
# облаке (проверка YC «Subnet CIDRs can not overlap» смотрит не только на сеть),
# поэтому берём 10.0.5.0/24.
resource "yandex_vpc_subnet" "vmalert-a" {
  v4_cidr_blocks = ["10.0.5.0/24"]               # CIDR блок для подсети (IP-диапазон)
  zone           = "ru-central1-a"               # Зона, где будет размещена подсеть
  network_id     = yandex_vpc_network.vmalert.id # ID сети, к которой будет привязана подсеть
  route_table_id = yandex_vpc_route_table.rt.id  # Маршрутизация исходящего трафика через NAT-шлюз
}

# Подсеть в зоне "ru-central1-d"
resource "yandex_vpc_subnet" "vmalert-d" {
  v4_cidr_blocks = ["10.0.2.0/24"]               # CIDR блок для подсети (IP-диапазон)
  zone           = "ru-central1-d"               # Зона, где будет размещена подсеть
  network_id     = yandex_vpc_network.vmalert.id # ID сети, к которой будет привязана подсеть
  route_table_id = yandex_vpc_route_table.rt.id  # Маршрутизация исходящего трафика через NAT-шлюз
}

# Подсеть в зоне "ru-central1-e".
# Региональный master требует ровно три зоны, и группа worker nodes теперь тоже
# распределена по a/d/e. Зона e — самая рискованная по capacity: если облако
# не даёт ресурсы, worker nodes в ней останутся в статусе provisioning/error.
resource "yandex_vpc_subnet" "vmalert-e" {
  v4_cidr_blocks = ["10.0.3.0/24"]               # CIDR блок для подсети (IP-диапазон)
  zone           = "ru-central1-e"               # Зона, где будет размещена подсеть
  network_id     = yandex_vpc_network.vmalert.id # ID сети, к которой будет привязана подсеть
  route_table_id = yandex_vpc_route_table.rt.id  # Маршрутизация исходящего трафика через NAT-шлюз
}

# NAT-шлюз для исходящего трафика из приватных подсетей.
# shared_egress_gateway не требует собственного статического адреса: трафик worker nodes
# выходит через общий шлюз облака. Отдельный yandex_vpc_address здесь не нужен —
# он висел бы зарезервированным (USED=false), то есть публичный IP был бы
# выделен, но не использован.
resource "yandex_vpc_gateway" "nat" {
  name = "nat-gw"
  shared_egress_gateway {}
}

# Таблица маршрутизации: весь исходящий трафик (0.0.0.0/0) направляем через NAT-шлюз
resource "yandex_vpc_route_table" "rt" {
  name       = "rt-nat"
  network_id = yandex_vpc_network.vmalert.id
  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.nat.id
  }
}
