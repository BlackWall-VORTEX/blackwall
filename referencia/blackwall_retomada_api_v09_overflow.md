# Blackwall — Retomada técnica da migração de overflow por capacidade (API v0.9)

**Idioma de trabalho:** português.  
**Data da sessão indicada pelos outputs:** 23/11/2026.  
**Objetivo:** entregar contexto verificável para outro chat/operador continuar a mudança com segurança, sem supor que a migração foi concluída.

## 1. Estado atual em uma frase

A API v0.8 permanece intacta: `main.py`, `runner.py` e `database.py` atuais foram comparados com o backup e são idênticos. O comando `capacity` do `bw-runner` funciona e retorna métricas JSON válidas no caminho de sucesso. A migração v0.9 **não foi aplicada**, e o script existente `api-v09-capacity.sh` é incompatível com o código e com a estrutura de build confirmados; não executá-lo novamente.

## 2. Regras de operação e segurança

1. Responder sempre em português, com **uma instrução/comando por vez**, aguardando a saída antes de avançar.
2. Marcar comandos como **SÓ LEITURA** ou **ESCRITA/DESTRUTIVO**. Para escrita/rollout, explicar backup e reversão antes do comando.
3. Validar a lógica a partir do conteúdo real dos arquivos e saídas fornecidas; não usar heurísticas estruturais ou substituições por regex sem conferir contexto.
4. Nunca pedir, imprimir ou incluir chaves privadas, senhas, tokens AWS, `.env` com valores ou outros segredos. Mascarar com `***` se aparecerem.
5. Não mexer na rede, pfSense ou switch sem autorização da Frente 3. Não colocar VMs em vmbr0/vmbr1.
6. Não executar `crictl rmi --prune`. As imagens são locais e `imagePullPolicy: Never`; apagar imagens pode comprometer recuperação.
7. Preservar contratos existentes da API (`/provision`, `/provision/{env_id}`, `/environments`, `/destroy` e demais rotas).
8. Não fazer rollout até concluir revisão do patch, cópia do código para a estrutura `app/`, validação sintática/testes locais e confirmar rollback viável.

## 3. Infraestrutura e caminhos confirmados

- Proxmox: `10.20.99.2`.
- `bw-auto`: `10.20.40.102`, usuário operacional `ubuntu`; orquestrador. `capacity` disponível em `/opt/blackwall/scripts/bw-runner`.
- `bw-k3s`: `10.20.40.103`, usuário `ubuntu`; API em v0.8, k3s. Usar `sudo` conforme necessário para `kubectl`; confirmar contexto/permissões antes de comandos administrativos.
- Código-fonte em `bw-k3s`: `/opt/blackwall/api-v08/{main.py,runner.py,database.py}`.
- Backup verificado: `/opt/blackwall/api-v08/backups/api-v08-20261123-131540`, com `SHA256SUMS`.
- Build v0.8: `/home/ubuntu/blackwall-api-build-0.8/`; a fonte relevante para a imagem está na subpasta `app/`, não na raiz. A inspeção anterior confirmou que futuros arquivos alterados precisam estar em `app/` para serem incorporados pelo Dockerfile.
- Nome de namespace/deployment/container observado: namespace `blackwall`, Deployment `blackwall-api`, container `api`.
- Imagem corrente confirmada por `kubectl`: `docker.io/library/blackwall-api:0.8-20261119-112643`.
- Não foi confirmado nesta sessão o estado atual de PVC/DB, tag de imagem anterior de rollback, manifests completos, ou snapshot recente das VMs.

## 4. Integridade e eventos ocorridos

### Backup
O usuário executou:

```text
cd /opt/blackwall/api-v08/backups/api-v08-20261123-131540 && sha256sum -c SHA256SUMS
main.py: OK
runner.py: OK
database.py: OK
```

Depois comparou arquivos em uso com backup:

```text
main.py: IGUAL AO BACKUP
runner.py: IGUAL AO BACKUP
database.py: IGUAL AO BACKUP
```

Portanto, até essa verificação, os arquivos ativos eram idênticos ao backup. Não inferir que qualquer alteração posterior ocorreu: nenhum comando de escrita nos arquivos da API foi executado depois disso no contexto disponível.

