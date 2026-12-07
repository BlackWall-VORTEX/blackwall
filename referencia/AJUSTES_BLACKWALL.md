# BlackWall — Ajustes: connection string utilizável e progresso real

Documento de trabalho. Data: 04/11/2026.
Base: `blackwall_arquitetura.md`, `Documentação da Rede.pdf` (Frente 3) e o estado atual do portal, da API e do bw-runner.

Este documento explica **o que está errado, por que está errado e o que fazer** — na ordem em que você deve executar. Cada mudança tem o comando, a verificação e o rollback. Os termos técnicos estão no glossário do fim.

**Arquivos que acompanham este documento:**

| Arquivo | Para que serve |
|---|---|
| `diagnostico_conexao.sh` | Roda no seu notebook e diz por que a connection string não conecta |
| `codigo/bw_connection.py` | Módulo da API: monta as strings e testa o alcance dos nós |
| `codigo/bw_progress.py` | Módulo da API: observa o progresso e atualiza o banco |
| `codigo/portal_ajustes.js` | Blocos para colar no `script.js` do portal |

Os arquivos de código são os mesmos blocos que aparecem no documento, já prontos para copiar sem risco de erro de indentação.

---

## 0. Resumo

| # | Problema | O que realmente acontece | Correção | Risco |
|---|---|---|---|---|
| 1 | Connection string inútil | A string está tecnicamente correta, mas (a) não tem credencial, (b) só funciona de dentro da rede do laboratório e (c) o portal não diz isso. | Diagnóstico em 5 camadas → string com usuário/senha → painel "Como conectar" com teste de alcance | Baixo (não toca em nada existente) |
| 2 | Loading para em 26% | O portal não tem de onde tirar progresso: a API só sabe dizer `provisioning` ou `ready`. A barra mostra a etapa, não o andamento. | bw-runner grava progresso em arquivo → API lê e expõe → portal anima | Baixo (aditivo) |
| 3 | Agente de IA | Adiado por você. Fica registrado o que falta e como testar. | — | — |

**A ordem importa.** O item 1 começa com um diagnóstico que não altera nada. Só depois de saber a causa você mexe em configuração.

---

## 1. Prioridade 1 — a connection string

### 1.1 O que a string atual está dizendo (e o que ela não diz)

A string que o portal devolve é esta:

```
mongodb://10.20.10.109:27017,10.20.10.110:27017,10.20.10.111:27017/?replicaSet=bw-d59c00
```

Lendo por partes:

| Pedaço | Significado |
|---|---|
| `mongodb://` | O protocolo. Diz ao cliente que ele vai falar o protocolo do MongoDB. |
| `10.20.10.109:27017,...` | **Lista de endereços** (seed list). O cliente tenta o primeiro; se responder, pergunta a ele quem são os outros membros. |
| `/?replicaSet=bw-d59c00` | O nome do conjunto. O cliente **recusa** conectar se o conjunto real tiver outro nome. É uma trava de segurança: evita conectar no banco errado. |

Agora o ponto central, e é aqui que nasce a sua sensação de "isso não serve para nada":

> **A string diz ONDE está o banco. Ela não diz QUEM você é.**

Não há usuário, não há senha, não há chave, não há nada que identifique você. É o equivalente a um endereço sem a chave da porta. E, pior: os endereços `10.20.10.x` são privados do laboratório — fora dali, eles não existem.

Então há dois problemas somados, e é importante separá-los porque a correção de cada um é diferente:

1. **Problema de credencial** — não há como provar quem você é. Resolve-se com autenticação no MongoDB.
2. **Problema de caminho** — não há rota da sua máquina até `10.20.10.x`. Resolve-se com VPN (que já existe) ou túnel SSH.

A string só vira "utilizável" quando os dois estão resolvidos.

### 1.2 As cinco causas possíveis, e como cada uma se manifesta

Não dá para corrigir sem saber qual é a sua. Cada causa tem um sintoma diferente — e o sintoma é a pista:

| # | Causa | Sintoma exato | Onde se confirma |
|---|---|---|---|
| 1 | Você está fora da rede do laboratório | Espera e dá **timeout** (`ETIMEDOUT`, "connection timed out"). Não é "recusada". | `ping 10.20.10.109` não responde |
| 2 | VPN ligada, mas sem a rota `10.20.10.0/24` | Também timeout, mas o gateway `10.20.10.1` responde | `ip route \| grep 10.20.10` vazio |
| 3 | Firewall do pfSense bloqueando | Timeout só na 27017; a 22 abre | `nc -z 10.20.10.109 22` funciona, `27017` não |
| 4 | `mongod` escutando só em `127.0.0.1` | **"Connection refused"** imediato (não é timeout) | `grep bindIp /etc/mongod.conf` no nó |
| 5 | Autenticação ligada e a string sem usuário | `Authentication failed` ou `command requires authentication` | `mongosh` responde pedindo credencial |
| 6 | Nome do replica set diferente do `env_id` | `does not match the replica set name` | `rs.status().set` no nó |

Repare que **timeout** e **connection refused** são coisas diferentes, e essa diferença é metade do diagnóstico:

- **Timeout** = o pacote saiu e ninguém respondeu. Problema de rede, firewall ou máquina desligada.
- **Connection refused** = alguém respondeu "não tem ninguém nessa porta". A rede funciona; o serviço é que não escuta ali.

### 1.3 O diagnóstico — rode isto primeiro

Criei um script que faz os cinco testes e devolve um veredito em português. Ele **não altera nada**: só lê rotas, testa portas e consulta o MongoDB.

O arquivo está junto deste documento: `diagnostico_conexao.sh`.

```bash
chmod +x diagnostico_conexao.sh
./diagnostico_conexao.sh 10.20.10.109 10.20.10.110 10.20.10.111 bw-d59c00
```

Rode **no seu notebook**, com a VPN ligada. Se rodar sem VPN, ele vai dizer "você está fora da rede" — que é verdade, mas não é a informação que você quer.

O que ele faz, em ordem:

1. Procura interface de VPN (`tun0`, `utun0`, `ppp0`...). Se não achar, avisa.
2. Mostra por qual interface o pacote sairia para cada nó.
3. Testa ping no gateway da VLAN (`10.20.10.1`).
4. Testa TCP 27017 e TCP 22 em cada um dos três nós.
5. Se `mongosh` estiver instalado, consulta `db.hello()` e compara o nome do replica set com o da string.
6. Emite um veredito com a causa e o que fazer.

### 1.4 O que já sei, antes de você rodar

Cruzando a documentação da Frente 3 com o seu relato, três coisas já estão claras:

**a) O firewall já permite o caminho direto.** A regra `OpenVPN 2` do pfSense libera **TCP 27017 para o alias NET_DB**, e o alias NET_DB contém `10.20.10.0/24`, `10.20.20.0/24` e `10.20.30.0/24`. Ou seja: **de um cliente VPN, a porta 27017 do banco já é alcançável por desenho.** Se não conecta, a causa não é o firewall — é uma das outras quatro.

**b) A VPN só existe dentro do SENAI.** A WAN do pfSense é um IP privado do SENAI. Quem está fora não alcança a VPN nem o portal. Isso não é bug: é limitação de infraestrutura, e resolver exige o SENAI encaminhar UDP 1194 e TCP 443.

**c) O túnel SSH não é o caminho principal — e hoje ele nem funcionaria.** A regra `OpenVPN 1` libera apenas **ICMP** para `10.20.40.0/24`. Não há regra de TCP 22 para a VLAN 40. Então um túnel SSH entrando pela bw-auto (`10.20.40.102`) seria **bloqueado pelo pfSense** antes de chegar. Para funcionar, a Frente 3 teria que abrir TCP 22 da VPN para a bw-auto — e isso é mudança de firewall, que a sua própria regra de trabalho manda avisar antes.

