# Azure Module Variables
variable "project_name"          { type = string }
variable "environment"           { type = string }
variable "azure_location"        { type = string }
variable "resource_group_name"   { type = string }
variable "unique_suffix"         { type = string }
variable "vnet_cidr"             { type = string }
variable "aks_node_vm_size"      { type = string }
variable "aks_node_min_count"    { type = number }
variable "aks_node_max_count"    { type = number }
variable "sql_admin_login"       { type = string ; sensitive = true }
variable "sql_admin_password"    { type = string ; sensitive = true }
variable "db_name"               { type = string }
variable "alert_email"           { type = string }
variable "azure_standby_mode"    { type = bool   ; default = true }
