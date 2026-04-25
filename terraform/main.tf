# ============================================================
# Multi-Cloud DR System — Root Terraform Configuration
# Orchestrates AWS + Azure infrastructure modules
# ============================================================

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.80"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.23"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.11"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.5"
    }
  }

  # Remote state stored in S3 (create bucket first)
  backend "s3" {
    bucket         = "mcdr-terraform-state"
    key            = "global/terraform.tfstate"
    region         = "us-east-1"
    encrypt        = true
    dynamodb_table = "mcdr-terraform-locks"
  }
}

# ─────────────────────────────────────────────
# AWS Provider
# ─────────────────────────────────────────────
provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "Multi-Cloud-DR"
      Environment = var.environment
      ManagedBy   = "Terraform"
      Owner       = "DevOps-Team"
    }
  }
}

# ─────────────────────────────────────────────
# Azure Provider
# ─────────────────────────────────────────────
provider "azurerm" {
  features {
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
    key_vault {
      purge_soft_delete_on_destroy    = true
      recover_soft_deleted_key_vaults = true
    }
  }
  subscription_id = var.azure_subscription_id
}

# ─────────────────────────────────────────────
# Random suffix for globally unique names
# ─────────────────────────────────────────────
resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
}

# ─────────────────────────────────────────────
# AWS Module (Primary Environment)
# ─────────────────────────────────────────────
module "aws" {
  source = "./aws"

  # General
  project_name    = var.project_name
  environment     = var.environment
  aws_region      = var.aws_region
  unique_suffix   = random_string.suffix.result

  # Networking
  vpc_cidr        = var.aws_vpc_cidr
  azs             = var.aws_availability_zones

  # Compute
  eks_node_instance_type      = var.eks_node_instance_type
  eks_node_min_size           = var.eks_node_min_size
  eks_node_max_size           = var.eks_node_max_size
  eks_node_desired_size       = var.eks_node_desired_size

  # Database
  db_instance_class           = var.aws_db_instance_class
  db_name                     = var.db_name
  db_username                 = var.db_username
  db_password                 = var.db_password

  # DNS
  domain_name                 = var.domain_name
  azure_failover_ip           = module.azure.load_balancer_ip

  # Alerting
  alert_email                 = var.alert_email
}

# ─────────────────────────────────────────────
# Azure Module (Secondary / DR Environment)
# ─────────────────────────────────────────────
module "azure" {
  source = "./azure"

  # General
  project_name            = var.project_name
  environment             = var.environment
  azure_location          = var.azure_location
  resource_group_name     = "${var.project_name}-rg-${var.environment}"
  unique_suffix           = random_string.suffix.result

  # Networking
  vnet_cidr               = var.azure_vnet_cidr

  # Compute
  aks_node_vm_size        = var.aks_node_vm_size
  aks_node_min_count      = var.aks_node_min_count
  aks_node_max_count      = var.aks_node_max_count

  # Database
  sql_admin_login         = var.db_username
  sql_admin_password      = var.db_password
  db_name                 = var.db_name

  # Alerting
  alert_email             = var.alert_email
}