### Tentativa de transferência do script
- `scp` falhou com `Permission denied (publickey)`; não repetir supondo que a chave está configurada.
- Houve um erro inicial local de caminho: `/tmp/api-v09-capacity.sh` não existia na máquina de onde o `scp` foi tentado.
- Foi obtido o script na `bw-k3s` em outra tentativa e checksum apresentado como `0104503475118734e5629b4cc92cc335d06e47094bd6204b7d5e5baaae99bf46`.
- Mais tarde, `curl` para o URL antigo retornou 404; não usar esse URL.
- A conversa registra que o script executado parou no passo 2, antes das chamadas `write_text`, primeiro porque não encontrava import `runner`, depois, após hotfix só no `/tmp/api-v09-capacity.sh`, porque não encontrou assinatura `decide_provider(payload: dict)`. Isso indica que as duas execuções falharam antes de aplicar alterações, e a comparação com backup confirmou que os arquivos continuavam iguais.
- Foi reportada uma transferência alternativa de arquivos via URL temporária, com respostas `RECEBIDO` para `main.py`, `runner.py`, `database.py`, `sync-api-08.sh`, `Dockerfile`, `build08-ls.txt` e `pod-ls.txt`. Esses arquivos não foram inspecionados neste chat; não sabemos se o link ainda existe nem devemos presumir conteúdo. Não publicar novamente URL/token temporário.

## 5. Código e contratos observados

### `main.py`: imports e estrutura
Imports observados:

```python
from app.database import init_db, get_db
from app.auth import (
    verify_password, hash_password, create_access_token,
    get_current_user, require_admin, COOKIE_NAME
)
from app.runner import run_bw_runner, run_bw_runner_aws, call_assistant
```

A API roda em FastAPI. `ProvisionRequest` usa Pydantic e `provider` limitado a `Literal["proxmox", "aws"]`; campos `vcpu`, `memory_gb`, `nodes`, `disk_gb`, `region` têm validação. Preservar esse contrato e validar compatibilidade do sizing com os três nós.

### Auditoria
Função real:

```python
def log_audit(actor_id: Optional[str], action: str, res_type: str, res_id: str, details: dict):
```

Ela usa `get_db()`, insere em `audit_logs` e captura exceções. Todo novo evento deve chamar os cinco argumentos na ordem correta.

### Migrações
Há handlers de startup:
- `_migrate_db_v04()` adiciona `vcpu`, `memory_gb`, `disk_gb` com `ALTER TABLE` individual e exceção ignorada se a coluna já existe.
- `_migrate_db_v08()` adiciona `provider`, `region`, `instance_ids_json` do mesmo modo.

Saída examinada: `/health` existe em `main.py`; `on_startup()` chama `init_db()`. A migração v0.9 deverá seguir o mecanismo real do app e ser idempotente; não usar o script antigo que mistura padrões de conexão/nomes não confirmados.

### Decisão de provedor atual
A função existente é:

```python
def decide_provider(provider: str, region: str, vcpu: int, memory_gb: int) -> tuple:
    """Pedido explicito vence; acima do teto do Proxmox vai para AWS."""
    if provider == "aws":
        return "aws", region
    if vcpu > PROXMOX_MAX_VCPU or memory_gb > PROXMOX_MAX_MEM_GB:
        return "aws", region
    return "proxmox", ""
```

Constantes atuais:

```python
PROXMOX_MAX_VCPU = int(os.getenv("BW_PROXMOX_MAX_VCPU", "48"))
PROXMOX_MAX_MEM_GB = int(os.getenv("BW_PROXMOX_MAX_MEM_GB", "96"))
```

Endpoint chama atualmente:

```python
provider, region = decide_provider(req.provider, req.region, req.vcpu, req.memory_gb)
```

Se a assinatura mudar para incluir motivo de overflow, atualizar todos os usos com base em busca exaustiva do código e cobrir testes. Não supor uma versão `decide_provider(payload)`.

### Provisionamento em background
`task_provision_environment(...)`:
- valida `nodes == 3`, `vcpu % 3 == 0` e `memory_gb % 3 == 0`;
- calcula sizing por nó;
- para AWS chama `run_bw_runner_aws("apply-aws", env_id, nodes, region)`;
- espera `node_ips`, salva status, provider, region, IPs, `instance_ids_json`, connection string e auditoria;
- para Proxmox chama `run_bw_runner("apply", ...)`, espera primary, salva estado e auditoria;
- captura erro, marca `failed` e registra auditoria.

