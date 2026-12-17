locals {
  network_id = yandex_vpc_network.vmalert.id

  subnet_a_id   = yandex_vpc_subnet.vmalert-a.id
  subnet_d_id   = yandex_vpc_subnet.vmalert-d.id
  subnet_f_id   = yandex_vpc_subnet.vmalert-f.id
  subnet_a_zone = yandex_vpc_subnet.vmalert-a.zone
  subnet_d_zone = yandex_vpc_subnet.vmalert-d.zone
  subnet_f_zone = yandex_vpc_subnet.vmalert-f.zone

  # Публичный IP балансировщика Traefik. FQDN сервисов формируются через sslip.io
  # из этого адреса (см. outputs в k8s.tf и шаблоны *.tftpl).
  ingress_public_ip = yandex_vpc_address.addr.external_ipv4_address[0].address
}
