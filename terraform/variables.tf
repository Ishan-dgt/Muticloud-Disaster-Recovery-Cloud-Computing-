# ============================================================
# Multi-Cloud DR System — Terraform Variable Definitions
# ============================================================

# ─────────────────────────────────────────────
# General Configuration
# ─────────────────────────────────────────────
variable "project_name" {
  description = "Name prefix used for all resources"
  type        = string
  default     = "mcdr"

  validation {
    condition     = length(var.project_name) <= 10 && can(regex("^[a-z0-9-]+$", var.project_name))
    error_message = "project_name must be lowercase alphanumeric and max 10 chars."
  }
}

variable "environment" {
  description = "Deployment environment (dev, staging, production)"
  type        = string
  default     = "production"

  validation {
    condition     = contains(["dev", "staging", "production"], var.environment)
    error_message = "environment must be one of: dev, staging, production."
  }
}

variable "domain_name" {
  description = "Primary domain name managed in Route 53 (e.g., yourdomain.com)"
  type        = string
  default     = "yourdomain.com"
}

variable "alert_email" {
  description = "Email address for CloudWatch/Azure Monitor alerts"
  type        = string
  default     = "devops@yourdomain.com"
}

# ─────────────────────────────────────────────
# AWS Configuration
# ─────────────────────────────────────────────
variable "aws_region" {
  description = "AWS region for primary deployment"
  type        = string
  default     = "us-east-1"
}

variable "aws_vpc_cidr" {
  description = "CIDR block for AWS VPC"
  type        = string
  default     = "10.0.0.0/16"
}

variable "aws_availability_zones" {
  description = "List of AWS availability zones"
  type        = list(string)
  default     = ["us-east-1a", "us-east-1b", "us-east-1c"]
}

variable "eks_node_instance_type" {
  description = "EC2 instance type for EKS worker nodes"
  type        = string
  default     = "t3.medium"
}

variable "eks_node_min_size" {
  description = "Minimum number of EKS worker nodes"
  type        = number
  default     = 2
}

variable "eks_node_max_size" {
  description = "Maximum number of EKS worker nodes"
  type        = number
  default     = 10
}

variable "eks_node_desired_size" {
  description = "Desired number of EKS worker nodes"
  type        = number
  default     = 3
}

variable "aws_db_instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.t3.medium"
}

# ─────────────────────────────────────────────
# Database Configuration (shared)
# ─────────────────────────────────────────────
variable "db_name" {
  description = "Database name"
  type        = string
  default     = "mcdr_db"
}

variable "db_username" {
  description = "Database master username"
  type        = string
  default     = "mcdr_admin"
  sensitive   = true
}

variable "db_password" {
  description = "Database master password (min 12 chars, must include numbers and special chars)"
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.db_password) >= 12
    error_message = "db_password must be at least 12 characters."
  }
}

# ─────────────────────────────────────────────
# Azure Configuration
# ─────────────────────────────────────────────
variable "azure_subscription_id" {
  description = "Azure subscription ID"
  type        = string
  sensitive   = true
}

variable "azure_location" {
  description = "Azure region for secondary (DR) deployment"
  type        = string
  default     = "East US"
}

variable "azure_vnet_cidr" {
  description = "CIDR block for Azure VNet"
  type        = string
  default     = "10.1.0.0/16"
}

variable "aks_node_vm_size" {
  description = "VM size for AKS worker nodes"
  type        = string
  default     = "Standard_D2s_v3"
}

variable "aks_node_min_count" {
  description = "Minimum number of AKS nodes (keep low for cost savings in standby)"
  type        = number
  default     = 1
}

variable "aks_node_max_count" {
  description = "Maximum number of AKS nodes"
  type        = number
  default     = 5
}

# ─────────────────────────────────────────────
# Cost Optimization Flags
# ─────────────────────────────────────────────
variable "use_spot_instances" {
  description = "Use Spot instances for EKS worker nodes (major cost savings)"
  type        = bool
  default     = true
}

variable "azure_standby_mode" {
  description = "Run Azure at minimal capacity when not active failover target"
  type        = bool
  default     = true
}