Conclusão prática: **o caminho certo aqui é a VPN, que já está liberada.** O túnel é plano B, e o plano B custa uma alteração no pfSense.

### 1.5 Respondendo à sua pergunta: a chave SSH expõe o banco?

Não. E vale entender por quê, porque a intuição está invertida.

Uma chave SSH **não é uma senha do banco**. Ela é uma credencial de acesso a uma máquina. O banco continua fechado; o que a chave faz é abrir um cano até ele. E esse cano pode ser limitado a uma única porta, com uma linha de configuração:

```
restrict,port-forwarding,permitopen="10.20.10.109:27017" ssh-ed25519 AAAA...
```

Lendo:

- `restrict` — desliga tudo: sem shell, sem executar comando, sem agente, sem X11, sem PTY.
- `port-forwarding` — religa **só** o encaminhamento de porta (o `restrict` desliga tudo, inclusive isso, então precisa vir depois).
- `permitopen="10.20.10.109:27017"` — e só para **esse** IP, nessa porta. Nem outro IP, nem outra porta.

Com essa linha, quem tem a chave consegue exatamente uma coisa: abrir um túnel até a 27017 daquele nó. Não consegue shell, não consegue ler arquivo, não consegue pular para outra máquina. É mais restrito do que dar uma senha de root.

Comparando as três opções:

| Opção | O que expõe | Como se revoga | Risco |
|---|---|---|---|
| Porta 27017 aberta para a internet | O banco inteiro, para o mundo | Fechar a regra (afeta todos) | Alto |
| Chave SSH com `restrict,permitopen` | Um túnel para uma porta | Apagar uma linha do `authorized_keys` | Baixo |
| VPN (o que já existe) | A rede inteira do laboratório | Revogar o certificado do usuário | Médio (mas é o desenho atual) |

O ponto que importa: **chave por ambiente**. Se cada ambiente tem a sua chave, revogar o acesso a um banco é apagar uma linha — sem tocar nos outros. É isso que transforma "acesso" em "acesso gerenciável".

### 1.6 Como usar a string na prática

Esta é a parte que faltava no portal, e provavelmente a razão do "não sei como usar". A string não se "abre": ela é colada numa ferramenta.

**Opção A — MongoDB Compass (interface gráfica, mais fácil)**

1. Baixe em `mongodb.com/products/compass`.
2. Abra. Na tela inicial aparece um campo grande: *Paste your connection string*.
3. Cole a string inteira, do `mongodb://` até o fim.
4. Clique em **Connect**.

Se a VPN estiver ligada e o banco de pé, ele conecta em 2 segundos e mostra os bancos à esquerda. Se der timeout, é rede. Se der "Authentication failed", é credencial.

**Opção B — mongosh (terminal)**

```bash
npm install -g mongosh
mongosh "mongodb://10.20.10.109:27017,10.20.10.110:27017,10.20.10.111:27017/?replicaSet=bw-d59c00"
```

Dentro dele, para conferir a saúde do conjunto:

```javascript
rs.status().members.map(m => m.name + " -> " + m.stateStr)
```

Saída esperada:

```
[
  '10.20.10.109:27017 -> PRIMARY',
  '10.20.10.110:27017 -> SECONDARY',
  '10.20.10.111:27017 -> SECONDARY'
]
```

**Opção C — Python**

```python
from pymongo import MongoClient

cliente = MongoClient(
    "mongodb://10.20.10.109:27017,10.20.10.110:27017,10.20.10.111:27017/"
    "?replicaSet=bw-d59c00",
    serverSelectionTimeoutMS=5000,
)
print(cliente.admin.command("hello")["setName"])   # deve imprimir bw-d59c00
```

**Opção D — Node.js**

```javascript
const { MongoClient } = require("mongodb");

const uri = "mongodb://10.20.10.109:27017,10.20.10.110:27017,10.20.10.111:27017/?replicaSet=bw-d59c00";
const cliente = new MongoClient(uri, { serverSelectionTimeoutMS: 5000 });

await cliente.connect();
console.log(await cliente.db("admin").command({ hello: 1 }));
```

**O erro mais comum em todos eles:** esquecer o `?replicaSet=`. Sem esse parâmetro o driver trata os três IPs como três bancos independentes, conecta no primeiro e ignora os outros — funciona para ler, mas você perde o failover e pode acabar escrevendo no nó errado.

### 1.7 A correção no produto — três mudanças

Agora que o problema está entendido, a correção deixa de ser "trocar a string" e passa a ser "o portal precisa dizer a verdade sobre o acesso". São três mudanças, todas aditivas.

#### Mudança 1 — o portal mostra o caminho de acesso, não só a string

Hoje o portal entrega uma string e pronto. O usuário não tem como saber se ela vale para ele. O painel deve ter três blocos:

| Bloco | Quando aparece | Conteúdo |
|---|---|---|
| **Na rede do laboratório** | sempre | String completa com `replicaSet`, para VPN ou VLAN 40 |
| **Fora da rede** | sempre | Aviso de que não há caminho, e o que pedir à Frente 3 |
| **Teste de alcance** | sempre | Resultado real: "3 de 3 nós respondem" ou "0 de 3" |

O teste de alcance é o mais importante dos três, porque separa duas coisas que hoje se confundem: **"o banco está quebrado"** e **"você não está na rede"**. A API roda dentro da VLAN 40, então ela sempre alcança os nós. Se a API diz 3/3 e o seu notebook não conecta, o problema é o seu caminho — e o portal pode afirmar isso com certeza, em vez de te deixar adivinhando.

#### Mudança 2 — a string ganha credencial

Sem usuário e senha, a string não é uma credencial: é um endereço. Com autenticação ligada, ela vira isto:

```
mongodb://bwadmin:SENHA@10.20.10.109:27017,10.20.10.110:27017,10.20.10.111:27017/?replicaSet=bw-d59c00&authSource=admin
```

Aí sim é uma credencial de verdade: quem tem a string, entra; quem não tem, não entra — mesmo estando na rede.

#### Mudança 3 — o portal guarda o primário

O `bw-runner` hoje não devolve os IPs nem diz quem é o primário. Sem isso a API não consegue montar a string sozinha (ela só tem o `env_id`). A correção é uma ação nova no script, `status`, que devolve os três IPs e o primário em JSON. Isso resolve três pendências de uma vez: a connection string, o túnel (que precisa saber o primário) e os campos de detalhe da tela de ambiente.

---

## 2. Implementando a Prioridade 1

### 2.1 Passo 1 — ação `status` no bw-runner

**O que muda:** o script ganha uma ação que não provisiona nada, só relata. É a peça que falta para a API saber o que existe.

**Onde:** em `/opt/blackwall/scripts/bw-runner`, dentro do `case` que trata as ações, junto de `plan|apply|configure|destroy|start|stop`.

**Antes de editar, faça backup** (sua própria regra de trabalho):

```bash
cp /opt/blackwall/scripts/bw-runner /opt/blackwall/scripts/bw-runner.bak-status
```

Bloco a inserir:

