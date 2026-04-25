# ============================================================
# Azure Infrastructure — VNet, AKS, Azure SQL, Blob, Monitor
# ============================================================

terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.80"
    }
  }
}

# ─────────────────────────────────────────────
# RESOURCE GROUP
# ─────────────────────────────────────────────
resource "azurerm_resource_group" "main" {
  name     = var.resource_group_name
  location = var.azure_location

  tags = {
    Project     = "Multi-Cloud-DR"
    Environment = var.environment
    ManagedBy   = "Terraform"
    Role        = "Secondary-DR"
  }
}

# ─────────────────────────────────────────────
# VIRTUAL NETWORK & SUBNETS
# ─────────────────────────────────────────────
resource "azurerm_virtual_network" "main" {
  name                = "${var.project_name}-vnet"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  address_space       = [var.vnet_cidr]

  tags = { Name = "${var.project_name}-vnet" }
}

# AKS Subnet
resource "azurerm_subnet" "aks" {
  name                 = "${var.project_name}-aks-subnet"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = [cidrsubnet(var.vnet_cidr, 4, 0)]
}

# Database Subnet
resource "azurerm_subnet" "database" {
  name                 = "${var.project_name}-db-subnet"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = [cidrsubnet(var.vnet_cidr, 4, 2)]

  service_endpoints = ["Microsoft.Sql", "Microsoft.Storage"]

  delegation {
    name = "sql-delegation"
    service_delegation {
      name    = "Microsoft.Sql/managedInstances"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# App Gateway Subnet
resource "azurerm_subnet" "gateway" {
  name                 = "${var.project_name}-gateway-subnet"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = [cidrsubnet(var.vnet_cidr, 4, 4)]
}

# ─────────────────────────────────────────────
# NETWORK SECURITY GROUPS
# ─────────────────────────────────────────────
resource "azurerm_network_security_group" "aks" {
  name                = "${var.project_name}-aks-nsg"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name

  security_rule {
    name                       = "AllowHTTPS"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "AllowHTTP"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "AllowAppPorts"
    priority                   = 120
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "8000-9000"
    source_address_prefix      = var.vnet_cidr
    destination_address_prefix = "*"
  }

  tags = { Name = "${var.project_name}-aks-nsg" }
}

resource "azurerm_subnet_network_security_group_association" "aks" {
  subnet_id                 = azurerm_subnet.aks.id
  network_security_group_id = azurerm_network_security_group.aks.id
}

# ─────────────────────────────────────────────
# AKS CLUSTER
# ─────────────────────────────────────────────
resource "azurerm_user_assigned_identity" "aks" {
  name                = "${var.project_name}-aks-identity"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
}

resource "azurerm_kubernetes_cluster" "main" {
  name                = "${var.project_name}-aks-cluster"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  dns_prefix          = "${var.project_name}-aks"
  kubernetes_version  = "1.28"

  # System node pool (always on)
  default_node_pool {
    name                = "system"
    node_count          = 1
    vm_size             = var.aks_node_vm_size
    vnet_subnet_id      = azurerm_subnet.aks.id
    os_disk_size_gb     = 50
    os_disk_type        = "Managed"
    enable_auto_scaling = true
    min_count           = var.aks_node_min_count
    max_count           = var.aks_node_max_count
    type                = "VirtualMachineScaleSets"

    node_labels = {
      "role"        = "system"
      "cloud"       = "azure"
      "environment" = var.environment
    }

    upgrade_settings {
      max_surge = "33%"
    }
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.aks.id]
  }

  network_profile {
    network_plugin     = "azure"
    network_policy     = "calico"
    load_balancer_sku  = "standard"
    service_cidr       = "10.100.0.0/16"
    dns_service_ip     = "10.100.0.10"
  }

  oms_agent {
    log_analytics_workspace_id = azurerm_log_analytics_workspace.main.id
  }

  azure_policy_enabled = true

  auto_scaler_profile {
    balance_similar_node_groups      = true
    expander                         = "least-waste"
    max_graceful_termination_sec     = 600
    scale_down_delay_after_add       = "10m"
    scale_down_unneeded              = "10m"
    skip_nodes_with_local_storage    = false
    skip_nodes_with_system_pods      = true
  }

  maintenance_window {
    allowed {
      day   = "Sunday"
      hours = [3, 4]
    }
  }

  tags = { Name = "${var.project_name}-aks-cluster" }
}

# User/App node pool (can scale to 0 in standby mode)
resource "azurerm_kubernetes_cluster_node_pool" "app" {
  count                 = var.azure_standby_mode ? 0 : 1
  name                  = "apppool"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.main.id
  vm_size               = var.aks_node_vm_size
  vnet_subnet_id        = azurerm_subnet.aks.id
  enable_auto_scaling   = true
  min_count             = 0
  max_count             = var.aks_node_max_count
  node_count            = 2
  priority              = "Spot"     # Use Spot VMs for cost savings
  eviction_policy       = "Delete"
  spot_max_price        = -1         # Pay up to on-demand price

  node_labels = {
    "role"                                 = "app"
    "cloud"                                = "azure"
    "kubernetes.azure.com/scalesetpriority" = "spot"
  }

  node_taints = ["kubernetes.azure.com/scalesetpriority=spot:NoSchedule"]
}

# ─────────────────────────────────────────────
# AZURE SQL DATABASE
# ─────────────────────────────────────────────
resource "azurerm_mssql_server" "main" {
  name                         = "${var.project_name}-sql-${var.unique_suffix}"
  resource_group_name          = azurerm_resource_group.main.name
  location                     = azurerm_resource_group.main.location
  version                      = "12.0"
  administrator_login          = var.sql_admin_login
  administrator_login_password = var.sql_admin_password

  minimum_tls_version = "1.2"

  azuread_administrator {
    login_username = "AzureAD Admin"
    object_id      = data.azurerm_client_config.current.object_id
  }

  tags = { Name = "${var.project_name}-sql-server" }
}

data "azurerm_client_config" "current" {}

resource "azurerm_mssql_database" "main" {
  name         = var.db_name
  server_id    = azurerm_mssql_server.main.id
  collation    = "SQL_Latin1_General_CP1_CI_AS"
  license_type = "LicenseIncluded"
  sku_name     = var.azure_standby_mode ? "S1" : "S3"  # Scale up during failover
  max_size_gb  = 50
  zone_redundant = false  # Set true for premium SKUs

  short_term_retention_policy {
    retention_days           = 7
    backup_interval_in_hours = 12
  }

  long_term_retention_policy {
    weekly_retention  = "P4W"
    monthly_retention = "P12M"
    yearly_retention  = "P5Y"
    week_of_year      = 1
  }

  tags = { Name = "${var.project_name}-sql-db" }
}

# SQL Firewall — allow Azure services
resource "azurerm_mssql_firewall_rule" "azure_services" {
  name             = "AllowAzureServices"
  server_id        = azurerm_mssql_server.main.id
  start_ip_address = "0.0.0.0"
  end_ip_address   = "0.0.0.0"
}

# ─────────────────────────────────────────────
# AZURE BLOB STORAGE (Replicated from S3)
# ─────────────────────────────────────────────
resource "azurerm_storage_account" "main" {
  name                     = "${var.project_name}stor${var.unique_suffix}"
  resource_group_name      = azurerm_resource_group.main.name
  location                 = azurerm_resource_group.main.location
  account_tier             = "Standard"
  account_replication_type = "GRS"   # Geo-redundant storage

  min_tls_version                 = "TLS1_2"
  enable_https_traffic_only       = true
  allow_nested_items_to_be_public = false

  blob_properties {
    versioning_enabled = true

    delete_retention_policy {
      days = 7
    }

    container_delete_retention_policy {
      days = 7
    }
  }

  tags = { Name = "${var.project_name}-storage" }
}

resource "azurerm_storage_container" "replicated_data" {
  name                  = "replicated-data"
  storage_account_name  = azurerm_storage_account.main.name
  container_access_type = "private"
}

# ─────────────────────────────────────────────
# AZURE MONITOR & LOG ANALYTICS
# ─────────────────────────────────────────────
resource "azurerm_log_analytics_workspace" "main" {
  name                = "${var.project_name}-logs"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  sku                 = "PerGB2018"
  retention_in_days   = 30

  tags = { Name = "${var.project_name}-log-analytics" }
}

# Container Insights solution for AKS monitoring
resource "azurerm_log_analytics_solution" "container_insights" {
  solution_name         = "ContainerInsights"
  location              = azurerm_resource_group.main.location
  resource_group_name   = azurerm_resource_group.main.name
  workspace_resource_id = azurerm_log_analytics_workspace.main.id
  workspace_name        = azurerm_log_analytics_workspace.main.name

  plan {
    publisher = "Microsoft"
    product   = "OMSGallery/ContainerInsights"
  }
}

# Action Group for alerts
resource "azurerm_monitor_action_group" "main" {
  name                = "${var.project_name}-action-group"
  resource_group_name = azurerm_resource_group.main.name
  short_name          = "mcdr-alerts"

  email_receiver {
    name          = "DevOps Team"
    email_address = var.alert_email
  }
}

# AKS CPU alert
resource "azurerm_monitor_metric_alert" "aks_cpu" {
  name                = "${var.project_name}-aks-cpu-alert"
  resource_group_name = azurerm_resource_group.main.name
  scopes              = [azurerm_kubernetes_cluster.main.id]
  description         = "AKS cluster CPU usage is high"
  severity            = 2
  frequency           = "PT5M"
  window_size         = "PT15M"

  criteria {
    metric_namespace = "Microsoft.ContainerService/managedClusters"
    metric_name      = "node_cpu_usage_percentage"
    aggregation      = "Average"
    operator         = "GreaterThan"
    threshold        = 80
  }

  action {
    action_group_id = azurerm_monitor_action_group.main.id
  }
}

# Azure SQL DTU alert
resource "azurerm_monitor_metric_alert" "sql_dtu" {
  name                = "${var.project_name}-sql-dtu-alert"
  resource_group_name = azurerm_resource_group.main.name
  scopes              = [azurerm_mssql_database.main.id]
  description         = "Azure SQL DTU consumption is high"
  severity            = 2
  frequency           = "PT5M"
  window_size         = "PT15M"

  criteria {
    metric_namespace = "Microsoft.Sql/servers/databases"
    metric_name      = "dtu_consumption_percent"
    aggregation      = "Average"
    operator         = "GreaterThan"
    threshold        = 85
  }

  action {
    action_group_id = azurerm_monitor_action_group.main.id
  }
}

# ─────────────────────────────────────────────
# OUTPUTS
# ─────────────────────────────────────────────
output "resource_group_name"  { value = azurerm_resource_group.main.name }
output "aks_cluster_name"     { value = azurerm_kubernetes_cluster.main.name }
output "sql_server_fqdn"      { value = azurerm_mssql_server.main.fully_qualified_domain_name ; sensitive = true }
output "storage_account_name" { value = azurerm_storage_account.main.name }
output "log_analytics_id"     { value = azurerm_log_analytics_workspace.main.id }

# Load balancer IP — populated after AKS deploys a LoadBalancer service
# In production this would be retrieved from kubectl after service creation
output "load_balancer_ip" {
  value       = "0.0.0.0"  # Replace after kubectl apply creates the service
  description = "Set this to the Azure Load Balancer IP after deploying K8s services"
}
