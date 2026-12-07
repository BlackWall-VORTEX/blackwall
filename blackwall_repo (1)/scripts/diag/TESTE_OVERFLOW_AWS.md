# TESTE_OVERFLOW_AWS — Roteiro de validação do overflow (Proxmox → AWS)

Objetivo: validar que, após resolver o resize, a API identifica capacidade real do Proxmox e envia o **próximo ambiente** para AWS quando não houver capacidade local.

Cenário-alvo do usuário: **só cabe 1 banco no Proxmox; o segundo deve ir para AWS**.

> Convenção: **🔍** somente leitura, **⚠️** escrita/ação que altera estado.
> Pré-condição: erro de rota do resize já resolvido.
>
> **Nota curta (pré-requisito adicional):** o fluxo de **destroy/desligar** deve estar funcional antes do teste de overflow, para garantir limpeza segura dos ambientes de teste ao final.

---

## 1) Preparação e critérios de teste

### 1.1 Pré-condições obrigatórias

1. API e portal saudáveis no k3s (namespace `blackwall`).
2. `bw-runner capacity` funcional na `bw-auto`.
3. Laboratório AWS Academy iniciado (credenciais temporárias válidas).
4. Não executar alterações especulativas de API durante este roteiro.

### 1.2 Convenção de IDs de teste

Use nomes/IDs rastreáveis, por exemplo:

- Ambiente 1 (esperado Proxmox): `bw-captest-01`
- Ambiente 2 (esperado AWS): `bw-captest-02`

---

## 2) Validade da sessão AWS Academy e identidade na bw-auto

A sessão do AWS Academy costuma ter janela de ~4 horas, com credenciais temporárias por laboratório.

### Etapa 2.1 — Validar credenciais AWS no host bw-auto

- 🔍
```bash
aws sts get-caller-identity
```

**Resultado esperado**

- JSON com `Account`, `Arn` e `UserId`.

**Aprovação**

- Comando retorna `0` e identidade coerente com a conta do laboratório.

**Reprovação**

- `ExpiredToken`, `InvalidClientTokenId`, `Unable to locate credentials`, timeout.

**Ação em caso de reprovação**

- Reabrir/renovar laboratório AWS Academy e atualizar `~/.aws/credentials` na `bw-auto`.

---

## 3) Entender a decisão de capacidade (ação `capacity` do bw-runner)

### Etapa 3.1 — Executar leitura de capacidade

- 🔍
```bash
/opt/blackwall/scripts/bw-runner capacity
```

**Resultado esperado**

- JSON como:
  - `ok: true`
  - `cpu_total`, `cpu_used`, `cpu_free`
  - `mem_total_mb`, `mem_used_mb`, `mem_free_mb`
  - `disk_free_gb`

### Etapa 3.2 — Interpretar números para decisão

**Leitura operacional**

- `mem_free_mb`: memória livre observada no Proxmox.
- API considera reserva (`BW_PROXMOX_RESERVE_MEM_MB`, esperado 1024).
- Para aumento/provisionamento local, precisa caber no livre **após reserva** e dentro dos tetos configurados (`BW_PROXMOX_MAX_*`).

**Aprovação**

- Há consistência entre capacidade coletada e decisão final de provider nos próximos passos.

**Reprovação**

- `capacity` indisponível, JSON inválido, ou números incoerentes (ex.: negativos).

---

## 4) Rodada prática: primeiro provisionamento (esperado Proxmox)

### Etapa 4.1 — Criar ambiente de teste 01

- ⚠️
```bash
# Via portal/API, criar ambiente com sizing que caiba no Proxmox.
# Exemplo: 3 nós, vcpu/memória compatíveis com capacidade livre atual.
```

### Etapa 4.2 — Observar resposta do `/provision`

- 🔍
```bash
# Capturar resposta HTTP da criação (DevTools ou curl autenticado)
```

**Resultado esperado**

- Resposta de aceite (`202`) com `id` do ambiente.
- Provider efetivo do ambiente inicial tende a `proxmox` se ainda couber.

### Etapa 4.3 — Confirmar registro em `/environments`

- 🔍
```bash
curl -sS http://127.0.0.1:8000/environments \
  -H "Authorization: Bearer <TOKEN>" | python3 -m json.tool
```

**Resultado esperado**

- Ambiente `bw-captest-01` com campos:
  - `provider: "proxmox"`
  - `region`: vazio/`""` (ou valor padrão local)

**Aprovação**

- Primeiro ambiente vai para Proxmox e conclui `ready`.

**Reprovação**

- Primeiro ambiente já vai para AWS sem justificativa de capacidade.

---

## 5) Rodada prática: segundo provisionamento (esperado AWS por overflow)

### Etapa 5.1 — Criar ambiente de teste 02 sob pressão de capacidade

- ⚠️
```bash
# Com o ambiente 01 ativo ocupando recursos, criar ambiente 02 com mesmo perfil.
# O objetivo é não caber no Proxmox e acionar overflow para AWS.
```

### Etapa 5.2 — Verificar provider escolhido na resposta do provision

- 🔍
```bash
# Inspecionar resposta HTTP do /provision para o ambiente 02
```

**Resultado esperado**

- Provider selecionado para o 2º ambiente: `aws`.
- `region` preenchida (ex.: `us-east-1`, conforme configuração).

