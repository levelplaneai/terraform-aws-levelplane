variable "levelplane" {
  description = "The root module's outputs: levelplane = module.levelplane."
  type = object({
    install = any
  })
}

variable "values" {
  description = "Your own values for the levelplane chart, as YAML documents, after the module's: values = [file(\"values.yaml\")]. The chart's README lists them."
  type        = list(string)
  default     = []
}

variable "chart_registry" {
  description = "An OCI registry with a copy of the three charts (levelplane, external-secrets, aws-load-balancer-controller), such as oci://<account>.dkr.ecr.<region>.amazonaws.com/charts. An air-gapped install needs it. Null: their public repositories."
  type        = string
  default     = null

  validation {
    condition     = var.chart_registry == null || startswith(coalesce(var.chart_registry, "-"), "oci://")
    error_message = "chart_registry starts with oci://."
  }
}

variable "chart_version" {
  description = "The levelplane chart's version. Null: the module's own, which is the one to use."
  type        = string
  default     = null
}
