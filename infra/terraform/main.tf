terraform {
  required_version = ">= 1.9.0"
  backend "gcs" {}
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "6.49.2"
    }
  }
}

variable "project" { type = string }
variable "env" { type = string }
variable "region" { type = string }
variable "zones" { type = list(string) }
variable "node_type" { type = string }
variable "nodes_per_zone" { type = number }
variable "node_disk_gb" { type = number }
variable "db_tier" { type = string }
variable "db_disk_gb" { type = number }
variable "dr_region" { type = string }

provider "google" {
  project = var.project
  region  = var.region
}

locals {
  name = "payments-${var.env}"
  prod = var.env == "prod"
}

resource "google_compute_network" "vpc" {
  name                    = local.name
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "pods" {
  name                     = local.name
  network                  = google_compute_network.vpc.id
  region                   = var.region
  ip_cidr_range            = "10.0.0.0/20"
  private_ip_google_access = true
  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = "10.4.0.0/16"
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = "10.8.0.0/20"
  }
}

resource "google_compute_router" "router" {
  name    = local.name
  network = google_compute_network.vpc.id
}

resource "google_compute_router_nat" "egress" {
  name                               = local.name
  router                             = google_compute_router.router.name
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

resource "google_compute_address" "ingress" {
  name = "${local.name}-ingress"
}

resource "google_container_cluster" "gke" {
  name                     = local.name
  location                 = local.prod ? var.region : var.zones[0]
  node_locations           = var.zones
  network                  = google_compute_network.vpc.id
  subnetwork               = google_compute_subnetwork.pods.id
  remove_default_node_pool = true
  initial_node_count       = 1
  deletion_protection      = local.prod
  release_channel { channel = "REGULAR" }
  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    master_ipv4_cidr_block  = "172.16.0.0/28"
  }
  addons_config {
    gce_persistent_disk_csi_driver_config { enabled = true }
  }
  depends_on = [google_compute_router_nat.egress]
}

resource "google_container_node_pool" "apps" {
  name           = "apps"
  cluster        = google_container_cluster.gke.name
  location       = google_container_cluster.gke.location
  node_locations = var.zones
  node_count     = var.nodes_per_zone
  node_config {
    machine_type = var.node_type
    tags         = [local.name]
    disk_size_gb = var.node_disk_gb
    disk_type    = "pd-balanced"
    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }
}

resource "google_compute_firewall" "webhooks" {
  name          = "${local.name}-webhooks"
  network       = google_compute_network.vpc.id
  source_ranges = ["172.16.0.0/28"]
  target_tags   = [local.name]
  allow {
    protocol = "tcp"
    ports    = ["15017", "10250"]
  }
}
