# BlackWall Repo (replicação do zero)

> Repositório consolidado para replicar o projeto **BlackWall** em outro ambiente, com scripts reais, documentação operacional e esqueletos Terraform.

## Licença
Este repositório usa a licença **MIT** (arquivo `LICENSE`).

## O que é o projeto
O BlackWall é um portal que provisiona ambientes MongoDB Replica Set (3 nós), priorizando **Proxmox** e com **overflow para AWS** quando necessário. Há integração preparada para **Azure** e **VMware ESXi**.

## Aviso importante sobre validação
- Esta VM de trabalho **não possui rota/SSH para os hosts do laboratório**.
- Portanto, este repositório foi montado com base em arquivos reais já existentes e validações locais de consistência.
- Tudo que envolver execução em `bw-k3s`, `bw-auto`, Proxmox e nuvens deve ser executado pelo operador no ambiente real.

## Diagrama (alto nível)
```mermaid
flowchart LR
  U[Usuário no Portal] --> P[blackwall-portal\nNodePort 30080\nNginx + script.js]
  P -->|/api/*| A[blackwall-api\nK3s Deployment\nporta 8000]
  A -->|SSH com chave /etc/bw-ssh/id_rsa| R[bw-auto 10.20.40.102\n/opt/blackwall/scripts/bw-runner]
  R -->|provisiona primário| X[Proxmox 10.20.99.2]
  R -->|overflow| W[AWS]
  R -->|integração preparada| Z[Azure / ESXi]
```

## Componentes e endereços confirmados
| Componente | Endereço | Papel |
|---|---|---|
| bw-k3s | 10.20.40.10 | Cluster Kubernetes (`namespace=blackwall`) |
| blackwall-api | Deployment `blackwall-api` | API principal (container `api`, porta 8000) |
| blackwall-portal | Deployment `blackwall-portal` | Frontend Nginx (`NodePort 30080`) |
| bw-auto | 10.20.40.102 | Runner/automação (`/opt/blackwall/scripts`) |
| Proxmox | 10.20.99.2 | Hypervisor primário |

## Estrutura deste repositório
- `docs/`: documentação completa de arquitetura, instalação, API, runbook, histórico e checklist de replicação.
- `scripts/k3s/`: scripts reais do ciclo da API/portal no k3s.
- `scripts/auto/`: scripts reais do runner e overflow.
- `scripts/diag/`: scripts e notas de diagnóstico.
- `terraform/aws/`: base para AWS (quando disponível no ambiente de origem).
- `terraform/azure/` e `terraform/esxi/`: esqueletos extraídos de `10_patch_runner_multicloud.sh`.
- `referencia/`: materiais originais de referência (md/docx/pdf/py/sh).

## Pré-requisitos para replicação
1. Linux com `bash`, `python3`, `git`.
2. Kubernetes (k3s) disponível e `kubectl` funcional.
3. Docker/Build de imagem para API.
4. Host runner (bw-auto equivalente) com acesso SSH ao Proxmox.
5. Credenciais cloud (AWS Academy, Azure, ESXi/vSphere) configuradas no host runner.
6. Chave SSH de acesso API→runner em `/etc/bw-ssh/id_rsa` no pod/host da API.

## Ordem recomendada de execução (numerada)
1. Ler `docs/10-replicar.md` (checklist mestre).
2. Preparar infraestrutura base (`docs/02-instalacao.md`).
3. Aplicar scripts de inspeção e patch da API (`scripts/k3s/01..09`).
4. Build/rollout (`scripts/k3s/03_build_rollout_v09.sh`).
5. Ajustes do portal e RouteLLM (`scripts/k3s/10_portal_routellm.sh`).
6. Aplicar patch do runner (`scripts/auto/02_patch_runner_energia.sh` e `10_patch_runner_multicloud.sh`).
7. Validar diagnósticos (`scripts/diag/diagnostico_resize.sh`, `scripts/k3s/05_diag_permissoes.sh`).
8. Executar testes de overflow (`scripts/auto/09_test_overflow_aws.sh`) no ambiente real.

## Como validar cada etapa (resumo)
- API: `/health` e `openapi.json` com rotas `/limits`, `/shutdown`, `/start`, `/restart`.
- Portal: operações de energia e resize funcionando sem erro de body.
- Runner: `bw-runner` com ações capacity/energia e caminhos multicloud preparados.
- Auditoria/permissões: dono OU admin para energia/hardware; admin-only para bloqueio/usuários/`environment_limit`.

## O que ainda não foi validado em runtime
- Overflow AWS fim a fim nesta VM (script pronto, execução depende do laboratório).
- Fluxos Azure e ESXi (esqueletos e parâmetros prontos; sem execução real).
- Integração RouteLLM no portal em produção (script pronto; não executado aqui).

## Procedimento de backup (fora do git)
Backups operacionais ficam em `/home/ubuntu/blackwall_api_backups/` no ambiente de operação. **Não versionar backups** neste repositório.
