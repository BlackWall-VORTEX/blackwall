variable "env_id" {
  type        = string
  description = "ID do ambiente"
}

variable "nodes" {
  type        = number
  description = "Quantidade de nós"
  default     = 3
}

variable "region" {
  type        = string
  description = "Rótulo do datacenter/cluster no vSphere"
}

variable "vsphere_user" {
  type        = string
  description = "Usuário do vSphere"
}

variable "vsphere_password" {
  type        = string
  description = "Senha do vSphere"
  sensitive   = true
}

variable "vsphere_server" {
  type        = string
  description = "Servidor vCenter/ESXi"
}

variable "template_name" {
  type        = string
  description = "Template base Linux"
}

variable "network_name" {
  type        = string
  description = "Nome da rede no vSphere"
}

variable "datastore" {
  type        = string
  description = "Datastore para as VMs"
}
