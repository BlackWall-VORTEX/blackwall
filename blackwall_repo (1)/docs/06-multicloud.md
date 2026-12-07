# 06 - Multicloud (Azure e ESXi)

## Escopo
Integração preparada para provisionamento via Terraform em Azure (`azurerm`) e ESXi/vSphere (`vsphere`).

## Origem dos esqueletos
Os arquivos em `terraform/azure/` e `terraform/esxi/` foram extraídos do script real:
- `scripts/auto/10_patch_runner_multicloud.sh`

## Arquivos gerados por provider
- `main.tf`
- `variables.tf`
- `outputs.tf`
- `terraform.tfvars.example`
- `README.md`

## O que preencher antes de uso
### Azure
- `region`
- `admin_ssh_public_key`
- Ajustes de tamanho de VM/rede conforme política do cliente

### ESXi/vSphere
- `vsphere_user`
- `vsphere_password`
- `vsphere_server`
- `template_name`
- `network_name`
- `datastore`

## Limitações conhecidas
- Esqueletos são base funcional inicial; podem exigir ajustes para o template Linux real.
- Sem execução de `terraform apply` nesta VM (sem acesso ao ambiente alvo).

## Validação recomendada no ambiente real
```bash
terraform init
terraform validate
terraform plan
```
