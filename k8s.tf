# Создание сервисного аккаунта для управления Kubernetes
resource "yandex_iam_service_account" "sa_k8s_editor" {
  folder_id = var.folder_id
  name      = "sa-performance-test-alerts-victoriametrics" # Имя сервисного аккаунта (с префиксом проекта, так как имя глобально в облаке)
}

# Назначение роли "editor" сервисному аккаунту на уровне папки
resource "yandex_resourcemanager_folder_iam_member" "sa_k8s_editor_permissions" {
  role      = "editor" # Роль, дающая полные права на ресурсы папки
  folder_id = var.folder_id
  member    = "serviceAccount:${yandex_iam_service_account.sa_k8s_editor.id}" # Назначаемый участник
}

# Пауза, чтобы изменения IAM успели примениться до создания кластера
resource "time_sleep" "wait_sa" {
  create_duration = "20s"
  depends_on = [
    yandex_iam_service_account.sa_k8s_editor,
    yandex_resourcemanager_folder_iam_member.sa_k8s_editor_permissions
  ]
}

# Создание Kubernetes-кластера в Yandex Cloud
resource "yandex_kubernetes_cluster" "vmalert" {
  name       = "vmalert" # Имя кластера
  folder_id  = var.folder_id
  network_id = local.network_id # Сеть, к которой подключается кластер

  master {
    # YC обновляет master вручную и только на одну минорную версию за раз.
    # Если кластер уже создан на 1.33, прямой apply 1.33 → 1.35 отклоняется:
    # сначала 1.34, затем 1.35. При создании с нуля 1.35 применяется сразу.
    version = "1.35" # Версия Kubernetes мастера
    regional {
      region = "ru-central1" # Регион размещения мастера (3 зоны отказоустойчивости)

      # Региональный master требует ровно три зоны. Берём a/d/f, как в остальных
      # кластерах этого облака: ru-central1-b выключена и не принимает новые
      # ресурсы, а мастер в ru-central1-f создаётся штатно.
      location {
        zone      = local.subnet_a_zone # Зона размещения мастера
        subnet_id = local.subnet_a_id   # Подсеть для мастера
      }

      location {
        zone      = local.subnet_d_zone # Зона размещения мастера
        subnet_id = local.subnet_d_id   # Подсеть для мастера
      }

      location {
        zone      = local.subnet_f_zone # Зона размещения мастера
        subnet_id = local.subnet_f_id   # Подсеть для мастера
      }
    }

    public_ip = true # Включение публичного IP для доступа к мастеру
  }

  # Сервисный аккаунт для управления кластером и worker nodes
  service_account_id      = yandex_iam_service_account.sa_k8s_editor.id
  node_service_account_id = yandex_iam_service_account.sa_k8s_editor.id

  release_channel = "STABLE" # Канал обновлений

  # Зависимость от ожидания применения IAM-ролей.
  # При destroy кластер должен удалиться ДО time_sleep.wait_lb_release (пауза перед освобождением IP),
  # чтобы cloud-controller-manager успел снять LoadBalancer с адреса yandex_vpc_address.addr.
  depends_on = [
    time_sleep.wait_sa,
    time_sleep.wait_lb_release,
  ]
}

# Группа узлов для Kubernetes-кластера
resource "yandex_kubernetes_node_group" "k8s_node_group" {
  description = "Node group for the Managed Service for Kubernetes cluster"
  name        = "k8s-node-group"
  cluster_id  = yandex_kubernetes_cluster.vmalert.id
  # Версия node group не может быть выше master, а отставать от него —
  # не больше чем на две минорные версии. Сначала обновляется master, затем nodes.
  version = "1.35" # Версия Kubernetes на worker nodes

  scale_policy {
    fixed_scale {
      # 6 worker nodes по 8 vCPU / 16 ГБ (C1). Целевой профиль — 300 приложений
      # (15 000 правил), это ~350 Pod'ов против 6 × 110 = 660 pod slots.
      # Меньше узлов — дешевле тестbed; если ресурсов не хватит, это будет видно
      # по Pending/CPU-throttling и группу можно расширить.
      # Раскладка по зонам a/d/f — 2 / 2 / 2; при увеличении проверять квоту ядер
      # (в ru-central1-f она ограничена: [RESOURCE_EXHAUSTED] limit on maximum
      # number of cores has exceeded for zone "ru-central1-f").
      size = 6 # число worker nodes
    }
  }

  allocation_policy {
    # Распределение worker nodes по трём зонам, чтобы реплики vmks и apps могли
    # раскладываться по a/d/f и кластер переживал потерю одной зоны.
    # Раньше в ru-central1-f не хватало capacity под worker nodes: перед apply
    # проверить, что зона принимает новые ресурсы (terraform plan / YC console).
    location { zone = local.subnet_a_zone }
    location { zone = local.subnet_d_zone }
    location { zone = local.subnet_f_zone }
  }

  instance_template {
    # Переходим на standard-v3: более современная платформа, лучше подходит под текущий CPU-bound профиль кластера.
    platform_id = "standard-v3"

    # Используем preemptible worker nodes для снижения стоимости testbed.
    scheduling_policy {
      preemptible = true
    }

    network_interface {
      nat = false # Публичные IP на worker nodes выключены; исходящий трафик через NAT-шлюз (см. net.tf)
      subnet_ids = [
        local.subnet_a_id,
        local.subnet_d_id,
        local.subnet_f_id
      ]
    }

    resources {
      # 8 vCPU / 32 ГБ на worker node (C1). На 16 ГБ allocatable ~13.2 GiB, а профиль
      # 300 приложений × 50 правил требует 46–54 ГБ рабочих set под vmstorage и
      # vmselect на шесть узлов (по одному vmstorage и vmselect на узел) плюс ~2 ГБ
      # на app-Pod'ы и системные DaemonSet'ы: узел уходил за 100 % памяти, kubelet
      # вытеснял vmselect, traefik и app-Pod'ы (Evicted «The node was low on
      # resource: memory»), и кластер терял то мониторинг, то ingress.
      # 32 ГБ дают ~29 GiB allocatable и запас ~2x к наблюдаемому потреблению.
      cores  = 8  # vCPU
      memory = 32 # ГБ
    }

    boot_disk {
      type = "network-ssd" # Тип диска
      size = 30            # Размер диска
    }
  }
}

