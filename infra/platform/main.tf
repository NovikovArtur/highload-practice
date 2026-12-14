terraform {
  required_version = ">= 1.9.0"
  backend "gcs" {}
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "2.17.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "2.36.0"
    }
  }
}

variable "env" { type = string }
variable "context" { type = string }
variable "monitoring_values" { type = string }

provider "helm" {
  kubernetes {
    config_path    = pathexpand("~/.kube/config")
    config_context = var.context
  }
}

provider "kubernetes" {
  config_path    = pathexpand("~/.kube/config")
  config_context = var.context
}

locals {
  istio_repo    = "https://istio-release.storage.googleapis.com/charts"
  istio_version = "1.29.2"
}

resource "helm_release" "base" {
  name             = "istio-base"
  repository       = local.istio_repo
  chart            = "base"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
}

resource "helm_release" "istiod" {
  name             = "istiod"
  repository       = local.istio_repo
  chart            = "istiod"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
  values           = [file("${path.module}/istiod-${var.env}.yaml")]
  depends_on       = [helm_release.base]
}

resource "helm_release" "gateway" {
  name             = "istio-ingressgateway"
  repository       = local.istio_repo
  chart            = "gateway"
  version          = local.istio_version
  namespace        = "istio-ingress"
  create_namespace = true
  values           = [file("${path.module}/gateway-${var.env}.yaml")]
  depends_on       = [helm_release.istiod]
}

resource "kubernetes_storage_class_v1" "regional" {
  count = var.env == "prod" ? 1 : 0
  metadata { name = "payments-regional" }
  storage_provisioner = "pd.csi.storage.gke.io"
  volume_binding_mode = "WaitForFirstConsumer"
  parameters = {
    type               = "pd-balanced"
    "replication-type" = "regional-pd"
  }
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "75.15.1"
  namespace        = "monitoring"
  create_namespace = true
  values           = [file("${path.module}/${var.monitoring_values}")]
  depends_on       = [kubernetes_storage_class_v1.regional]
}
