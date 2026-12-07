# README_AUTO — Pacote bw-auto (shutdown/start/restart no bw-runner)

> Idioma: português  
> Estado: **arquivos gerados, não testados no host bw-auto nesta máquina**.

## Ordem de execução recomendada

1. `01_inspect_runner.sh` (🔍 somente leitura)
2. `02_patch_runner_energia.sh --dry-run` (⚠️ sem escrita; só diff)
3. `02_patch_runner_energia.sh --apply` (⚠️ aplica patch com backup)
4. `03_check_terraform.sh` (🔍 valida Terraform/plan sem aplicar)

## O que cada script faz

### 1) `01_inspect_runner.sh` (🔍)
- Imprime `sha256sum` e permissões do `/opt/blackwall/scripts/bw-runner`.
- Lista ações detectadas no dispatch (labels de `case` e pistas em `if`).
- Exibe blocos completos de `capacity` e `destroy`.
- Mostra evidências de como o runner descobre VMIDs (grep em `vmid/state/terraform/output`).
- Mostra versão do Terraform e ocorrências de provider `bpg/proxmox` nos arquivos.
- **Não escreve nada.**

### 2) `02_patch_runner_energia.sh` (⚠️)
- Modo padrão: `--dry-run` (gera e mostra diff; não altera arquivo).
- `--apply`:
  - cria backup com timestamp + `SHA256SUMS`;
  - injeta ações `shutdown`, `start` e `restart` em âncora única do dispatch;
  - usa API do Proxmox com o mesmo padrão de credenciais/TLS da lógica de `capacity`;
  - resolve VMIDs via Terraform output/state do ambiente (`/opt/blackwall/environments/<env_id>/`);
  - registra em `/opt/blackwall/logs/<env_id>.log`;
  - valida com `bash -n` e faz rollback automático se quebrar sintaxe.
- `--rollback`: restaura backup mais recente.

### 3) `03_check_terraform.sh` (🔍)
- Roda `terraform validate` no diretório de um ambiente existente.
- Roda `terraform plan -detailed-exitcode -lock=false` sem aplicar.
- Informa se plano está vazio (sem alterações) ou lista mudanças detectadas.
- **Não aplica nada.**

## Pontos de rollback

- Rollback automático no `--apply` se `bash -n` falhar após gravação.
- Rollback manual a qualquer momento:

```bash
./02_patch_runner_energia.sh --rollback
```

## Por que o Terraform não precisa mudar para shutdown/start/restart

`shutdown`, `start` e `restart` são ações de **runtime** de energia das VMs via API do Proxmox (`/status/shutdown`, `/status/start` e `/status/reboot`).  
Elas não alteram a topologia declarada (quantidade de VMs, disco, CPU, memória, rede, clone, etc.).  
Por isso, a expectativa é `terraform plan` vazio após essas operações.

## Tabela de ações do bw-runner (após patch)

| Ação | Finalidade |
|---|---|
| `apply` | Provisionar ambiente Proxmox |
| `destroy` | Destruir ambiente Proxmox |
| `capacity` | Ler capacidade do Proxmox |
| `apply-aws` | Provisionar overflow em AWS |
| `destroy-aws` | Destruir overflow em AWS |
| `shutdown` | Desligamento gracioso das VMs do ambiente (ACPI) |
| `start` | Ligar VMs do ambiente |
| `restart` | Reiniciar VMs (reboot se em execução; start se estavam paradas) |

## Comandos rápidos

```bash
cd /home/ubuntu/blackwall_v09_auto
chmod +x 01_inspect_runner.sh 02_patch_runner_energia.sh 03_check_terraform.sh

# opcional: fixar ambiente explicitamente (recomendado)
ENV_ID="bw-ef9319"
./01_inspect_runner.sh --env-id "$ENV_ID"
./02_patch_runner_energia.sh --dry-run
./02_patch_runner_energia.sh --apply
./03_check_terraform.sh --env-id "$ENV_ID"
```