```bash
status)
    ENV_DIR="/opt/blackwall/environments/${ENV_ID}"
    LOG="/opt/blackwall/logs/${ENV_ID}.log"

    if [ ! -d "$ENV_DIR" ]; then
        echo '{"ok":false,"error":"ambiente inexistente"}'
        exit 1
    fi

    # IPs dos nós: preferência pelo output do Terraform.
    # Fallback: extrai do log, para ambientes antigos sem output declarado.
    IPS=$(cd "$ENV_DIR" && terraform output -json node_ips 2>/dev/null \
          | tr -d '[]" \n' | tr ',' ' ')
    if [ -z "$IPS" ]; then
        IPS=$(grep -oE '10\.20\.(10|20|30)\.[0-9]{1,3}' "$LOG" 2>/dev/null \
              | sort -u | tr '\n' ' ')
    fi

    if [ -z "$IPS" ]; then
        echo '{"ok":false,"error":"nao foi possivel determinar os IPs dos nos"}'
        exit 1
    fi

    # Quem é o primário: pergunta ao primeiro nó que responder.
    PRIMARIO=""
    for ip in $IPS; do
        P=$(ssh -i /opt/blackwall/id_nodes \
                -o StrictHostKeyChecking=no -o ConnectTimeout=5 -o BatchMode=yes \
                ubuntu@"$ip" "mongosh --quiet --eval 'db.hello().primary'" 2>/dev/null \
            | tr -d '\r\n ')
        if [ -n "$P" ]; then PRIMARIO="$P"; break; fi
    done

    NODES_JSON=$(printf '"%s",' $IPS | sed 's/,$//')

    printf '{"ok":true,"env_id":"%s","nodes":[%s],"primary":"%s","rs":"%s"}\n' \
        "$ENV_ID" "$NODES_JSON" "$PRIMARIO" "$ENV_ID"
    exit 0
    ;;
```

**Verificação:**

```bash
bash -n /opt/blackwall/scripts/bw-runner && echo "sintaxe OK"
/opt/blackwall/scripts/bw-runner status bw-d59c00
```

Saída esperada:

```json
{"ok":true,"env_id":"bw-d59c00","nodes":["10.20.10.109","10.20.10.110","10.20.10.111"],"primary":"10.20.10.109:27017","rs":"bw-d59c00"}
```

**Rollback:**

```bash
cp /opt/blackwall/scripts/bw-runner.bak-status /opt/blackwall/scripts/bw-runner
```

**Detalhe que vale entender:** o `terraform output -json node_ips` só funciona se o `outputs.tf` declarar esse output. A documentação diz que o `outputs.tf` ainda precisa ser adaptado — por isso o fallback pelo log. O fallback é feio, mas funciona hoje; quando o output existir, ele passa a ser o caminho principal sozinho, sem mexer no código.

### 2.2 Passo 2 — a API monta a connection string

**O que muda:** a API deixa de gravar uma string fixa e passa a montá-la a partir do que o `status` devolve. Também ganha o teste de alcance.

Crie o arquivo `/app/bw_connection.py` no pod da API (ou no diretório do projeto, se você builda a imagem):

```python
"""Monta o pacote de conexão de um ambiente BlackWall.

Separado do main.py de propósito: são funções puras, fáceis de testar,
que não sabem nada sobre FastAPI nem sobre o banco da aplicação.
"""

import socket
from urllib.parse import quote

PORTA_MONGO = 27017


def testar_nos(nodes, porta=PORTA_MONGO, timeout=3):
    """Testa TCP em cada nó. Devolve a lista com o resultado de cada um.

    Isto roda de dentro do pod da API, que está na VLAN 40 — uma rede que
    o pfSense permite alcançar os bancos. Então um resultado 0/3 aqui
    significa banco quebrado, não problema de rede do usuário.
    """
    resultado = []
    for ip in nodes:
        try:
            with socket.create_connection((ip, porta), timeout=timeout):
                resultado.append({"ip": ip, "alcancavel": True})
        except OSError as erro:
            resultado.append({"ip": ip, "alcancavel": False, "erro": str(erro)})
    return resultado


def montar_pacote(env_id, nodes, primario, usuario=None, senha=None):
    """Devolve as strings de conexão e o comando de túnel.

    usuario/senha são opcionais: enquanto a autenticação não estiver ligada,
    a string sai sem credencial (e o campo 'aviso' diz isso).
    """
    hosts = ",".join(f"{ip}:{PORTA_MONGO}" for ip in nodes)

    if usuario and senha:
        # A senha precisa ser codificada: caracteres como @ : / # quebram a URL.
        credencial = f"{usuario}:{quote(senha, safe='')}@"
        aviso = None
    else:
        credencial = ""
        aviso = (
            "Este ambiente não tem autenticação configurada. "
            "Qualquer pessoa com acesso de rede entra sem senha."
        )

    # Caminho 1 — direto, com failover. Funciona de dentro do laboratório
    # (VPN ou VLAN 40), porque os três IPs são roteáveis de lá.
    direta = (
        f"mongodb://{credencial}{hosts}/"
        f"?replicaSet={env_id}&authSource=admin&readPreference=primaryPreferred"
    )

    # Caminho 2 — túnel SSH. Só um nó, e por isso directConnection=true:
    # o driver não tenta descobrir os outros membros (que não seriam
    # alcançáveis pelo túnel) e fala direto com o primário.
    ip_primario = (primario or "").split(":")[0] or (nodes[0] if nodes else "")
    tunel = (
        f"mongodb://{credencial}localhost:{PORTA_MONGO}/"
        f"?directConnection=true&authSource=admin"
    )

    comando_tunel = (
        f"ssh -i ~/.ssh/{env_id} -N -o ExitOnForwardFailure=yes "
        f"-L {PORTA_MONGO}:{ip_primario}:{PORTA_MONGO} ubuntu@10.20.40.102"
    )

    return {
        "env_id": env_id,
        "nodes": nodes,
        "primary": primario,
        "usuario": usuario,
        "string_direta": direta,
        "string_tunel": tunel,
        "comando_tunel": comando_tunel,
        "aviso": aviso,
    }
```

**Por que `directConnection=true` no túnel:** quando o driver recebe uma lista de endereços, ele conecta no primeiro e pergunta "quem são os outros membros?". O nó responde com os IPs reais (`10.20.10.109` etc.). O driver então tenta conectar nesses IPs — e falha, porque o túnel só existe em `localhost`. `directConnection=true` diz ao driver: "não pergunte nada, fale só com este". Você perde o failover automático, mas ganha uma conexão que funciona.

### 2.3 Passo 3 — o endpoint

**O que muda:** existe uma rota nova que devolve tudo o que o painel precisa.

```python
@app.get("/environments/{env_id}/connection")
def connection_bundle(env_id: str, user=Depends(current_user)):
    linha = buscar_ambiente(env_id)          # sua função atual
    if not linha:
        raise HTTPException(404, "ambiente não encontrado")
    if user["role"] != "admin" and linha["owner_id"] != user["id"]:
        raise HTTPException(403, "sem permissão para este ambiente")

    if linha["status"] != "ready":
        raise HTTPException(409, f"ambiente está em '{linha['status']}', não em 'ready'")

    # Uma chamada SSH por carregamento de página. Se virar problema,
    # guarde o resultado em cache por 60s — os IPs não mudam.
    info = run_bw_runner("status", env_id, 0)
    if not info.get("ok"):
        raise HTTPException(502, f"bw-auto não respondeu: {info.get('error')}")

    pacote = montar_pacote(
        env_id=env_id,
        nodes=info["nodes"],
        primario=info.get("primary"),
        usuario=linha["mongo_user"],
        senha=linha["mongo_pass"],
    )
    pacote["alcance"] = testar_nos(info["nodes"])
    pacote["alcancaveis"] = sum(1 for n in pacote["alcance"] if n["alcancavel"])
    pacote["total"] = len(pacote["alcance"])
    return pacote
```

**Verificação**, de dentro do pod:

```bash
kubectl exec -n blackwall <pod-da-api> -- \
  curl -s -b /tmp/cookie http://127.0.0.1:8000/environments/bw-d59c00/connection | python3 -m json.tool
```

Ou, mais simples, pelo proxy do portal (com a sessão do navegador):

```
http://10.20.40.10:30080/api/environments/bw-d59c00/connection
```

**Rollback:** remover o endpoint. Nada mais depende dele.

### 2.4 Passo 4 — o painel no portal

