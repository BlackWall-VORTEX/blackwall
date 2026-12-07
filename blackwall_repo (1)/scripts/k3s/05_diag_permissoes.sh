#!/usr/bin/env bash
# 🔍 SOMENTE LEITURA
# Diagnóstico de permissões das rotas /limits e /shutdown|/start|/restart no bw-k3s.

set -u
set -o pipefail

NAMESPACE="blackwall"
APP_DIR_DEFAULT="/opt/blackwall/api-v08/app"
APP_DIR_BUILD="/home/ubuntu/blackwall-api-build-0.8/app"
APP_DIR=""
MAIN_PY=""
RUNNER_PY=""
DB_PY=""
ENV_ID=""
API_USER=""
API_PASS_VAR="API_PASS"

usage() {
  cat <<'USAGE'
Uso:
  bash 05_diag_permissoes.sh [opções]

Opções:
  --env-id <id>           Environment ID para teste HTTP autenticado.
  --api-user <usuario>    Usuário para login no /auth/login.
  --api-pass-var <VAR>    Nome da variável de ambiente com a senha (padrão: API_PASS).
  --app-dir <dir>         Diretório app (main.py/runner.py/database.py). Se omitido, auto-detecta.
  --namespace <ns>        Namespace k8s (padrão: blackwall).
  -h, --help              Exibe esta ajuda.

Exemplo (sem expor senha no histórico):
  export API_PASS='***'
  bash 05_diag_permissoes.sh --api-user admin --env-id bw-155ac6
USAGE
}

log() { echo "[INFO] $*"; }
warn() { echo "[AVISO] $*"; }
err() { echo "[ERRO] $*" >&2; }
section() { echo; echo "===== $* ====="; }

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --env-id)
        ENV_ID="${2:-}"
        shift 2
        ;;
      --api-user)
        API_USER="${2:-}"
        shift 2
        ;;
      --api-pass-var)
        API_PASS_VAR="${2:-}"
        shift 2
        ;;
      --app-dir)
        APP_DIR="${2:-}"
        shift 2
        ;;
      --namespace)
        NAMESPACE="${2:-}"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        err "Argumento inválido: $1"
        usage
        exit 2
        ;;
    esac
  done
}

resolve_app_dir() {
  if [[ -n "$APP_DIR" ]]; then
    :
  elif [[ -f "${APP_DIR_DEFAULT}/main.py" && -f "${APP_DIR_DEFAULT}/runner.py" && -f "${APP_DIR_DEFAULT}/database.py" ]]; then
    APP_DIR="$APP_DIR_DEFAULT"
  elif [[ -f "${APP_DIR_BUILD}/main.py" && -f "${APP_DIR_BUILD}/runner.py" && -f "${APP_DIR_BUILD}/database.py" ]]; then
    APP_DIR="$APP_DIR_BUILD"
  else
    err "Não foi possível detectar APP_DIR automaticamente."
    err "Testado: ${APP_DIR_DEFAULT} e ${APP_DIR_BUILD}"
    return 1
  fi

  MAIN_PY="$APP_DIR/main.py"
  RUNNER_PY="$APP_DIR/runner.py"
  DB_PY="$APP_DIR/database.py"

  [[ -f "$MAIN_PY" ]] || { err "Arquivo ausente: $MAIN_PY"; return 1; }
  [[ -f "$RUNNER_PY" ]] || { err "Arquivo ausente: $RUNNER_PY"; return 1; }
  [[ -f "$DB_PY" ]] || { err "Arquivo ausente: $DB_PY"; return 1; }
  return 0
}

print_context() {
  local file="$1" pattern="$2" label="$3"
  section "$label"
  if ! grep -nE -C 15 "$pattern" "$file"; then
    warn "Nenhuma ocorrência para padrão: $pattern"
  fi
}

