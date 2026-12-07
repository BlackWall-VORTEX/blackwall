# 02 - Instalação do zero

## Objetivo
Subir a base do BlackWall em um novo cliente/ambiente mantendo a mesma topologia funcional.

## Pré-requisitos
- 1 host para k3s (equivalente ao `bw-k3s`).
- 1 host para automação (equivalente ao `bw-auto`) com acesso ao Proxmox.
- Proxmox funcional.
- Docker, kubectl, python3, git.

## Passo a passo
1. **Provisionar k3s** e validar `kubectl get nodes`.
2. Criar namespace:
   ```bash
   kubectl create namespace blackwall
   ```
3. Preparar deploy da API (`blackwall-api`) com container `api` na porta `8000`.
4. Preparar deploy do portal (`blackwall-portal`) com nginx e `NodePort 30080`.
5. Configurar proxy do portal `/api/` apontando para `blackwall-api:8000/`.
6. Garantir chave SSH para API acessar o runner:
   - caminho esperado: `/etc/bw-ssh/id_rsa`.
7. No host runner, instalar scripts em `/opt/blackwall/scripts`.
8. Criar estrutura cloud no runner:
   - `/opt/blackwall/aws`
   - `/opt/blackwall/azure`
   - `/opt/blackwall/esxi`
   - `/opt/blackwall/environments`

## Aplicação dos patches
- API/k3s: usar `scripts/k3s/01..10` conforme ordem em `README.md`.
- Runner: usar `scripts/auto/01..10`.
- Diagnóstico complementar: `scripts/diag/*`.

## Validações mínimas após instalação
- `GET /health` responde OK.
- `openapi.json` contém rotas de energia e `/limits`.
- Portal consegue chamar API via `/api/`.

## Nota operacional
A montagem deste repositório foi feita sem acesso SSH aos hosts reais. Execute os comandos acima no ambiente do cliente e registre evidências de execução (logs, screenshots, hashes de imagem).