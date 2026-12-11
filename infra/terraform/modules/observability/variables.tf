variable "resource_group_name" {
  description = "UMBRA resource group."
  type        = string
}

variable "location" {
  description = "Azure region."
  type        = string
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

variable "application_insights_id" {
  description = "Application Insights resource the dispatcher reports to."
  type        = string
}

variable "display_name" {
  description = "Workbook display name."
  type        = string
  default     = "UMBRA – Shadow traffic"
}
