# AWS Module Variables
variable "project_name"            { type = string }
variable "environment"             { type = string }
variable "aws_region"              { type = string }
variable "unique_suffix"           { type = string }
variable "vpc_cidr"                { type = string }
variable "azs"                     { type = list(string) }
variable "eks_node_instance_type"  { type = string }
variable "eks_node_min_size"       { type = number }
variable "eks_node_max_size"       { type = number }
variable "eks_node_desired_size"   { type = number }
variable "db_instance_class"       { type = string }
variable "db_name"                 { type = string }
variable "db_username"             { type = string  ; sensitive = true }
variable "db_password"             { type = string  ; sensitive = true }
variable "domain_name"             { type = string }
variable "azure_failover_ip"       { type = string }
variable "alert_email"             { type = string }
variable "use_spot_instances"      { type = bool    ; default = true }
