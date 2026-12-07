# BLACKWALL — Patch da API v0.9

**Escopo:** status canônico de ambiente, operações de energia, hardware, RBAC e auditoria.
**Base de contrato:** `BLACKWALL-API-RBAC-AUDITORIA.pdf` (03/12/2026), com a matriz de permissões corrigida pelo cliente.
**Destinatário:** responsável pela API.

> Este documento é uma especificação de patch, não um diff aplicado. O `main.py` real não foi lido nesta conversa; os trechos abaixo indicam o comportamento esperado de cada rota para encaixe no código existente.

---

## 1. Matriz de permissões (corrigida)

| Ação | Usuário comum | Administrador |
|---|---:|---:|
| Consultar próprios ambientes | Sim | Sim (todos) |
| Desligar | Sim | Sim |
| Ligar | Sim | Sim |
| Reiniciar | Sim | Sim |
| Excluir ambiente | Sim | Sim |
| Alterar hardware (vCPU / RAM / disco) | Sim | Sim |
| Bloquear / desbloquear acesso | Não | Sim |
| Alterar limite de provisionamento do usuário | Não | Sim |
| Gerenciar usuários | Não | Sim |
| Alterar a própria senha (com senha atual) | Sim | Sim |
| Redefinir senha de terceiro (sem senha atual) | Não | Sim |

A única diferença entre os dois perfis está em **bloquear acesso** e **gerenciar usuários / limite de provisionamento**. Todo o resto é igual.

A interface apenas oculta ou desabilita botões. A autorização real precisa ser validada na API em cada requisição — um `curl` direto não pode furar a matriz.

---

## 2. Status canônico

`GET /environments` e `GET /environments/{id}` devem devolver, em cada item:

| Campo | Tipo | Regra |
|---|---|---|
| `status` | string | `running`, `stopped`, `starting`, `stopping`, `restarting`, `failed`, `blocked`, `unknown` |
| `is_running` | boolean | Atalho para `status == "running"` |
| `status_updated_at` | ISO 8601 UTC | Momento da última transição conhecida |
| `blocked` | boolean | Acesso bloqueado pelo administrador (não desliga a VM) |

Regras:

- `status` é a fonte da verdade. O portal já lê `status`, `state`, `power_state` e `is_running`, mas só o campo canônico elimina ambiguidade.
- `blocked` é ortogonal ao estado de energia: uma VM `running` pode estar `blocked`.
- Sem esses campos o portal exibe **"Status não informado pela API"** — é o comportamento atual e esperado até o patch entrar.

---

## 3. Operações de energia

### `POST /environments/{id}/shutdown`

Permissão: usuário vinculado ao ambiente **ou** administrador.
Pré-condição: `status == "running"` e `blocked == false`.
Efeito: dispara o desligamento no runner; grava auditoria; devolve `202` com `{"accepted": true, "status": "stopping"}`.
Erros: `409` se já estiver parando/parado; `403` se bloqueado ou sem vínculo; `404` se não existir.

### `POST /environments/{id}/start`

Permissão: usuário vinculado **ou** administrador.
Pré-condição: `status == "stopped"` e `blocked == false`.
Efeito: liga a VM; devolve `202` com `{"accepted": true, "status": "starting"}`.

### `POST /environments/{id}/restart`

Permissão: usuário vinculado **ou** administrador (corrigido — antes era só usuário comum).
Pré-condição: `status == "running"` e `blocked == false`.
Efeito: reinicia; devolve `202` com `{"accepted": true, "status": "restarting"}`.

**Importante:** `202` significa solicitação aceita, não VM já no novo estado. O portal reconsulta `GET /environments/{id}` para confirmar. A API não deve devolver o estado final antes de ele acontecer.

---

## 3.1 Estados transitórios e confirmação

O portal não salta de "Ativo" para "Desligado". Ele mostra o progresso e só exibe o estado final quando a API confirma. Para isso a API precisa devolver os estados transitórios no `GET`.

### Ciclo de energia

| Ação do usuário | Chip imediato (local) | `status` esperado na API durante | Chip final | Botão final |
|---|---|---|---|---|
| DESLIGAR | `Desligando...` | `stopping` | `Desligado` | `LIGAR` |
| LIGAR | `Ligando...` | `starting` | `Ativo` | `DESLIGAR` |
| REINICIAR | `Reiniciando...` | `restarting` | `Ativo` | `REINICIAR` |

