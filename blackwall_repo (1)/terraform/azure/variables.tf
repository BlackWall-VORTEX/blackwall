variable "env_id" {
  description = "ID do ambiente"
  type        = string
}

variable "nodes" {
  description = "Quantidade de nós"
  type        = number
  default     = 3
}

variable "region" {
  description = "Região Azure (ex.: brazilsouth, eastus)"
  type        = string
}

variable "admin_ssh_public_key" {
  description = "Chave pública SSH para login nas VMs"
  type        = string
}