### Etapa 5.3 — Confirmar em `/environments`

- 🔍
```bash
curl -sS http://127.0.0.1:8000/environments \
  -H "Authorization: Bearer <TOKEN>" | python3 -m json.tool
```

**Resultado esperado**

- Ambiente `bw-captest-02` com:
  - `provider: "aws"`
  - `region` não vazia

**Aprovação**

- Segundo ambiente direcionado à AWS automaticamente quando não couber localmente.

**Reprovação**

- Segundo ambiente tenta Proxmox e falha por capacidade sem fallback.
- Ou vai para AWS, mas `provider/region` não são persistidos corretamente.

---

## 6) Acompanhamento do provisionamento AWS em logs

### Etapa 6.1 — Logs por ambiente na bw-auto

- 🔍
```bash
# Substitua <env_id> pelo id real do ambiente AWS
sed -n '1,200p' /opt/blackwall/logs/<env_id>.log
```

**Procurar por**

- Execução da ação `apply-aws`.
- Etapas Terraform (init/plan/apply) sem erro.
- Outputs de IPs/instance_ids quando aplicável.

### Etapa 6.2 — Logs da API no k3s

- 🔍
```bash
sudo kubectl -n blackwall logs deploy/blackwall-api --tail=300 | grep -Ei "provision|aws|apply-aws|capacity|provider|error"
```

**Resultado esperado**

- Correlação entre decisão de provider e execução do runner.
- Ausência de exceções fatais no fluxo.

**Aprovação**

- Logs confirmam transição para caminho AWS e término em `ready`.

**Reprovação**

- Stack trace, timeouts sem recuperação, ou status final `failed`.

---

## 7) Validação pós-subida das 3 instâncias AWS

### Etapa 7.1 — Confirmar 3 nós e IPs

- 🔍
```bash
# pela saída da API (/environments ou detalhes), runner ou estado salvo
# confirmar 3 instâncias e IPs associados ao env_id
```

### Etapa 7.2 — Validar replica set MongoDB

- 🔍
```bash
# a partir do ponto de acesso operacional definido no projeto,
# validar PRIMARY + 2 SECONDARY para o env_id de teste
```

**Resultado esperado**

- Replica set saudável com 3 membros.

### Etapa 7.3 — Validar connection string

- 🔍
```bash
# conferir connection string gerada para o ambiente AWS
# deve apontar para os nós corretos e replicaSet esperado
```

**Aprovação**

- String funcional e coerente com os 3 nós criados.

**Reprovação**

- String incompleta, nós ausentes, ou replica set inconsistente.

---

## 8) Critérios de falha e encerramento seguro

### 8.1 Falhas que invalidam o teste

Considere **falha do overflow** se ocorrer qualquer item abaixo:

1. Sessão AWS inválida durante o fluxo (`sts` falha).
2. `capacity` indisponível ou decisão sem coerência com recursos.
3. Segundo ambiente não migra para AWS quando Proxmox não comporta.
4. Ambiente AWS termina em `failed`.
5. Menos de 3 instâncias/nós funcionais no resultado final.
6. `provider`/`region` incorretos no registro do ambiente.

### 8.2 Destruir ambiente de teste com segurança

- ⚠️
```bash
# Destruição via API/fluxo oficial do projeto para cada env de teste
# Exemplo conceitual: chamar destroy do env_id criado
```

- ⚠️
```bash
# Se necessário para AWS, usar fluxo oficial do runner/CLI:
# /opt/blackwall/scripts/aws_overflow.py destroy --env-id <env_id>
```

**Pós-destruição (validação)**

- 🔍
```bash
# confirmar em /environments que o status foi atualizado
# e que não restaram recursos pendentes no estado/terraform do env
```

---

## 9) Tabela final — definição de “overflow validado”

| Item | Deve estar verdadeiro | Evidência mínima | Status (OK/FALHA) |
|---|---|---|---|
| Sessão AWS | `aws sts get-caller-identity` funciona durante o teste | Saída JSON sem erro |  |
| Capacidade local | `bw-runner capacity` retorna JSON válido e coerente | Campos `mem_free_mb/cpu_free` preenchidos |  |
| Ambiente 01 | Primeiro provisionamento ficou em Proxmox | `/environments`: `provider=proxmox` |  |
| Ambiente 02 | Segundo provisionamento foi para AWS por overflow | `/environments`: `provider=aws` e `region` |  |
| Execução runner | Fluxo `apply-aws` sem erro fatal | `/opt/blackwall/logs/<env_id>.log` |  |
| API sem falha fatal | Sem exceções impeditivas no pod da API | `kubectl logs` filtrado |  |
| Topologia final | 3 instâncias/nós ativos no ambiente AWS | evidência de instâncias/IPs + RS |  |
| Conexão Mongo | Connection string final coerente e utilizável | string com nós corretos + replicaSet |  |
| Limpeza | Ambientes de teste destruídos sem sobras | status final + ausência de pendências |  |

---

## 10) Observações finais de segurança operacional

- Não usar `crictl rmi --prune`.
- Não rodar `api-v09-capacity.sh` como atalho de correção.
- Não aplicar patch de terceiros sem revisar contra o código real em produção.
- Em qualquer escrita: backup antes, evidência depois, rollback pronto.