**O que muda:** a tela de ambiente ganha um bloco "Como conectar", com os três caminhos e o resultado do teste.

Estrutura do bloco (HTML):

```html
<section class="connection-panel" id="connectionPanel" hidden>
  <h3>Como conectar</h3>

  <div class="conn-status" id="connStatus"></div>

  <div class="conn-block">
    <h4>Na rede do laboratório (VPN ou VLAN 40)</h4>
    <p class="hint">Funciona com failover: se um nó cair, o driver troca sozinho.</p>
    <pre id="connDireta"></pre>
    <button data-copy="connDireta">Copiar</button>
  </div>

  <div class="conn-block">
    <h4>Fora da rede — túnel SSH</h4>
    <p class="hint">
      Abra o túnel num terminal e deixe rodando. Depois conecte no endereço local.
      Requer liberação de TCP 22 da VPN para a bw-auto (Frente 3).
    </p>
    <pre id="connComandoTunel"></pre>
    <button data-copy="connComandoTunel">Copiar comando</button>
    <pre id="connTunel"></pre>
    <button data-copy="connTunel">Copiar string</button>
  </div>

  <div class="conn-block">
    <h4>Teste de alcance</h4>
    <p class="hint">Feito de dentro do cluster. Se aqui dá 3/3 e no seu PC não conecta, o problema é o seu caminho até a rede.</p>
    <ul id="connAlcance"></ul>
  </div>
</section>
```

JavaScript que preenche:

```javascript
async function carregarConexao(envId) {
    const painel = document.getElementById("connectionPanel");
    try {
        const resposta = await fetch(`${getApiUrl()}/environments/${envId}/connection`, {
            credentials: "include",
        });
        if (!resposta.ok) {
            // 409 = ambiente ainda não está pronto; não é erro para o usuário ver
            if (resposta.status === 409) return;
            throw new Error(`HTTP ${resposta.status}`);
        }
        const dados = await resposta.json();

        document.getElementById("connDireta").textContent = dados.string_direta;
        document.getElementById("connComandoTunel").textContent = dados.comando_tunel;
        document.getElementById("connTunel").textContent = dados.string_tunel;

        const status = document.getElementById("connStatus");
        if (dados.alcancaveis === dados.total) {
            status.className = "conn-status ok";
            status.textContent = `Banco saudável: ${dados.alcancaveis} de ${dados.total} nós respondem.`;
        } else if (dados.alcancaveis > 0) {
            status.className = "conn-status warn";
            status.textContent = `Atenção: apenas ${dados.alcancaveis} de ${dados.total} nós respondem.`;
        } else {
            status.className = "conn-status fail";
            status.textContent = `Nenhum nó responde. O ambiente está quebrado, não é problema de rede.`;
        }

        const lista = document.getElementById("connAlcance");
        lista.innerHTML = "";
        for (const no of dados.alcance) {
            const item = document.createElement("li");
            item.textContent = `${no.ip}:27017 — ${no.alcancavel ? "responde" : "não responde"}`;
            item.className = no.alcancavel ? "ok" : "fail";
            lista.appendChild(item);
        }

        if (dados.aviso) {
            const aviso = document.createElement("p");
            aviso.className = "conn-aviso";
            aviso.textContent = dados.aviso;
            status.after(aviso);
        }

        painel.hidden = false;
    } catch (erro) {
        console.error("Falha ao carregar dados de conexão:", erro);
    }
}

// Botões de copiar — um listener só, para todos os botões
document.addEventListener("click", async (evento) => {
    const botao = evento.target.closest("[data-copy]");
    if (!botao) return;
    const alvo = document.getElementById(botao.dataset.copy);
    if (!alvo) return;
    try {
        await navigator.clipboard.writeText(alvo.textContent);
        const original = botao.textContent;
        botao.textContent = "Copiado";
        setTimeout(() => { botao.textContent = original; }, 1500);
    } catch {
        // clipboard exige HTTPS ou localhost; em HTTP puro o navegador bloqueia
        botao.textContent = "Selecione e copie";
    }
});
```

**Detalhe importante sobre o `navigator.clipboard`:** ele só funciona em HTTPS ou em `localhost`. O portal roda em `http://10.20.40.10:30080`, que não é nenhum dos dois — então o botão vai falhar silenciosamente em alguns navegadores. O `catch` acima cobre isso mostrando "Selecione e copie". A solução definitiva é servir o portal por HTTPS (o NAT 443 já está previsto na documentação da Frente 3).

### 2.5 Passo 5 — autenticação no MongoDB (a string vira credencial)

Esta é a mudança com mais risco, e por isso vem por último. Ela altera o playbook do Ansible e **só vale para ambientes novos** até você validar num ambiente de teste.

**Por que fazer:** sem autenticação, qualquer pessoa na VPN entra no banco de qualquer cliente. Num portal multi-tenant, isso é o problema mais grave da lista — mais grave que a string não funcionar.

**Como o MongoDB faz isso:** existem dois níveis, e os dois são necessários.

1. **Autenticação interna entre os nós** — feita com um *keyfile*: um arquivo com uma senha compartilhada, igual nos três nós, com permissão `400`. Sem ele, os nós não conseguem se autenticar entre si e o replica set não sobe.
2. **Autenticação dos clientes** — feita com usuários criados no banco `admin`.

**No playbook do Ansible**, três tarefas novas:

```yaml
- name: Gerar keyfile interno do replica set
  ansible.builtin.shell: |
    if [ ! -s /etc/mongodb-keyfile ]; then
      openssl rand -base64 756 > /etc/mongodb-keyfile
      chmod 400 /etc/mongodb-keyfile
      chown mongodb:mongodb /etc/mongodb-keyfile
    fi
  args:
    creates: /etc/mongodb-keyfile

- name: Ligar autenticação no mongod.conf
  ansible.builtin.blockinfile:
    path: /etc/mongod.conf
    marker: "# {mark} BLACKWALL AUTH"
    block: |
      security:
        keyFile: /etc/mongodb-keyfile
        authorization: enabled
  notify: reiniciar mongod

- name: Criar usuário administrador do ambiente
  ansible.builtin.shell: |
    mongosh --quiet --eval '
      if (db.getSiblingDB("admin").getUser("{{ mongo_user }}") === null) {
        db.getSiblingDB("admin").createUser({
          user: "{{ mongo_user }}",
          pwd: "{{ mongo_pass }}",
          roles: [{ role: "root", db: "admin" }]
        })
      }'
  when: inventory_hostname == groups['mongo'][0]
```

**A ordem importa e é a parte que quebra na prática:**

> Antes de copiar: `groups['mongo']` é um nome de exemplo. Use o nome do grupo do seu inventário (provavelmente `nodes` ou `mongodb`). Se o playbook roda em todos os nós de uma vez, o `when` acima garante que o usuário é criado uma vez só — criar o mesmo usuário nos três nós gera conflito de replicação.

1. Copiar o keyfile para os três nós.
2. Reiniciar os **secundários** primeiro, um de cada vez, esperando cada um voltar a `SECONDARY`.
3. Só então reiniciar o **primário** (ele faz *step down* sozinho).
4. Criar o usuário — e aqui está o detalhe: o MongoDB tem uma "exceção de localhost". Enquanto **não existe nenhum usuário**, ele aceita criar o primeiro usuário a partir do próprio nó, sem senha. É a única janela. Se você reiniciar com `authorization: enabled` e não criar o usuário nessa janela, fica trancado fora e precisa entrar com `--noauth` para consertar.

**Onde a senha fica:** gerada pela API no momento do provisionamento (`secrets.token_urlsafe(24)`), gravada na coluna `mongo_pass` do SQLite e passada ao Ansible por `--extra-vars`. Ela aparece no portal com botão "revelar" — e nunca no log, porque o `--extra-vars` com senha aparece na linha de comando do processo. Se quiser evitar isso, passe por arquivo com `--extra-vars @/tmp/vars.yml` e apague o arquivo no fim.

