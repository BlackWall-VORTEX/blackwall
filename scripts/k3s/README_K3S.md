# Pacote bw-k3s — Rotas de energia (`shutdown`, `start` e `restart`) API BlackWall

> Idioma: português  
> Escopo: scripts para execução **na bw-k3s** (10.20.40.10), com segurança operacional e rollback.

## Ordem exata de execução

1. **Inspecionar estado real (somente leitura):**
   ```bash
   bash 01_inspect_api.sh
   ```
2. **Simular patch da API (sem escrever):**
   ```bash
   bash 02_patch_api_v09.sh --dry-run
   ```
3. **Aplicar patch da API (escrita):**
   ```bash
   bash 02_patch_api_v09.sh --apply
   ```
4. **Build + rollout da imagem v0.9 (escrita):**
   ```bash
   bash 03_build_rollout_v09.sh
   ```

## O que cada script altera

### `01_inspect_api.sh` (🔍 somente leitura)
- Não altera nada.
- Imprime hashes, assinaturas reais, endpoints de referência (limits e delete), Dockerfile, estrutura de build e imagem atual do deployment.

### `02_patch_api_v09.sh` (⚠️ escrita controlada)
- **Padrão é dry-run** (não grava).
- Com `--apply`:
  - detecta automaticamente o diretório-fonte (`/opt/blackwall/api-v08/app` ou `/home/ubuntu/blackwall-api-build-0.8/app`);
  - cria backup com timestamp em `<app>/backups/api-v09-power-<timestamp>/`;
  - gera `SHA256SUMS` do backup;
  - aplica patch em `main.py` e `runner.py` por âncoras únicas;
  - executa `python3 -m py_compile`;
  - se compilação falhar, restaura backup automaticamente.
- Com `--rollback`:
  - restaura o backup mais recente de `main.py`, `runner.py`, `database.py`;
  - recompila para validar restauração.

### `03_build_rollout_v09.sh` (⚠️ escrita controlada)
- Copia fontes corrigidos para `/home/ubuntu/blackwall-api-build-0.9/app/`.
- Constrói imagem `blackwall-api:0.9-<timestamp>`.
- Importa no containerd do k3s (`sudo k3s ctr images import`).
- Atualiza deployment com `kubectl set image`.
- Espera rollout e valida:
  - `GET /health`;
  - presença das rotas de energia no `openapi.json`.
- Registra imagem anterior em `/home/ubuntu/blackwall-api-build-0.9/_meta/previous_image.txt`.
- Com `--rollback`, volta para a imagem anterior registrada e valida `/health`.

## Pontos de rollback

1. **Rollback de código da API:**
   ```bash
   bash 02_patch_api_v09.sh --rollback
   ```
2. **Rollback de imagem/deployment:**
   ```bash
   bash 03_build_rollout_v09.sh --rollback
   ```

## Tabela de rotas esperadas ao final

| Método | Rota | Situação esperada |
|---|---|---|
| POST | `/environments/{env_id}/shutdown` | nova rota presente no OpenAPI |
| POST | `/environments/{env_id}/start` | nova rota presente no OpenAPI |
| POST | `/environments/{env_id}/restart` | nova rota presente no OpenAPI |
| PATCH | `/environments/{env_id}/limits` | preservada |
| DELETE | `/environments/{env_id}` | preservada |

## Restrições aplicadas no pacote

- Sem `crictl rmi --prune`.
- Sem alteração de rede/pfSense/switch.
- Sem impressão de segredos.
- Sem suposições rígidas de assinatura: o patch usa validações e falha de forma segura se âncoras não forem únicas.

## Ressalva importante

Este pacote foi **escrito** para execução na bw-k3s, mas **não foi testado no host do laboratório nesta VM** (sem acesso SSH/rota a 10.20.40.10 a partir deste ambiente).
