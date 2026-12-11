terraform {
  required_providers {
    yandex = {
      source  = "yandex-cloud/yandex"
      version = "~> 0.260"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "3.3.0"
    }
    time = {
      source  = "hashicorp/time"
      version = "0.14.2"
    }
    local = {
      source  = "hashicorp/local"
      version = "2.9.1"
    }
  }
  required_version = ">= 1.3"
}