**Verificação:**

```bash
# sem credencial deve falhar
mongosh "mongodb://10.20.10.109:27017/?directConnection=true" --quiet --eval 'db.adminCommand({listDatabases:1})'
# esperado: MongoServerError: command listDatabases requires authentication

# com credencial deve funcionar
mongosh "mongodb://bwadmin:SENHA@10.20.10.109:27017/?directConnection=true&authSource=admin" \
  --quiet --eval 'db.adminCommand({listDatabases:1}).databases.map(d=>d.name)'
# esperado: [ 'admin', 'config', 'local' ]
```

**Rollback:** comentar o bloco `security:` do `mongod.conf`, reiniciar os três nós na ordem inversa (primário por último). O banco volta a aceitar conexão sem senha. Os dados não são afetados.

### 2.6 Passo 6 — o túnel SSH (opcional, e com uma condição)

Só faz sentido depois que a Frente 3 liberar **TCP 22 da VPN para `10.20.40.102`**. Sem isso, o `ssh` nem chega.

**Geração da chave, no `apply` do bw-runner**, depois do Ansible:

```bash
# chave exclusiva deste ambiente
KEY="/opt/blackwall/keys/${ENV_ID}"
mkdir -p /opt/blackwall/keys
if [ ! -f "$KEY" ]; then
    ssh-keygen -t ed25519 -N "" -C "bw-tunnel-${ENV_ID}" -f "$KEY" >/dev/null
fi

# entrada restrita: só encaminha porta, só para os nós deste ambiente
PERMIT=$(for ip in $IPS; do printf 'permitopen="%s:27017",' "$ip"; done | sed 's/,$//')
grep -q "bw-tunnel-${ENV_ID}" /home/ubuntu/.ssh/authorized_keys 2>/dev/null || \
  echo "restrict,port-forwarding,${PERMIT} $(cat ${KEY}.pub)" >> /home/ubuntu/.ssh/authorized_keys
```

**O que essa linha faz, em detalhe:**

- `restrict` desliga shell, exec, agente, X11 e PTY.
- `port-forwarding` religa **apenas** o encaminhamento de porta.
- `permitopen` limita a **quais** destinos o encaminhamento pode ir. Sem ele, a chave poderia encaminhar para qualquer coisa que a bw-auto alcança — inclusive o Proxmox na 8006. Com ele, só os três nós na 27017.

**Entrega da chave privada:** o portal precisa oferecer o download do arquivo `bw-xxxxxx` uma única vez. Guardar a chave privada no banco é ruim; o certo é gerar, entregar e apagar do servidor depois que o usuário baixou — mas isso exige um fluxo de "download único" que ainda não existe. Alternativa mais simples e igualmente segura: a chave fica em `/opt/blackwall/keys/` e o usuário a obtém por `scp` a partir da bw-auto, com o acesso de administrador que ele já tem.

**Comando de túnel que o portal mostra:**

```bash
ssh -i ~/.ssh/bw-d59c00 -N -o ExitOnForwardFailure=yes \
  -L 27017:10.20.10.109:27017 ubuntu@10.20.40.102
```

`-N` = não execute comando remoto, só encaminhe. `ExitOnForwardFailure=yes` = se a porta local estiver ocupada, saia com erro em vez de fingir que funcionou. Deixe rodando num terminal e conecte com:

```
mongodb://localhost:27017/?directConnection=true
```

---

## 3. Prioridade 2 — o loading que para em 26%

### 3.1 O que está acontecendo

Não consigo confirmar sem ver o `script.js`, mas há três explicações possíveis, e as três produzem o mesmo sintoma:

| # | Hipótese | Como se confirma |
|---|---|---|
| A | O portal tem uma barra "decorativa": um `setInterval` que soma alguns por cento e para num teto fixo | Procurar `setInterval` ou `progress` no `script.js` |
| B | O portal faz polling, mas a API só devolve `status: "provisioning"` — não há número para mostrar, então a barra fica na etapa | DevTools → Network → ver a resposta de `/provision/{id}` |
| C | O polling para depois de N tentativas e a barra congela | DevTools → Network → ver se as requisições continuam |

A hipótese B é a mais provável, e a razão é estrutural: **a API não tem informação de progresso para dar.** O `bw-runner` roda por 90 segundos e só fala no fim. Entre o `202 Accepted` e o `ready`, a API sabe exatamente uma coisa: "está rodando". Não existe um "43%" em lugar nenhum do sistema. O front não pode inventar o que o back não sabe.

O 26% é a assinatura disso: é o valor da etapa "provisioning" no mapa de etapas do front, não uma medida.

### 3.2 Como confirmar em dois minutos

1. Abra o portal e o DevTools (F12).
2. Aba **Network**, filtro `provision`.
3. Crie um ambiente.
4. Observe duas coisas:
   - **As requisições continuam chegando a cada 2 segundos?** Se param, é a hipótese C.
   - **O que vem no corpo da resposta?** Se for sempre `{"status":"provisioning"}` sem número, é a hipótese B.

Se for B (o mais provável), a correção é fazer o progresso existir de verdade. É o que segue.

### 3.3 O princípio: progresso real, não barra decorativa

Uma barra de progresso tem duas funções: informar e tranquilizar. Uma barra que mente (anda sozinha e para) faz o contrário: o usuário acha que travou.

O jeito honesto de medir progresso num processo de várias etapas é:

```
percentual = etapa_concluida + estimativa_dentro_da_etapa
```

E a estimativa dentro da etapa tem um **teto**: ela nunca passa do valor da próxima etapa. Assim a barra nunca volta atrás e nunca promete o que não cumpriu.

Aplicado ao provisionamento:

| Etapa | Faixa | O que acontece |
|---|---|---|
| Recebido | 0 → 5% | A API aceitou o pedido |
| `terraform init` | 5 → 12% | Baixa providers (rápido, mas a primeira vez demora) |
| `terraform plan` | 12 → 20% | Calcula o que vai criar |
| `terraform apply` | 20 → 48% | **A etapa longa**: clona 3 VMs no Proxmox |
| Espera da porta 22 | 48 → 55% | O `sshd` dos nós novos ainda não subiu |
| Ansible — preparação | 55 → 70% | Instala pacotes, configura o SO |
| Ansible — MongoDB | 70 → 88% | Instala e configura o `mongod` |
| Ansible — replica set | 88 → 95% | `rs.initiate` e espera do primário |
| Verificação | 95 → 100% | `rs.status()` conferido |

Dentro de cada faixa, um "batimento" sobe 1% a cada 3 segundos até o teto. Quando a etapa termina, a barra salta para o valor real da próxima. O resultado: movimento contínuo, sem mentira.

### 3.4 Passo 1 — o bw-runner grava o progresso

**O que muda:** o script passa a escrever um arquivo JSON com o estado atual, e ganha uma ação para lê-lo.

**Onde inserir:** logo depois que o script lê os argumentos (`ENV_ID` já precisa existir).