### Ciclo de bloqueio

| Ação do usuário | Chip | Botão |
|---|---|---|
| BLOQUEAR ACESSO | `Ativo · Bloqueado` (energia preservada) | `DESBLOQUEAR ACESSO` |
| DESBLOQUEAR ACESSO | volta ao estado de energia real (`Ativo` ou `Desligado`) | `BLOQUEAR ACESSO` |

Bloqueio e energia são ortogonais. Uma VM `running` com `blocked = true` mostra as duas informações; a API não deve colapsar `blocked` em `status`.

### Contrato de polling

O portal consulta `GET /environments/{id}` a cada ~2 segundos, por até ~60 segundos, até o `status` sair do transitório. Requisitos para a API:

- `status` deve mudar para `stopping`/`starting`/`restarting` **na mesma requisição** que aceita a ação, antes de a VM terminar a operação.
- `status_updated_at` deve refletir cada transição, para o portal distinguir estado velho de estado novo.
- Se a operação falhar no runner, `status` deve ir para `failed` — não voltar silenciosamente ao estado anterior.
- Se o portal esgotar o tempo sem confirmação, ele mostra *"A API aceitou a solicitação, mas o ambiente ainda não confirmou o novo estado. Atualize em instantes."* e mantém o último estado conhecido. Nunca inventa o final.

Sem os estados transitórios na API, o portal ainda mostra `Desligando...` enquanto a requisição está em voo, mas volta para "Status não informado pela API" ao terminar — não há como confirmar o resultado.

---

## 4. Hardware

### `PATCH /environments/{id}/limits`

Permissão: usuário vinculado **ou** administrador (corrigido — antes era só administrador).
Corpo: `{"vcpu": 4, "memory_gb": 8, "storage_gb": 40}` (campos opcionais, aplica só o que vier).
Validações: inteiros positivos; capacidade disponível no destino; recusa com `400` e mensagem legível quando exceder.
Efeito: aplica no runner; devolve `202` com o ambiente atualizado e `status` transitório.

O portal tenta `PATCH /limits` e, se receber `404`/`405`, cai para `PATCH /resize` com o mesmo corpo. Manter os dois caminhos evita quebra durante a transição.

**Atenção operacional:** aumentar disco não expande o sistema de arquivos dentro da VM. Isso continua exigindo intervenção no sistema operacional e deve constar na resposta da API.

---

## 5. Bloqueio de acesso (somente administrador)

### `POST /environments/{id}/block`

Permissão: **administrador**.
Efeito: marca `blocked = true`, corta conexões e novas operações. **Não desliga as VMs.** Devolve `200` com o ambiente atualizado.

### `POST /environments/{id}/unblock`

Permissão: **administrador**.
Efeito: `blocked = false`, reabre conexões. Devolve `200`.

---

## 6. Usuários (somente administrador)

| Método | Rota | Regra |
|---|---|---|
| `GET` | `/users/{id}` | Detalhes sem `password_hash`, token ou segredo |
| `PATCH` | `/users/{id}` | `environment_limit` inteiro `>= 0`; reduzir o limite **não** exclui ambientes |
| `POST` | `/users/{id}/block` | Impede login, revoga sessões emitidas, audita |
| `POST` | `/users/{id}/unblock` | Reativa a conta |
| `POST` | `/users/{id}/password` | `{"new_password": "..."}`; grava só o hash; audita |
| `DELETE` | `/users/{id}` | Não deixar ambientes órfãos; preservar auditoria |

`POST /auth/change-password` (usuário autenticado) exige `current_password` e `new_password`.

---

## 7. Auditoria

Cada ação acima grava um evento em `GET /audit` com: `created_at`, `username`, `action`, `environment_id` ou `user_id`, `result` (`accepted`/`denied`/`failed`) e `description`. Tentativas negadas por permissão também entram no log.

---

## 8. Roteiro de teste

