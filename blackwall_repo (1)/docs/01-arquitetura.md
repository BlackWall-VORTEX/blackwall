# 01 - Arquitetura

## Visão geral
O BlackWall organiza provisionamento de ambientes MongoDB Replica Set (3 nós) com rota principal no Proxmox e fallback/overflow para nuvem.

## Componentes
- **bw-k3s (10.20.40.10)**: hospeda API e portal no namespace `blackwall`.
- **blackwall-api**: deployment `blackwall-api`, container `api`, porta `8000`, `imagePullPolicy: Never`.
- **blackwall-portal**: deployment `blackwall-portal` (nginx), exposto em `NodePort 30080`, proxy `/api/` → `blackwall-api:8000/`.
- **bw-auto (10.20.40.102)**: runner principal em `/opt/blackwall/scripts/bw-runner` + scripts Python de overflow.
- **Proxmox (10.20.99.2)**: host principal dos nós.

## Cadeia de execução confirmada
A API **não** conversa direto com Proxmox. O fluxo correto é:

```mermaid
sequenceDiagram
  participant U as Usuário
  participant Portal as Portal (Nginx + script.js)
  participant API as API (blackwall-api)
  participant Auto as bw-auto (bw-runner)
  participant PVE as Proxmox

  U->>Portal: ação (criar/resize/energia)
  Portal->>API: chamada /api/*
  API->>Auto: SSH (ubuntu, chave /etc/bw-ssh/id_rsa)
  Auto->>PVE: comandos de infraestrutura
  PVE-->>Auto: resultado
  Auto-->>API: status JSON
  API-->>Portal: resposta final
```

## Caminhos relevantes
- Portal JS no pod: `/usr/share/nginx/html/script.js`
- Runner: `/opt/blackwall/scripts/bw-runner`
- Overflow AWS: `/opt/blackwall/scripts/aws_overflow.py`
- Multicloud (novo): `/opt/blackwall/scripts/cloud_overflow.py`
- Terraform:
  - AWS: `/opt/blackwall/aws`
  - Azure: `/opt/blackwall/azure`
  - ESXi: `/opt/blackwall/esxi`

## Rede e transferência operacional
Fluxo de arquivos confirmado quando necessário:
1. PC Windows → `scp` para `root@10.20.99.2:/tmp/`
2. Proxmox → VM destino com `scp /tmp/arquivo ubuntu@<vm>:~/...`

> O uso de `scp -J` foi reportado como falhando (`publickey denied`).

## Limitação desta réplica documental
Nesta VM de montagem do repositório não existe rota para os hosts do laboratório. Portanto, esta documentação descreve arquitetura e passos com base em artefatos reais, sem execução remota dos hosts.