O endpoint `/provision`:
- verifica `environment_limit`;
- mapeia redes `10.20.10.0/24` -> VLAN 10, `10.20.20.0/24` -> 20, `10.20.30.0/24` -> 30 (há fallback atual para 10; não alterar silenciosamente sem decisão);
- cria `env_id` `bw-` + seis caracteres hex;
- decide provider;
- insere status `provisioning` e sizing/provider/region;
- chama `log_audit(user_id, action, type, id, details)`;
- agenda `task_provision_environment` e devolve 202 com `id`, `name`, `status`, `provider`, `region`, `poll_url`.

Trecho real do endpoint (resumido fielmente) foi fornecido pelo usuário; solicitar novamente apenas se necessário conferir linhas mais atuais.

## 6. `capacity` confirmado
Na `bw-auto`, o usuário executou:

```text
/opt/blackwall/scripts/bw-runner capacity
{"ok":true,"source":"api","node":"PROX","cpu_total":8,"cpu_used":0,"cpu_free":8,"mem_total_mb":15548,"mem_used_mb":7895,"mem_free_mb":7653,"disk_free_gb":196}
```

Isso confirma o caminho feliz do comando naquele instante. Não prova comportamento de erro, autenticação SSH a partir do pod/API, estado de capacidade em cada chamada, nem confiabilidade/latência em falhas. O arquivo anexado `bw-runner-capacity.sh` contém uma edição/report de erro suspeita nas aspas de JSON; precisa ser inspecionado no contexto/fonte atual antes de editar ou afirmar que continua defeituoso. Não confundir saída observada válida com saída de erro não testada.

## 7. Script de migração existente: não executar
Arquivo anexado `api-v09-capacity.sh`, também copiado para `/tmp/api-v09-capacity.sh` na máquina segundo outputs. SHA reportado: `0104503475118734e5629b4cc92cc335d06e47094bd6204b7d5e5baaae99bf46`.

Falhas/incompatibilidades demonstradas:
1. Procura `from runner import ...`; fonte real tem `from app.runner import ...`.
2. Procura/substitui `def decide_provider(payload: dict)`; fonte real tem quatro argumentos e retorna dois valores.
3. Assume interfaces como `db_conn`, colunas/tabela e assinatura de `log_audit` que não correspondem ao código observado.
4. A lógica de `patch_db` procura âncora `instance_ids_json TEXT` sem prova que ela esteja no arquivo ou no schema correto.
5. A geração de build escreve `main.py`, `runner.py`, `database.py` na raiz de `BUILD_DIR`, embora o build usa subpasta `app/`.
6. `rm -rf "$BUILD_DIR"` é destrutivo para esse diretório e não deve ser reaproveitado sem validar conteúdo/backup; o comportamento de rollback só é armado no passo 8, não protege alterações anteriores nos arquivos fonte.
7. `ensure_import_line` e substituições aplicam heurísticas frágeis sem validar contexto semântico.
8. Endpoints de notificação do script usam `Depends(require_admin)` e acesso a DB cujo padrão não corresponde ao `get_db()` observado; query/colunas podem quebrar.
9. O script faz patch de arquivos fonte em produção antes de compilação; em caso de falha posterior, não restaura automaticamente as fontes.

O script deve ser considerado material de referência não confiável/incompatível, não uma migração pronta. Não rodar novamente, mesmo com hotfix simples ao import.

## 8. Arquivos fornecidos/anexados que podem conter contexto adicional

O usuário disponibilizou ao longo da conversa:
- `api-v09-capacity.sh`
- `bw-runner-capacity.sh`
- `aws_overflow.py` (incluindo cópias idênticas)
- `aplicar_api_v07_names.sh`
- `blackwall_continuacao_passo3_aws.md`
- `blackwall_aws_etapa2_cli_e_credenciais.md`
- `blackwall_aws_etapa1_inventario.md`
- `blackwall_arquitetura.md`
- `runner_patch.md`
- `blackwall_guia_completo_apresentacao (1).md`
- saídas de terminal e documentação de rede em PDF.

Foi inspecionado nesta conversa `blackwall_continuacao_passo3_aws.md`; ele é um guia histórico da v0.7, datado 11/11/2026, sobre levantamento inicial AWS. Ele contém comandos/estado antigo que não devem ser tratados como atual sem verificação. Também foi inspecionado `aws_overflow.py`: é uma CLI Terraform para operações de AWS com validação de sessão AWS Academy; não foi executado nem se confirmou seu estado atual no host.