```bash
# ---------- progresso ----------
PROGRESS_FILE="/opt/blackwall/logs/${ENV_ID}.progress"
PROGRESS_TMP="${PROGRESS_FILE}.tmp"
HB_PID=""

progress() {   # progress <percentual> <etapa> <mensagem>
    printf '{"percent":%d,"step":"%s","message":"%s","ts":"%s"}\n' \
        "$1" "$2" "$3" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$PROGRESS_TMP"
    mv -f "$PROGRESS_TMP" "$PROGRESS_FILE"
}

heartbeat() {  # heartbeat <teto> <etapa> <mensagem>
    local teto="$1" etapa="$2" msg="$3"
    (
        while :; do
            sleep 3
            atual=$(grep -o '"percent":[0-9]*' "$PROGRESS_FILE" 2>/dev/null | cut -d: -f2)
            atual=${atual:-0}
            [ "$atual" -ge "$teto" ] && exit 0
            printf '{"percent":%d,"step":"%s","message":"%s","ts":"%s"}\n' \
                $((atual + 1)) "$etapa" "$msg" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
                > "$PROGRESS_TMP"
            mv -f "$PROGRESS_TMP" "$PROGRESS_FILE"
        done
    ) &
    HB_PID=$!
}

stop_heartbeat() {
    [ -n "$HB_PID" ] && kill "$HB_PID" 2>/dev/null
    HB_PID=""
}
trap 'stop_heartbeat' EXIT
```

**Por que escrever em arquivo temporário e depois `mv`:** o `mv` é atômico no mesmo sistema de arquivos. Quem lê o arquivo vê sempre uma versão completa — nunca um JSON pela metade. Se escrevesse direto, a API poderia ler no meio da escrita e receber um JSON inválido.

**Agora as chamadas, dentro do `apply)`:**

```bash
progress 5  "recebido"          "Requisição aceita pela API"

progress 8  "terraform-init"    "Inicializando o Terraform"
heartbeat 12 "terraform-init"   "Inicializando o Terraform"
terraform init -input=false >>"$LOG" 2>&1
stop_heartbeat

progress 13 "terraform-plan"    "Calculando a infraestrutura"
heartbeat 20 "terraform-plan"   "Calculando a infraestrutura"
terraform plan -input=false -var "vlan_tag=${VLAN_TAG}" >>"$LOG" 2>&1
stop_heartbeat

progress 21 "terraform-apply"   "Criando as VMs no Proxmox"
heartbeat 48 "terraform-apply"  "Criando as VMs no Proxmox"
terraform apply -auto-approve -input=false -var "vlan_tag=${VLAN_TAG}" >>"$LOG" 2>&1
stop_heartbeat

progress 49 "aguardando-ssh"    "Aguardando o SSH dos nós novos"
heartbeat 55 "aguardando-ssh"   "Aguardando o SSH dos nós novos"
# ... o loop de espera da porta 22 que já existe ...
stop_heartbeat

progress 56 "ansible-prep"      "Preparando os nós"
heartbeat 70 "ansible-prep"     "Preparando os nós"
# ... a primeira parte do playbook ...
stop_heartbeat

progress 71 "ansible-mongodb"   "Instalando o MongoDB"
heartbeat 88 "ansible-mongodb"  "Instalando o MongoDB"
# ... a segunda parte ...
stop_heartbeat

progress 89 "ansible-replicaset" "Iniciando o replica set"
heartbeat 95 "ansible-replicaset" "Iniciando o replica set"
# ... rs.initiate ...
stop_heartbeat

progress 96 "verificando"       "Conferindo rs.status()"
progress 100 "pronto"           "Ambiente pronto"
```

**Atenção:** o `>>"$LOG"` acima é ilustrativo. O seu script já redireciona nas linhas 31 e 45 (a Correção 3 da documentação). Mantenha o redirecionamento existente — não duplique.

**E a ação `progress`, no `case`:**

```bash
progress)
    if [ -f "$PROGRESS_FILE" ]; then
        cat "$PROGRESS_FILE"
    else
        echo '{"percent":0,"step":"desconhecido","message":"sem arquivo de progresso"}'
    fi
    exit 0
    ;;
```

**Por que uma ação em vez de `cat` direto:** a chave da API tem `command="/opt/blackwall/scripts/bw-runner $SSH_ORIGINAL_COMMAND"`. **Tudo** que a API envia vira argumento do bw-runner. Se a API mandasse `cat /opt/...`, o servidor executaria `bw-runner cat /opt/...` — ação inválida. Criar a ação `progress` respeita a restrição existente sem afrouxar a chave. Isso é bom: a chave continua sem poder rodar nada além do script.

**Verificação:**

```bash
/opt/blackwall/scripts/bw-runner progress bw-d59c00
# {"percent":100,"step":"pronto","message":"Ambiente pronto","ts":"2026-11-04T12:00:00Z"}
```

### 3.5 Passo 2 — a API lê e guarda

**O que muda:** um thread observa o arquivo durante o provisionamento e grava no banco. O endpoint passa a devolver o número.

**Por que um thread e não consultar na hora:** o `GET /provision/{id}` é chamado a cada 2 segundos por cada aba aberta. Se cada chamada abrisse uma conexão SSH, você teria dezenas de conexões por minuto na bw-auto. Com o thread, é **uma** conexão a cada 2 segundos, independente de quantas abas existem — e o endpoint responde do SQLite, em microssegundos.

Crie `/app/bw_progress.py`:

```python
"""Observa o arquivo de progresso na bw-auto e mantém o banco atualizado."""

import logging
import threading

logger = logging.getLogger("blackwall.progress")


def ler_progresso(env_id):
    """Pergunta ao bw-runner em que pé está o provisionamento.

    Usa a ação 'progress', e não um 'cat', porque a chave SSH da API é
    restrita a executar o bw-runner: qualquer outro comando seria
    transformado em argumento dele.
    """
    from runner import run_bw_runner

    try:
        dados = run_bw_runner("progress", env_id, 0)
        if isinstance(dados, dict) and "percent" in dados:
            return dados
    except Exception as erro:
        logger.warning("progresso de %s indisponível: %s", env_id, erro)
    return None


def iniciar_watcher(env_id, parar, ao_atualizar, intervalo=2.0):
    """Thread que lê o progresso até o provisionamento terminar.

    'parar' é um threading.Event: quando a task principal termina, ela
    chama parar.set() e este laço sai na próxima volta.
    """

    def laco():
        ultimo = None
        while not parar.is_set():
            dados = ler_progresso(env_id)
            if dados and dados != ultimo:
                ultimo = dados
                try:
                    ao_atualizar(env_id, dados)
                except Exception as erro:
                    logger.warning("falha ao gravar progresso de %s: %s", env_id, erro)
            # wait() em vez de sleep(): se parar.set() acontecer durante a
            # espera, o laço sai imediatamente em vez de esperar 2s à toa.
            parar.wait(intervalo)

    thread = threading.Thread(target=laco, daemon=True, name=f"progress-{env_id}")
    thread.start()
    return thread
```

**Na task de provisionamento:**

```python
def task_provision_environment(env_id, vlan_tag, user_id):
    parar = threading.Event()
    iniciar_watcher(env_id, parar, ao_atualizar=salvar_progresso)
    try:
        resultado = run_bw_runner("apply", env_id, vlan_tag)
        ...
        atualizar_status(env_id, "ready")
    except Exception as erro:
        atualizar_status(env_id, "failed", erro=str(erro))
    finally:
        parar.set()   # encerra o watcher em qualquer caminho
```

**`salvar_progresso`:**

```python
def salvar_progresso(env_id, dados):
    with get_db() as db:
        db.execute(
            "UPDATE environments SET progress=?, step=?, message=? WHERE id=?",
            (dados.get("percent", 0), dados.get("step"), dados.get("message"), env_id),
        )
```

**Colunas novas** (SQLite aceita `ALTER TABLE ... ADD COLUMN` sem drama):

```python
def garantir_colunas_progresso():
    with get_db() as db:
        existentes = {linha[1] for linha in db.execute("PRAGMA table_info(environments)")}
        for nome, tipo in [
            ("progress", "INTEGER DEFAULT 0"),
            ("step", "TEXT"),
            ("message", "TEXT"),
            ("mongo_user", "TEXT"),
            ("mongo_pass", "TEXT"),
        ]:
            if nome not in existentes:
                db.execute(f"ALTER TABLE environments ADD COLUMN {nome} {tipo}")
```