extract_code_blocks() {
  section "Blocos completos (auth, rotas e _bw_call_runner_power)"
  python3 - "$MAIN_PY" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
lines = text.splitlines()


def print_block(start, end, title):
    print(f"\n--- {title} ({path}:{start+1}-{end}) ---")
    for i in range(start, end):
        print(f"{i+1:5d}: {lines[i]}")


def find_def(name):
    pat = re.compile(rf"^def\s+{re.escape(name)}\s*\(", re.M)
    m = pat.search(text)
    if not m:
        return None
    start = text[:m.start()].count("\n")
    end = len(lines)
    for i in range(start + 1, len(lines)):
        if re.match(r"^(def\s+|@app\.|class\s+|# >>>)", lines[i]):
            end = i
            break
    return start, end


def find_route(decorator):
    idx = None
    for i, ln in enumerate(lines):
        if decorator in ln:
            idx = i
            break
    if idx is None:
        return None

    start = idx
    end = len(lines)
    for j in range(idx + 1, len(lines)):
        if j > idx and re.match(r"^@app\.|^# >>>", lines[j]):
            end = j
            break
    return start, end

# Dependências de autorização
for fn in ["get_current_user", "require_admin", "require_active_user"]:
    b = find_def(fn)
    if b:
        print_block(*b, f"função {fn}")

# Funções que levantam 403 explicitamente
for fn in re.findall(r"^def\s+([a-zA-Z0-9_]+)\s*\(.*?\):", text, flags=re.M):
    b = find_def(fn)
    if not b:
        continue
    s, e = b
    body = "\n".join(lines[s:e])
    if "status_code=403" in body or "Ação não permitida" in body:
        print_block(s, e, f"função com 403: {fn}")

# Modelo Pydantic do /limits
for cls in re.findall(r"^class\s+([A-Za-z0-9_]+)\(BaseModel\):", text, flags=re.M):
    m = re.search(rf"^class\s+{re.escape(cls)}\(BaseModel\):", text, flags=re.M)
    if not m:
        continue
    s = text[:m.start()].count("\n")
    e = len(lines)
    for i in range(s + 1, len(lines)):
        if re.match(r"^class\s+|^def\s+|^@app\.", lines[i]):
            e = i
            break
    body = "\n".join(lines[s:e])
    if any(k in body for k in ["vcpu", "memory_gb", "storage_gb", "limit"]):
        print_block(s, e, f"modelo Pydantic candidato: {cls}")

# Rotas alvo
routes = [
    '@app.patch("/environments/{env_id}/limits")',
    '@app.post("/environments/{env_id}/shutdown")',
    '@app.post("/environments/{env_id}/start")',
    '@app.post("/environments/{env_id}/restart")',
]
for dec in routes:
    b = find_route(dec)
    if b:
        print_block(*b, f"rota {dec}")
    else:
        print(f"\n--- rota {dec} NÃO encontrada ---")

# _bw_call_runner_power
b = find_def("_bw_call_runner_power")
if b:
    print_block(*b, "função _bw_call_runner_power")
else:
    print("\n--- função _bw_call_runner_power NÃO encontrada ---")
PY
}

extract_owner_admin_schema() {
  section "Como a API identifica admin e dono (schema + consultas)"
  python3 - "$DB_PY" "$MAIN_PY" <<'PY'
import re
import sys
from pathlib import Path

db = Path(sys.argv[1]).read_text(encoding="utf-8")
main = Path(sys.argv[2]).read_text(encoding="utf-8")


def table_columns(sql_text, table):
    m = re.search(rf"CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+{table}\s*\((.*?)\)\s*", sql_text, flags=re.I|re.S)
    if not m:
        return []
    cols = []
    for raw in m.group(1).splitlines():
        line = raw.strip().rstrip(",")
        if not line or line.startswith("--"):
            continue
        head = line.split()[0].strip('"`[]')
        if head.upper() in {"PRIMARY", "UNIQUE", "FOREIGN", "CONSTRAINT", "CHECK"}:
            continue
        cols.append(head)
    return cols

env_cols = table_columns(db, "environments")
usr_cols = table_columns(db, "users")
print("[schema] columns environments:", ", ".join(env_cols) if env_cols else "(não encontrado)")
print("[schema] columns users:", ", ".join(usr_cols) if usr_cols else "(não encontrado)")

print("\n[consultas no main.py envolvendo environments/users]")
for i, ln in enumerate(main.splitlines(), 1):
    if "environments" in ln or "users" in ln or "require_admin" in ln or "get_current_user" in ln:
        if any(k in ln.lower() for k in ["select", "update", "where", "require_admin", "get_current_user", "owner", "user_id", "created_by", "role", "admin"]):
            print(f"{i:5d}: {ln}")
PY
}