```bash
API=http://10.20.40.10:30080
TOKEN_ADMIN=<token do administrador>
TOKEN_USER=<token do usuário comum>

# status canônico
curl -s -H "Authorization: Bearer $TOKEN_USER" $API/environments | jq '.[0] | {status, is_running, status_updated_at, blocked}'

# usuário comum desliga o próprio ambiente -> 202
curl -s -o /dev/null -w "%{http_code}\n" -X POST -H "Authorization: Bearer $TOKEN_USER" $API/environments/env-1/shutdown

# logo após o 202, o status deve estar em transição -> stopping
curl -s -H "Authorization: Bearer $TOKEN_USER" $API/environments/env-1 | jq '{status, status_updated_at}'

# depois de alguns segundos, deve confirmar -> stopped
sleep 8; curl -s -H "Authorization: Bearer $TOKEN_USER" $API/environments/env-1 | jq '.status'

# usuário comum reinicia -> 202 (antes retornava 403)
curl -s -o /dev/null -w "%{http_code}\n" -X POST -H "Authorization: Bearer $TOKEN_USER" $API/environments/env-1/restart

# usuário comum altera hardware -> 202 (antes retornava 403)
curl -s -o /dev/null -w "%{http_code}\n" -X PATCH -H "Authorization: Bearer $TOKEN_USER" \
  -H "Content-Type: application/json" -d '{"vcpu":4,"memory_gb":8}' $API/environments/env-1/limits

# usuário comum tenta bloquear -> 403
curl -s -o /dev/null -w "%{http_code}\n" -X POST -H "Authorization: Bearer $TOKEN_USER" $API/environments/env-1/block

# administrador bloqueia -> 200
curl -s -o /dev/null -w "%{http_code}\n" -X POST -H "Authorization: Bearer $TOKEN_ADMIN" $API/environments/env-1/block

# usuário comum tenta alterar o próprio limite -> 403
curl -s -o /dev/null -w "%{http_code}\n" -X PATCH -H "Authorization: Bearer $TOKEN_USER" \
  -H "Content-Type: application/json" -d '{"environment_limit":10}' $API/users/u-pedro

# administrador altera o limite -> 200
curl -s -o /dev/null -w "%{http_code}\n" -X PATCH -H "Authorization: Bearer $TOKEN_ADMIN" \
  -H "Content-Type: application/json" -d '{"environment_limit":5}' $API/users/u-pedro
```

Resultado esperado: `202`, `202`, `202`, `403`, `200`, `403`, `200`.

---

## 9. Ordem de aplicação sugerida

1. Status canônico nas duas rotas de leitura — é o que destrava a tela de detalhes.
2. `shutdown` / `start` / `restart` com validação de vínculo e estado, incluindo os estados transitórios `stopping` / `starting` / `restarting` na resposta e no `GET` seguinte (seção 3.1).
3. `PATCH /limits` liberado para o dono do ambiente, mantendo `/resize` como alias.
4. `block` / `unblock` restritos a administrador.
5. Rotas de usuários e `auth/change-password`.
6. Auditoria cobrindo todas as anteriores.

Cada bloco é independente: dá para subir 1 e 2 hoje e o resto depois, sem quebrar o portal.

---

## 10. Provisionamento: local real do ambiente

O portal já lê `provider` e `region` e mostra o local real em três lugares: o subtítulo de cada item da lista, o campo "Local real" em Detalhes e a tela de resultado ("Ambiente criado em: …"). Não há mais Proxmox fixo no código.

Para isso funcionar, a resposta de provisionamento e o `GET` precisam devolver os campos:

| Campo | Onde | Exemplo |
|---|---|---|
| `provider` | resposta do `POST /environments` e em cada item do `GET /environments` | `proxmox` ou `aws` |
| `region` | idem | `bw-k3s` ou `us-east-1` |
| `placement_reason` | resposta do provisionamento | `Capacidade local insuficiente; provisionado na AWS.` |
| `poll_url` | resposta do provisionamento (`202`) | `/provision/{job_id}` |

Regras:

- `provider` deve ser o destino **real**, gravado depois que o runner conclui — não o pedido do usuário. Se o pedido era `proxmox` e o overflow decidiu AWS, o valor final é `aws`.
- O `202` devolve `id`, `name`, `status`, `provider`, `region` e `poll_url`. O `poll_url` é o que o portal usa para acompanhar; sem ele o portal tenta `/provision/{id}`, `/status/{id}` e `/provisioning/{id}` antes de desistir com erro explícito.
- O payload final do polling deve trazer `status: completed` (ou `success: true`) e o `environment` com `provider` e `region` já persistidos.
- Se `provider` vier vazio, o portal esconde o bloco de destino em vez de inventar Proxmox. `region` sozinho, sem `provider`, também não é exibido — os dois andam juntos.
- A decisão de destino continua automática: o portal rejeita respostas que peçam autorização manual da AWS (`requires_authorization`), porque o contrato é decisão no backend com teto de custo validado lá.