# Настройка провайдера Helm для установки чарта в Kubernetes
provider "helm" {
  kubernetes = {
    host                   = yandex_kubernetes_cluster.vmalert.master[0].external_v4_endpoint   # Адрес API Kubernetes
    cluster_ca_certificate = yandex_kubernetes_cluster.vmalert.master[0].cluster_ca_certificate # CA-сертификат
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      args        = ["k8s", "create-token"] # Команда получения токена через CLI Yandex.Cloud
      command     = "yc"
    }
  }
}

# Установка Traefik через Helm
resource "helm_release" "traefik" {
  name             = "traefik"
  chart            = "traefik"
  repository       = "https://traefik.github.io/charts"
  version          = "43.2.0"
  namespace        = "traefik"
  create_namespace = true

  depends_on = [
    yandex_kubernetes_cluster.vmalert,
    yandex_kubernetes_node_group.k8s_node_group,
    time_sleep.wait_lb_release,
  ]

  values = [
    yamlencode({
      image = {
        registry   = "ghcr.io"
        repository = "traefik/traefik"
      }
      # Две реплики вместо одной (issue #17, #24). С одной репликой отключение
      # зоны балансировщика (`yc load-balancer nlb disable-zones`) убирает
      # внешний доступ целиком, а не проверяет failover: тест меряет только
      # отсутствие HA и ломает сбор снапшотов через vmselect_url (он идёт через
      # NLB). С двумя репликами в разных зонах трафик остаётся.
      deployment = {
        replicas = 2
      }
      podDisruptionBudget = {
        enabled      = true
        minAvailable = 1
      }
      topologySpreadConstraints = [
        {
          maxSkew           = 1
          topologyKey       = "topology.kubernetes.io/zone"
          whenUnsatisfiable = "DoNotSchedule"
          labelSelector = {
            matchLabels = {
              "app.kubernetes.io/name" = "traefik"
            }
          }
        }
      ]
      service = {
        spec = {
          type           = "LoadBalancer"
          loadBalancerIP = local.ingress_public_ip
        }
      }
      # Таймауты для больших загрузок, аналог proxy-read/send-timeout у nginx.
      ports = {
        web = {
          transport = {
            respondingTimeouts = {
              readTimeout  = "600s"
              writeTimeout = "0s"
            }
          }
        }
        websecure = {
          transport = {
            respondingTimeouts = {
              readTimeout  = "600s"
              writeTimeout = "0s"
            }
          }
        }
      }
    })
  ]
}

# Вывод команды для получения kubeconfig
output "k8s_cluster_credentials_command" {
  value = "yc managed-kubernetes cluster get-credentials --id ${yandex_kubernetes_cluster.vmalert.id} --external --force"
}

output "ingress_public_ip" {
  description = "External Traefik IP"
  value       = local.ingress_public_ip
}

output "grafana_url" {
  description = "URL Grafana (сформирован через sslip.io из публичного IP балансировщика Traefik)"
  value       = "http://grafana.${local.ingress_public_ip}.sslip.io"
}

output "grafana_admin_password_command" {
  description = "Команда для получения пароля администратора Grafana из секрета vmks-grafana"
  value       = "kubectl get secret vmks-grafana -n vmks -o jsonpath='{.data.admin-password}' | base64 --decode; echo"
}

output "vmselect_url" {
  description = "URL vmselect / VictoriaMetrics query API (сформирован через sslip.io из публичного IP балансировщика Traefik)"
  value       = "http://vmselect.${local.ingress_public_ip}.sslip.io"
}

output "vmselect_vmui_url" {
  description = "URL vmselect UI (сформирован через sslip.io из публичного IP балансировщика Traefik)"
  value       = "http://vmselect.${local.ingress_public_ip}.sslip.io/select/0/vmui/"
}

output "vmalert_url" {
  description = "URL vmalert UI (сформирован через sslip.io из публичного IP балансировщика Traefik)"
  value       = "http://vmalert.${local.ingress_public_ip}.sslip.io"
}

output "alertmanager_url" {
  description = "URL alertmanager UI (сформирован через sslip.io из публичного IP балансировщика Traefik)"
  value       = "http://alertmanager.${local.ingress_public_ip}.sslip.io"
}