extract_runner_chain() {
  section "Cadeia API -> bw-runner (não Proxmox direto)"
  if ! grep -nE -C 20 'def _bw_call_runner_power|def run_bw_runner|paramiko|SSH|bw-auto|/opt/blackwall/scripts/bw-runner' "$MAIN_PY"; then
    warn "Não encontrei padrões no main.py para _bw_call_runner_power/SSH."
  fi
  if ! grep -nE -C 20 'def run_bw_runner|paramiko|ssh|bw-auto|/opt/blackwall/scripts/bw-runner' "$RUNNER_PY"; then
    warn "Não encontrei padrões no runner.py para cadeia SSH."
  fi
}

extract_portal_snippets() {
  section "Portal script.js no pod (body do resize e renderização de erro)"
  local pod
  pod="$(kubectl -n "$NAMESPACE" get pods -l app=blackwall-portal -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -z "$pod" ]]; then
    warn "Pod do portal não encontrado no namespace $NAMESPACE"
    return
  fi
  echo "Pod portal: $pod"
  kubectl -n "$NAMESPACE" exec "$pod" -- sh -lc '
set +e
FILE="/usr/share/nginx/html/script.js"
if [ ! -f "$FILE" ]; then
  echo "[ERRO] script.js não encontrado em $FILE"
  exit 0
fi
echo "-- ocorrências relevantes --"
grep -nE -C 10 "endpointAttempts|/limits|/resize|Falha ao|\[object Object\]|attemptedSuffix|detail|SALVAR LIMITES|ALTERAR HARDWARE|environmentFetch" "$FILE" | head -n 260
' 2>&1 || warn "Falha ao extrair snippet do portal"
}