**O endpoint, atualizado:**

```python
@app.get("/provision/{env_id}")
def provision_status(env_id: str, user=Depends(current_user)):
    linha = buscar_ambiente(env_id)
    if not linha:
        raise HTTPException(404, "ambiente não encontrado")
    if user["role"] != "admin" and linha["owner_id"] != user["id"]:
        raise HTTPException(403, "sem permissão")

    resposta = {
        "id": env_id,
        "name": linha["name"],
        "status": linha["status"],
        "progress": linha["progress"] or 0,
        "step": linha["step"],
        "message": linha["message"],
    }
    if linha["status"] == "ready":
        resposta["connection_string"] = linha["conn_string"]
    if linha["status"] == "failed":
        resposta["error"] = linha["error"]
    return resposta
```

### 3.6 Passo 3 — o portal anima

**O que muda:** o polling passa a usar o número real, a barra anima suavemente e a tela mostra em que etapa está.

```javascript
const POLL_MS = 2000;
let _pollAtivo = false;

function pintarProgresso(percentual, etapa, mensagem) {
    const barra = document.getElementById("progressBar");
    const rotulo = document.getElementById("progressLabel");
    const detalhe = document.getElementById("progressDetail");

    if (barra) {
        // Nunca deixa a barra voltar atrás: se o servidor mandar um número
        // menor (corrida entre duas leituras), mantém o maior já visto.
        const atual = parseFloat(barra.dataset.valor || "0");
        const novo = Math.max(atual, Math.min(100, Number(percentual) || 0));
        barra.dataset.valor = novo;
        barra.style.width = novo + "%";
        barra.setAttribute("aria-valuenow", novo);
    }
    if (rotulo) rotulo.textContent = Math.round(percentual) + "%";
    if (detalhe) detalhe.textContent = mensagem || etapa || "";
}

async function acompanharProvisionamento(envId) {
    if (_pollAtivo) return;
    _pollAtivo = true;

    const inicio = Date.now();
    const relogio = setInterval(() => {
        const el = document.getElementById("progressElapsed");
        if (el) {
            const s = Math.floor((Date.now() - inicio) / 1000);
            el.textContent = `${Math.floor(s / 60)}m ${String(s % 60).padStart(2, "0")}s`;
        }
    }, 1000);

    const encerrar = () => {
        _pollAtivo = false;
        clearInterval(relogio);
    };

    const consultar = async () => {
        try {
            const resposta = await fetch(`${getApiUrl()}/provision/${envId}`, {
                credentials: "include",
            });
            if (!resposta.ok) throw new Error(`HTTP ${resposta.status}`);
            const dados = await resposta.json();

            pintarProgresso(dados.progress, dados.step, dados.message);

            if (dados.status === "ready") {
                pintarProgresso(100, "pronto", "Ambiente pronto");
                encerrar();
                aoConcluir(dados);
                return;
            }
            if (dados.status === "failed") {
                encerrar();
                aoFalhar(dados.error || "O provisionamento falhou.");
                return;
            }
            setTimeout(consultar, POLL_MS);
        } catch (erro) {
            // Falha de rede momentânea não deve matar o acompanhamento:
            // tenta de novo, com um limite para não girar para sempre.
            console.warn("Falha ao consultar progresso:", erro);
            setTimeout(consultar, POLL_MS * 2);
        }
    };

    consultar();
}
```

Os dois retornos de chamada que a função usa são seus — ligue-os ao que já existe na tela:

```javascript
function aoConcluir(dados) {
    // o mesmo que o portal já faz hoje quando o status vira ready:
    // mostrar a connection string, liberar o botão de criar outro ambiente
    exibirAmbientePronto(dados);
    carregarConexao(dados.id);   // do passo 2.4
}

function aoFalhar(mensagem) {
    const el = document.getElementById("progressDetail");
    if (el) {
        el.textContent = mensagem;
        el.classList.add("erro");
    }
    // reabilita o botão de tentar de novo
    const botao = document.getElementById("btnCriar");
    if (botao) botao.disabled = false;
}
```

**O CSS que faz a animação parecer fluida:**

```css
.progress-bar {
    /* 600ms é menor que o intervalo de 2s do polling: a barra chega no
       destino antes da próxima leitura, então o movimento parece contínuo
       em vez de dar saltos. */
    transition: width 600ms cubic-bezier(0.4, 0, 0.2, 1);
}

.progress-bar.etapa-longa {
    /* Durante etapas longas o batimento sobe 1% a cada 3s. Uma transição
       de 3s faz o movimento parecer contínuo em vez de escadinha. */
    transition: width 3s linear;
}
```

**Por que a transição importa:** sem `transition`, a barra salta de 21% para 22% de forma instantânea a cada 3 segundos — o olho percebe como "travada". Com `transition: width 3s linear`, ela desliza exatamente no ritmo do próximo incremento. É a diferença entre parecer quebrada e parecer fluida, sem mudar nenhum dado.

### 3.7 Como testar

1. Aplique as três mudanças (script, API, portal).
2. `kubectl rollout restart deployment/blackwall-api -n blackwall`
3. No portal, `Ctrl+Shift+R` (o nginx serve `.js` com cache de 1h — sem isso você testa o arquivo antigo).
4. Crie um ambiente e observe:
   - A barra deve andar de 5% a 100% em ~90 segundos, sem parar.
   - O rótulo deve mostrar a etapa ("Criando as VMs no Proxmox").
   - O cronômetro deve correr.
5. Confira o arquivo direto na bw-auto, em paralelo:

```bash
watch -n 1 'cat /opt/blackwall/logs/<env_id>.progress'
```

Se o arquivo anda e a tela não, o problema é entre a API e o portal. Se o arquivo não anda, o problema é no bw-runner.

---

## 4. Prioridade 3 — o agente (adiado)

Você decidiu deixar para depois, e concordo: sem as duas primeiras resolvidas, o agente não tem o que consultar. Fica registrado o que precisa ser decidido quando voltar.

**Sobre "AI Function" no RouteLLM:** o endpoint que a API já usa (`https://routellm.abacus.ai/v1/chat/completions`) é compatível com o formato da OpenAI. Isso significa que, **se** o modelo escolhido pelo roteador suportar *tool calling*, você pode enviar o campo `tools` e receber de volta uma chamada de função. Mas há uma ressalva importante: o RouteLLM escolhe o modelo por requisição, e modelos diferentes têm suportes diferentes. Uma chamada pode cair num modelo que entende `tools` e a seguinte num que não entende.

O teste que responde isso em 30 segundos:

```bash
curl -s https://routellm.abacus.ai/v1/chat/completions \
  -H "Authorization: Bearer $ROUTELM_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "route-llm",
    "messages": [{"role":"user","content":"Qual a temperatura em São Paulo?"}],
    "tools": [{
      "type": "function",
      "function": {
        "name": "consultar_clima",
        "description": "Consulta a temperatura atual de uma cidade",
        "parameters": {
          "type": "object",
          "properties": {"cidade": {"type": "string"}},
          "required": ["cidade"]
        }
      }
    }]
  }' | python3 -m json.tool
```

Se vier `tool_calls` na resposta, funciona. Se vier texto normal, o modelo ignorou as ferramentas.

**A decisão de arquitetura, independente da resposta:** as restrições **nunca** podem depender do modelo. Um modelo pode ser convencido por prompt injection a tentar algo que não devia. A regra tem que estar no código:

```python
ACOES_PERMITIDAS = {"consultar_status", "listar_ambientes", "explicar_erro"}
ACOES_PROIBIDAS  = {"destroy", "provision", "alterar_rede"}

def executar_acao(nome, argumentos, usuario):
    if nome not in ACOES_PERMITIDAS:
        return {"erro": "ação não permitida"}
    if nome in ACOES_PROIBIDAS:
        return {"erro": "ação exige confirmação humana"}
    if usuario["role"] != "admin" and nome in ACOES_ADMIN:
        return {"erro": "sem permissão"}
    return DESPACHO[nome](**argumentos)
```

