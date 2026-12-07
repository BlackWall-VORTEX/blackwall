# BlackWall — Pacote de melhorias (API v0.9, resize, Azure, ESXi)

> Os arquivos foram **escritos, mas não testados nos hosts**. Aplique uma etapa por vez, sempre com backup.
> 🔍 = só leitura · ⚠️ = escrita

## Conteúdo
| Pasta | O que é | Destino |
|---|---|---|
| `1_api_v09/` | `runner_py_additions.py` (capacity síncrono + stubs Azure/ESXi/resize AWS) e `main_py_changes.py` (novo `decide_provider` com capacidade real, providers `azure`/`vmware`, auditoria do overflow) | `/opt/blackwall/api-v08/app/` → build v0.9 |
| `2_resize/` | `main_py_resize.py` (endpoint `POST /environments/{env_id}/resize`) e `bw_runner_resize_patch.sh` (ação `resize` no bw-runner) | API e bw-auto |
| `3_azure/terraform/` | Terraform azurerm: RG, VNet, NSG e 3 VMs Ubuntu 24.04 | bw-auto `/opt/blackwall/azure` |
| `4_esxi/terraform/` | Terraform vsphere: 3 VMs clonadas de um template, com IP estático | bw-auto `/opt/blackwall/esxi` |

## Ajustes obrigatórios antes de aplicar
1. Em `runner_py_additions.py`, troque `BW_SSH_KEY`, `BW_SSH_USER` e `BW_AUTO_HOST` pelos nomes de variáveis que o `runner.py` real usa.
2. Em `main_py_resize.py`, adapte `Depends(get_db)` e `next(get_db())` ao padrão real de `app/database.py`.
3. No `bw_runner_resize_patch.sh`, confirme que o Terraform do Proxmox usa `vcpu_count`, `memory_mb` e `disk_gb`. Esses são os nomes que o runner já passa.
4. O resize na AWS precisa da opção `--instance-type` no `aws_overflow.py`, que ainda não existe. Até lá, o ramo AWS do resize retorna erro controlado.
5. Disco: o resize só aumenta o tamanho. O Proxmox e a Azure não reduzem disco.

## Ordem de aplicação
1. 🔍 Faça backup da API e registre o SHA256: `sudo cp -a /opt/blackwall/api-v08 /opt/blackwall/api-v08.bak-$(date +%F) && sha256sum /opt/blackwall/api-v08/app/*.py`
2. ⚠️ Aplique as mudanças de `1_api_v09` no `runner.py` e no `main.py`, depois rode `python3 -m py_compile app/main.py app/runner.py`.
3. ⚠️ Aplique `2_resize/main_py_resize.py` no `main.py` e compile de novo.
4. ⚠️ Faça o build da imagem `blackwall-api:0.9-<data>` pelo mesmo processo da v0.8 (arquivos em `app/`), importe no k3s e atualize o deployment. **Não rode `crictl rmi --prune`.**
5. 🔍 Valide `curl /health` e um provision de teste no Proxmox.
6. ⚠️ Na bw-auto: `sudo bash bw_runner_resize_patch.sh`. O script faz backup e roda `bash -n` ao final.
7. Azure e ESXi ficam prontos para ativar quando houver um cliente:
   - Azure: `export ARM_CLIENT_ID=*** ARM_CLIENT_SECRET=*** ARM_TENANT_ID=*** ARM_SUBSCRIPTION_ID=***`, depois `cd /opt/blackwall/azure && terraform init && terraform plan -var env_id=teste -var "ssh_public_key=$(cat ~/.ssh/id_ed25519.pub)"`
   - ESXi: `export VSPHERE_SERVER=*** VSPHERE_USER=*** VSPHERE_PASSWORD=***`, preencha `terraform.tfvars` (datacenter, datastore, rede, template, IPs) e rode `terraform init && terraform plan -var env_id=teste`
   - Depois disso, implemente os stubs `run_bw_runner_azure` e `run_bw_runner_esxi`, que hoje lançam `NotImplementedError`, e adicione as ações `apply-azure|destroy-azure|apply-esxi|destroy-esxi` no bw-runner, seguindo o padrão de `apply-aws`. O inventário Ansible vem de `terraform output -json node_ips`.

## Rollback
⚠️ `kubectl -n blackwall set image deploy/blackwall-api api=blackwall-api:0.8-20261119-112643`. No runner, restaure o backup `.bak` que o patch cria.