http_authenticated_probe() {
  section "Teste HTTP autenticado na API local (status + detail por rota)"

  local pass_val
  pass_val="${!API_PASS_VAR-}"

  if [[ -z "$API_USER" || -z "$pass_val" ]]; then
    warn "Credenciais não informadas; pulando teste autenticado."
    warn "Para executar: export ${API_PASS_VAR}='***' && bash 05_diag_permissoes.sh --api-user <user> [--env-id <id>]"
    return
  fi

  local pod
  pod="$(kubectl -n "$NAMESPACE" get pods -l app=blackwall-api -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -z "$pod" ]]; then
    warn "Pod da API não encontrado no namespace $NAMESPACE"
    return
  fi

  echo "Pod API: $pod"
  kubectl -n "$NAMESPACE" exec -i "$pod" -c api -- python3 - "$API_USER" "$pass_val" "$ENV_ID" <<'PY'
import json
import sys
import urllib.error
import urllib.request

user = sys.argv[1]
passwd = sys.argv[2]
env_id = sys.argv[3].strip()
base = "http://127.0.0.1:8000"


def req(method, path, body=None, headers=None):
    data = None
    h = {"Content-Type": "application/json"}
    if headers:
        h.update(headers)
    if body is not None:
        data = json.dumps(body).encode("utf-8")
    r = urllib.request.Request(base + path, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(r, timeout=15) as resp:
            raw = resp.read().decode("utf-8", "replace")
            return resp.status, raw
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        return e.code, raw


def parse_body(raw):
    try:
        return json.loads(raw)
    except Exception:
        return raw[:300]


def print_result(label, status, raw):
    parsed = parse_body(raw)
    detail = None
    if isinstance(parsed, dict):
        detail = parsed.get("detail")
    print(f"{label}: status={status}")
    print(f"  detail={detail!r}")
    if not isinstance(parsed, dict):
        print(f"  body={parsed!r}")
    else:
        preview = {k: parsed.get(k) for k in ["message", "error", "status", "accepted", "ok"] if k in parsed}
        print(f"  body_keys={list(parsed.keys())[:12]} preview={preview}")

# login com tentativas de payload
login_payloads = [
    {"username": user, "password": passwd},
    {"email": user, "password": passwd},
    {"login": user, "password": passwd},
]
login_status = None
login_raw = ""
for payload in login_payloads:
    login_status, login_raw = req("POST", "/auth/login", payload)
    if login_status == 200:
        break

print_result("POST /auth/login", login_status, login_raw)
if login_status != 200:
    print("[FIM] login não autenticou; não foi possível testar rotas protegidas.")
    sys.exit(0)

login_json = parse_body(login_raw)
token = None
if isinstance(login_json, dict):
    token = login_json.get("access_token") or login_json.get("token")
if not token:
    print("[FIM] resposta de login sem token reconhecido.")
    sys.exit(0)

headers = {"Authorization": f"Bearer {token}"}

if not env_id:
    s, raw = req("GET", "/environments", headers=headers)
    print_result("GET /environments", s, raw)
    if s == 200:
        parsed = parse_body(raw)
        if isinstance(parsed, list) and parsed:
            first = parsed[0]
            if isinstance(first, dict):
                env_id = str(first.get("id") or "").strip()

if not env_id:
    print("[FIM] env_id não informado e não foi possível detectar automaticamente.")
    sys.exit(0)

print(f"env_id_em_teste={env_id}")

checks = [
    ("PATCH", f"/environments/{env_id}/limits", {"vcpu": 3, "memory_gb": 6, "storage_gb": 33}),
    ("POST", f"/environments/{env_id}/shutdown", {}),
    ("POST", f"/environments/{env_id}/start", {}),
    ("POST", f"/environments/{env_id}/restart", {}),
]

for m, p, b in checks:
    s, raw = req(m, p, b, headers)
    print_result(f"{m} {p}", s, raw)
PY
}

main() {
  parse_args "$@"

  section "Resumo"
  echo "Namespace: $NAMESPACE"
  echo "ENV_ID: ${ENV_ID:-<auto>}"
  echo "API_USER: ${API_USER:-<não informado>}"
  echo "API_PASS_VAR: $API_PASS_VAR"

  if ! resolve_app_dir; then
    err "Sem APP_DIR válido; diagnóstico parcial (somente cluster/pod) será tentado."
  else
    section "Arquivos de origem"
    echo "APP_DIR=$APP_DIR"
    echo "MAIN_PY=$MAIN_PY"
    echo "RUNNER_PY=$RUNNER_PY"
    echo "DB_PY=$DB_PY"

    print_context "$MAIN_PY" 'Ação não permitida|status_code=403|require_admin|get_current_user|require_' "main.py: 403 / dependências"
    print_context "$RUNNER_PY" 'Ação não permitida|status_code=403|require_admin|get_current_user|require_' "runner.py: 403 / dependências"

    extract_owner_admin_schema
    extract_code_blocks
    extract_runner_chain
  fi

  extract_portal_snippets
  http_authenticated_probe

  section "Conclusão esperada"
  echo "- Se houver 403 \"Ação não permitida\" nas rotas de energia/limits com usuário dono, a negação vem da API (autorização), não da cadeia SSH Proxmox."
  echo "- O trecho _bw_call_runner_power + run_bw_runner comprova se a API chama bw-auto por SSH (paramiko)."
  echo "- O trecho do script.js mostra por que o resize exibe [object Object] (renderização de detail estruturado)."
}

main "$@"
