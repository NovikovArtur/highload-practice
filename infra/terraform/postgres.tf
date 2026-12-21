resource "google_compute_global_address" "sql" {
  name          = "${local.name}-sql"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = google_compute_network.vpc.id
}

resource "google_service_networking_connection" "sql" {
  network                 = google_compute_network.vpc.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.sql.name]
}

resource "google_sql_database_instance" "primary" {
  name                = "${local.name}-primary"
  region              = var.region
  database_version    = "POSTGRES_16"
  deletion_protection = local.prod
  depends_on          = [google_service_networking_connection.sql]

  settings {
    edition           = "ENTERPRISE"
    tier              = var.db_tier
    disk_size         = var.db_disk_gb
    disk_type         = "PD_SSD"
    disk_autoresize   = true
    availability_type = local.prod ? "REGIONAL" : "ZONAL"
    location_preference {
      zone           = var.zones[0]
      secondary_zone = local.prod ? var.zones[1] : null
    }
    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.vpc.id
      ssl_mode        = "ENCRYPTED_ONLY"
    }
    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = true
      transaction_log_retention_days = 7
    }
  }
  lifecycle { ignore_changes = [settings[0].disk_size] }
}

resource "google_sql_database" "payments" {
  name     = "payments"
  instance = google_sql_database_instance.primary.name
}

resource "google_sql_database_instance" "replica" {
  for_each             = local.prod ? { localread = var.region, dr = var.dr_region } : {}
  name                 = "${local.name}-${each.key}"
  region               = each.value
  database_version     = google_sql_database_instance.primary.database_version
  master_instance_name = google_sql_database_instance.primary.name
  deletion_protection  = true
  settings {
    edition         = "ENTERPRISE"
    tier            = var.db_tier
    disk_size       = var.db_disk_gb
    disk_type       = "PD_SSD"
    disk_autoresize = true
    location_preference {
      zone = each.key == "localread" ? var.zones[2] : "${var.dr_region}-b"
    }
    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.vpc.id
      ssl_mode        = "ENCRYPTED_ONLY"
    }
  }
  lifecycle { ignore_changes = [settings[0].disk_size] }
}

output "database_ip" {
  value = google_sql_database_instance.primary.private_ip_address
}