## 9. Estado operacional do pedido

O objetivo solicitado pelo usuário é aplicar suporte à decisão de overflow por capacidade para API v0.9, atualizar anotação/auditoria/schema conforme necessário e construir/validar imagem sem quebrar a API atual. O usuário pediu extrema cautela, uma instrução por vez, em português, e informou que não consegue usar Abacus AI Agent por falta de créditos. Já foi feito um redirecionamento, mas o usuário pediu explicitamente continuar pelo chat. A resposta adequada é continuar com passos pequenos e seguros se possível, sem alegar acesso remoto. Este chat não tem sessão SSH nem executa comandos nos hosts; só pode analisar saídas fornecidas e escrever instruções/scripts para o usuário executar.

## 10. Próximo passo recomendado (somente leitura)

Antes de qualquer patch, reunir as informações mínimas faltantes com **um comando de cada vez** e verificar conteúdo real, não confiar no script antigo:

1. Obter Dockerfile e listagem da estrutura real do build v0.8 (sem despejar segredos): `sed -n '1,160p' /home/ubuntu/blackwall-api-build-0.8/Dockerfile; find /home/ubuntu/blackwall-api-build-0.8 -maxdepth 2 -type f -printf '%P\n' | sort`.
2. Verificar fonte build atual versus `/opt/blackwall/api-v08` (`cmp` dos `main.py`, `runner.py`, `database.py` entre `/app` build e API) e determinar qual é autoridade/fonte de release.
3. Inspecionar em somente leitura `database.py`, schema CREATE TABLE e `runner.py` completo (especialmente `run_bw_runner_aws` e SSH). Confirmar dependências disponíveis para testar (`pytest`, etc.) sem imprimir ambiente/secrets.
4. Inspecionar o script `bw-runner` em torno do handler `capacity` na `bw-auto` (mascarar/evitar segredos) e confirmar formato tanto sucesso quanto erro por revisão estática; não forçar erro de produção.
5. Determinar regra desejada de overflow: pedido explícito AWS sempre vence; Proxmox se capacidade disponível após reservas cobre vCPU e memória; senão AWS. Definir comportamento de falha do probe (fail-open/fail-closed/static fallback) com usuário; o script antigo escolhe fallback estático, mas isso é apenas uma proposta e não decisão aprovada.
6. Confirmar se o overflow deve gerar apenas audit log ou também endpoint de notificações; não adicionar endpoint/schema não solicitado sem validar produto/consumidores.
7. Construir uma proposta de patch baseada nos arquivos reais, com diff visível, aplicá-la primeiro em cópia temporária/de staging, executar `py_compile` e testes unitários sem tocar nos arquivos de produção.
8. Só depois, com autorização, backup novo com timestamp/checksum, atualizar fonte de build correta (`app/`), construir imagem tag nova, inspecionar imagem, importar no containerd, registrar imagem anterior e rollout com monitoração e rollback explicitamente testado. Nunca fazer rollout como parte de um passo que ainda não foi validado.

Não avançar para rollout até haver testes e confirmação explícita.

## 11. Resumo factual para o próximo assistente

- API real = `app` package (`from app.runner`, `from app.database`); não módulo raiz `runner`.
- DB real = SQLite via `get_db()`.
- Auditoria real = `log_audit(actor_id, action, res_type, res_id, details)`.
- Decisor atual = `decide_provider(provider, region, vcpu, memory_gb)` retorna `(provider, region)`.
- Endpoint/provisionamento atual já tem ramo AWS via `run_bw_runner_aws("apply-aws", ...)`.
- Migrações startup atuais `_migrate_db_v04` e `_migrate_db_v08` usam `get_db()`.
- `capacity` no `bw-auto` reportou sucesso: CPU livre 8, memória livre 7653 MB, disco livre 196 GB, node `PROX`, source `api`.
- API fonte permanece intacta e igual ao backup verificado.
- Script v0.9 existente falhou antes de escrever fonte e não é seguro para uso.
- Build usa `/home/ubuntu/blackwall-api-build-0.8/app/`; arquivos na raiz do build não bastam.
- Nenhuma alteração de API ou rollout v0.9 está confirmada como feita.
