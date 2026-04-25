# ============================================================
# Multi-Cloud DR System — Terraform Outputs
# ============================================================

# ─────────────────────────────────────────────
# AWS Outputs
# ─────────────────────────────────────────────
output "aws_vpc_id" {
  description = "ID of the AWS VPC"
  value       = module.aws.vpc_id
}

output "aws_eks_cluster_name" {
  description = "Name of the EKS cluster"
  value       = module.aws.eks_cluster_name
}

output "aws_eks_cluster_endpoint" {
  description = "EKS cluster API server endpoint"
  value       = module.aws.eks_cluster_endpoint
  sensitive   = true
}

output "aws_rds_endpoint" {
  description = "RDS PostgreSQL endpoint"
  value       = module.aws.rds_endpoint
  sensitive   = true
}

output "aws_alb_dns_name" {
  description = "DNS name of the Application Load Balancer"
  value       = module.aws.alb_dns_name
}

output "aws_route53_health_check_id" {
  description = "Route 53 health check ID for failover monitoring"
  value       = module.aws.route53_health_check_id
}

output "aws_cloudwatch_dashboard_url" {
  description = "CloudWatch dashboard URL"
  value       = "https://${var.aws_region}.console.aws.amazon.com/cloudwatch/home?region=${var.aws_region}#dashboards:name=MCDR-Dashboard"
}

output "aws_ecr_repository_url" {
  description = "ECR repository URL for container images"
  value       = module.aws.ecr_repository_url
}

# ─────────────────────────────────────────────
# Azure Outputs
# ─────────────────────────────────────────────
output "azure_resource_group" {
  description = "Azure Resource Group name"
  value       = module.azure.resource_group_name
}

output "azure_aks_cluster_name" {
  description = "AKS cluster name"
  value       = module.azure.aks_cluster_name
}

output "azure_sql_server_fqdn" {
  description = "Azure SQL server fully qualified domain name"
  value       = module.azure.sql_server_fqdn
  sensitive   = true
}

output "azure_load_balancer_ip" {
  description = "Azure Load Balancer public IP (failover target)"
  value       = module.azure.load_balancer_ip
}

output "azure_blob_storage_account" {
  description = "Azure Blob Storage account name"
  value       = module.azure.storage_account_name
}

# ─────────────────────────────────────────────
# DNS & Connectivity
# ─────────────────────────────────────────────
output "primary_api_url" {
  description = "Primary API endpoint (AWS)"
  value       = "https://api.${var.domain_name}"
}

output "failover_api_url" {
  description = "Failover API endpoint (Azure)"
  value       = "https://api-backup.${var.domain_name}"
}

output "health_check_url" {
  description = "Health check endpoint"
  value       = "https://api.${var.domain_name}/health"
}

# ─────────────────────────────────────────────
# kubectl Commands
# ─────────────────────────────────────────────
output "kubectl_aws_command" {
  description = "Command to configure kubectl for EKS"
  value       = "aws eks update-kubeconfig --region ${var.aws_region} --name ${module.aws.eks_cluster_name}"
}

output "kubectl_azure_command" {
  description = "Command to configure kubectl for AKS"
  value       = "az aks get-credentials --resource-group ${module.azure.resource_group_name} --name ${module.azure.aks_cluster_name}"
}

# ─────────────────────────────────────────────
# Summary
# ─────────────────────────────────────────────
output "deployment_summary" {
  description = "Human-readable deployment summary"
  value = <<-EOT
    ╔══════════════════════════════════════════════════════╗
    ║     MULTI-CLOUD DR SYSTEM — DEPLOYMENT COMPLETE     ║
    ╠══════════════════════════════════════════════════════╣
    ║  PRIMARY (AWS)                                       ║
    ║    Region : ${var.aws_region}                        ║
    ║    EKS    : ${module.aws.eks_cluster_name}           ║
    ║    ALB    : ${module.aws.alb_dns_name}               ║
    ╠══════════════════════════════════════════════════════╣
    ║  SECONDARY (Azure)                                   ║
    ║    Region : ${var.azure_location}                    ║
    ║    AKS    : ${module.azure.aks_cluster_name}         ║
    ║    LB IP  : ${module.azure.load_balancer_ip}         ║
    ╠══════════════════════════════════════════════════════╣
    ║  API URL  : https://api.${var.domain_name}           ║
    ║  Health   : https://api.${var.domain_name}/health    ║
    ╚══════════════════════════════════════════════════════╝
  EOT
}