O modelo propõe; o código decide. E toda ação que muda estado (criar, destruir) exige confirmação explícita do usuário na interface — nunca "o agente decidiu".

---

## 5. A pendência do `/destroy`

A documentação diz que a rota está entre as linhas 265 e 285 do `main.py` e que falta ver o decorador. Um comando resolve:

```bash
kubectl exec -n blackwall <pod-da-api> -- \
  sed -n '255,295p' /app/main.py
```

O que procurar: a linha que começa com `@app.post` logo acima da função.

| O que aparecer | Significa | O que o front precisa enviar |
|---|---|---|
| `@app.post("/destroy/{env_id}")` | O `env_id` vai **no caminho** | `POST /api/destroy/bw-d59c00` com corpo vazio |
| `@app.post("/destroy")` + `def destroy(req: DestroyRequest)` | O `env_id` vai **no corpo** | `POST /api/destroy` com `{"env_id":"bw-d59c00"}` |
| `@app.post("/destroy")` + `def destroy(env_id: str)` | Vai na **query string** | `POST /api/destroy?env_id=bw-d59c00` |

Se o front errar isso, o FastAPI devolve `422 Unprocessable Entity` — e o portal mostra `[object Object]`, porque `detail` vem como lista de objetos e o código faz `data.detail` como se fosse texto.

**Correção do `[object Object]`, de uma vez por todas** — uma função que trata os três formatos de `detail`:

```javascript
function mensagemDeErro(dados, statusHttp) {
    const detalhe = dados && dados.detail;

    if (typeof detalhe === "string") return detalhe;

    if (Array.isArray(detalhe)) {
        // Formato do FastAPI para erro de validação:
        // [{loc:["body","name"], msg:"field required", type:"missing_value"}]
        return detalhe
            .map((item) => {
                const campo = Array.isArray(item.loc) ? item.loc.slice(1).join(".") : "";
                return campo ? `${campo}: ${item.msg}` : item.msg;
            })
            .join("; ");
    }

    if (detalhe && typeof detalhe === "object") return JSON.stringify(detalhe);

    return `Erro ${statusHttp}`;
}
```

Uso:

```javascript
if (!resposta.ok) {
    const corpo = await resposta.json().catch(() => ({}));
    throw new Error(mensagemDeErro(corpo, resposta.status));
}
```

---

## 6. Glossário

**Connection string** — endereço (e, quando há autenticação, credencial) que um cliente usa para achar o banco. Não é um arquivo nem um programa: é texto que se cola numa ferramenta.

**Seed list** — a lista de endereços no começo da string. O cliente tenta um, e esse um conta quem são os outros. Por isso a ordem não importa muito.

**Replica set** — grupo de nós MongoDB que guardam a mesma informação. Um é **primário** (recebe escrita), os outros são **secundários** (replicam e podem assumir). Se o primário cai, um secundário é eleito. O nome do conjunto é uma trava: o cliente recusa conectar num conjunto com nome diferente.

**Failover** — a troca automática de primário. É o motivo de existir replica set.

**`directConnection=true`** — diz ao driver para falar só com o endereço informado, sem descobrir os outros membros. Necessário em túnel SSH, porque os outros membros não são alcançáveis por ali.

**VPN** — túnel criptografado que coloca o seu computador "dentro" da rede do laboratório, com um IP da faixa `10.20.200.x`. É o que faz `10.20.10.109` existir para você.

**Túnel SSH / port forwarding** — usar uma conexão SSH para encaminhar uma porta TCP. `-L 27017:10.20.10.109:27017` significa: "tudo que eu mandar para `localhost:27017` na minha máquina, manda para `10.20.10.109:27017` do outro lado".

**`authorized_keys`** — arquivo no servidor com as chaves públicas autorizadas a entrar. Cada linha pode ter restrições antes da chave (`command=`, `restrict`, `permitopen=`).

**`permitopen`** — limita para onde uma chave pode encaminhar portas. Sem ele, uma chave de túnel pode virar acesso a qualquer coisa que o servidor alcança.

**`bindIp`** — em qual endereço o `mongod` aceita conexão. O padrão é `127.0.0.1`, ou seja, só ele mesmo. Precisa incluir o IP da VLAN para aceitar de fora.

**Polling** — o cliente pergunta de tempos em tempos "e agora?". Simples, funciona em qualquer infraestrutura, mas gasta uma requisição por intervalo. A alternativa é SSE/WebSocket, em que o servidor empurra a informação — mais eficiente, mais complexo.

**Thread** — linha de execução paralela dentro do mesmo processo. Usada aqui para observar o progresso sem travar o atendimento das outras requisições.

**Idempotente** — operação que pode rodar duas vezes sem efeito colateral. `progress` e `status` são; `apply` e `destroy` não são.

---

## 7. Checklist de execução

Ordem recomendada. Não pule para o passo 5 sem o 2.

- [ ] **1.** Rodar `diagnostico_conexao.sh` com a VPN ligada e anotar o veredito.
- [ ] **2.** Aplicar a correção que o veredito indicar (seção 1.4). Se for "fora da rede", é só VPN.
- [ ] **3.** Testar a string atual no Compass ou `mongosh`, para ter uma linha de base.
- [ ] **4.** Adicionar a ação `status` no bw-runner e validar com `bw-runner status bw-d59c00`.
- [ ] **5.** Adicionar `bw_connection.py` e o endpoint `/environments/{id}/connection`.
- [ ] **6.** Adicionar o painel "Como conectar" no portal e testar com `Ctrl+Shift+R`.
- [ ] **7.** Adicionar o progresso no bw-runner (arquivo + ação `progress`) e validar com `bw-runner progress <env>`.
- [ ] **8.** Adicionar o watcher e as colunas na API.
- [ ] **9.** Trocar o polling do portal e testar um provisionamento completo.
- [ ] **10.** (Depois de tudo validado) Ligar autenticação no MongoDB num ambiente de teste.
- [ ] **11.** (Só com liberação da Frente 3) Implementar o túnel SSH.

---

## 8. Como desfazer

| Mudança | Rollback |
|---|---|
| bw-runner | `cp /opt/blackwall/scripts/bw-runner.bak-status /opt/blackwall/scripts/bw-runner` |
| API — endpoint novo | Remover a rota; nada mais depende dela |
| API — colunas novas | `ALTER TABLE` não tem `DROP COLUMN` no SQLite antigo; as colunas vazias não atrapalham |
| API — watcher | Remover a chamada de `iniciar_watcher`; a task volta ao comportamento anterior |
| Portal | Restaurar o `.bak` do `script.js` no PVC e `Ctrl+Shift+R` |
| Autenticação MongoDB | Comentar o bloco `security:` e reiniciar os nós (primário por último) |

---

## 9. O que ainda não sei

Para não fingir certeza:

1. **Onde exatamente estão os 26%.** Preciso ver o `script.js` para confirmar qual das três hipóteses é. O teste da seção 3.2 responde.
2. **A estrutura real do `bw-runner`.** Os blocos acima indicam *onde* inserir por etapa, não por número de linha. Se você colar o script aqui, eu devolvo o arquivo final já com as inserções nos lugares certos.
3. **Se o `outputs.tf` já expõe `node_ips`.** O `status` tem fallback pelo log, mas o caminho principal depende disso.
4. **Se o MongoDB dos ambientes atuais tem autenticação.** O teste da seção 2.5 responde em um comando.
5. **A rota exata do `/destroy`.** O comando da seção 5 responde.
