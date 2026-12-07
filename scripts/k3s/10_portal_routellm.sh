#!/usr/bin/env bash
# ⚠️ ESCRITA CONTROLADA
# Recoloca/diagnostica RouteLLM no agente de IA do portal BlackWall.
#
# Padrão: somente diagnóstico (não altera nada).
#
# Modos:
#   --apply     aplica ROUTELM_API_KEY no deployment (sem exibir valor)
#   --rollback  remove/restaura estado anterior sem ROUTELM_API_KEY
#   --test-only executa apenas teste autenticado de /assistant/chat
#
# Segurança:
# - NUNCA imprime a chave.
# - Não grava a chave em arquivo no host.
# - Backup é salvo sem ROUTELM_API_KEY.

set -u
set -o pipefail

NAMESPACE="blackwall"
DEPLOY_API="blackwall-api"
CONTAINER_API="api"
DEPLOY_PORTAL="blackwall-portal"
BACKUP_BASE="/home/ubuntu/blackwall_api_backups"
MODE="diag"
DO_REBUILD=0

API_USER="${API_USER:-}"
API_PASS="${API_PASS:-}"
ASSISTANT_MESSAGE="ping de diagnóstico RouteLLM"

LAST_CHAT_STATUS=""
LAST_CHAT_BODY=""
LAST_CHAT_PROVIDER_OK=0

usage() {
  cat <<'USAGE'
Uso:
  bash 10_portal_routellm.sh [opções]

Opções:
  --apply            Aplica ROUTELM_API_KEY no deployment blackwall-api.
  --rollback         Remove/restaura variável ROUTELM_API_KEY do deployment.
  --test-only        Executa apenas teste autenticado de /assistant/chat (sem alterar nada).
  --rebuild          Encadeia 03_build_rollout_v09.sh --reuse-build-dir (apenas quando necessário).
  --namespace <ns>   Namespace Kubernetes (padrão: blackwall).
  -h, --help         Exibe esta ajuda.

Variáveis de ambiente esperadas:
  API_USER            Usuário para autenticação no /auth/login (obrigatório no teste de chat).
  API_PASS            Senha para autenticação no /auth/login (obrigatório no teste de chat).
  ROUTELLM_API_KEY    Chave a ser aplicada (obrigatória no --apply).

Exemplo seguro para informar chave sem rastro no histórico:
  read -rsp "Chave RouteLLM: " ROUTELLM_API_KEY && export ROUTELLM_API_KEY

Exemplos:
  bash 10_portal_routellm.sh
  API_USER=admin API_PASS='***' bash 10_portal_routellm.sh --test-only
  API_USER=admin API_PASS='***' bash 10_portal_routellm.sh --apply
  bash 10_portal_routellm.sh --rollback
USAGE
}

log() { echo "[INFO] $*"; }
warn() { echo "[AVISO] $*"; }
err() { echo "[ERRO] $*" >&2; }
section() { echo; echo "===== $* ====="; }

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --apply)
        MODE="apply"
        shift
        ;;
      --rollback)
        MODE="rollback"
        shift
        ;;
      --test-only)
        MODE="test-only"
        shift
        ;;
      --rebuild)
        DO_REBUILD=1
        shift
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

  local mode_count=0
  [[ "$MODE" == "apply" ]] && mode_count=$((mode_count+1))
  [[ "$MODE" == "rollback" ]] && mode_count=$((mode_count+1))
  [[ "$MODE" == "test-only" ]] && mode_count=$((mode_count+1))
  if (( mode_count > 1 )); then
    err "Use apenas um modo entre --apply, --rollback, --test-only"
    exit 2
  fi
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    err "Comando obrigatório ausente: $1"
    return 1
  }
}

k() {
  kubectl -n "$NAMESPACE" "$@"
}

current_ts() {
  date +%Y%m%d-%H%M%S
}

safe_len() {
  local v="$1"
  echo "${#v}"
}

get_current_api_pod() {
  k get pods -l app=blackwall-api -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -n1
}

get_current_portal_pod() {
  k get pods -l app=blackwall-portal -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -n1
}

get_env_map() {
  k get deploy "$DEPLOY_API" -o jsonpath='{range .spec.template.spec.containers[?(@.name=="api")].env[*]}{.name}={.value}{"\n"}{end}' 2>/dev/null
}

get_current_env_value() {
  local env_map line
  env_map="$(get_env_map || true)"
  line="$(printf '%s\n' "$env_map" | grep '^ROUTELM_API_KEY=' | head -n1 || true)"
  if [[ -n "$line" ]]; then
    echo "${line#ROUTELM_API_KEY=}"
  fi
}

diagnose_env_presence() {
  section "Diagnóstico da variável ROUTELM_API_KEY no deployment"

  local image pod env_val
  image="$(k get deploy "$DEPLOY_API" -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].image}' 2>/dev/null || true)"
  pod="$(get_current_api_pod || true)"
  env_val="$(get_current_env_value || true)"

  if [[ -n "$image" ]]; then
    log "Imagem atual do deployment: $image"
  else
    warn "Não foi possível ler imagem atual do deployment $DEPLOY_API"
  fi

  if [[ -n "$pod" ]]; then
    log "Pod API em execução: $pod"
  else
    warn "Nenhum pod API Running encontrado"
  fi

  if [[ -n "$env_val" ]]; then
    local env_len
    env_len="$(safe_len "$env_val")"
    log "ROUTELM_API_KEY: CONFIGURADA (tamanho=${env_len})"
  else
    log "ROUTELM_API_KEY: AUSENTE"
  fi
}

confirm_openapi_routes() {
  section "Verificação de rotas /assistant/status e /assistant/chat no OpenAPI"

  local pod
  pod="$(get_current_api_pod || true)"
  if [[ -z "$pod" ]]; then
    warn "Sem pod API Running; não foi possível validar openapi.json"
    return 1
  fi

  k exec "$pod" -c "$CONTAINER_API" -- python3 - <<'PY'
import json
import urllib.request
import sys

url = "http://127.0.0.1:8000/openapi.json"
try:
    raw = urllib.request.urlopen(url, timeout=10).read().decode("utf-8", "replace")
    j = json.loads(raw)
except Exception as exc:
    print(f"[ERRO] Falha ao ler openapi.json: {exc}")
    sys.exit(1)

paths = j.get("paths", {})
checks = [
    ("/assistant/status", "GET"),
    ("/assistant/chat", "POST"),
]
all_ok = True
for path, method in checks:
    methods = {k.upper() for k in (paths.get(path) or {}).keys()}
    ok = method in methods
    print(f"{method} {path}: {'OK' if ok else 'AUSENTE'}")
    if not ok:
        all_ok = False

if not all_ok:
    sys.exit(2)
PY
  local rc=$?
  if (( rc != 0 )); then
    warn "Falha ao confirmar todas as rotas de assistant no OpenAPI"
    return "$rc"
  fi
  return 0
}

inspect_portal_script_capri() {
  section "Inspeção do script.js do portal (Capri/assistant)"

  local pod
  pod="$(get_current_portal_pod || true)"
  if [[ -z "$pod" ]]; then
    warn "Sem pod portal Running; não foi possível inspecionar script.js"
    return 1
  fi

  local snippet
  snippet="$(k exec "$pod" -- sh -lc '
FILE="/usr/share/nginx/html/script.js"
if [ ! -f "$FILE" ]; then
  echo "[ERRO] script.js não encontrado em $FILE"
  exit 3
fi
grep -nE -C 2 "capri|assistant|BlackWallCapri|setEnabled|/assistant/chat" "$FILE" | head -n 200
' 2>/dev/null || true)"

  if [[ -z "$snippet" ]]; then
    warn "Nenhum trecho Capri/assistant encontrado no script.js"
  else
    echo "$snippet"
  fi

  local has_chat=0 has_disabled=0
  if printf '%s' "$snippet" | grep -qi '/assistant/chat'; then
    has_chat=1
  fi
  if printf '%s' "$snippet" | grep -qi 'setEnabled(false)'; then
    has_disabled=1
  fi

  if (( has_chat == 1 )); then
    log "Veredito portal: há chamada/referência para /assistant/chat no script.js"
  elif (( has_disabled == 1 )); then
    warn "Veredito portal: Capri aparece desligada (setEnabled(false)) e sem referência clara de chamada /assistant/chat"
  else
    warn "Veredito portal: não foi possível confirmar chamada para /assistant/chat"
  fi

  return 0
}

check_health() {
  section "Validação /health"

  local pod
  pod="$(get_current_api_pod || true)"
  if [[ -z "$pod" ]]; then
    err "Sem pod API Running para validar /health"
    return 1
  fi

  k exec "$pod" -c "$CONTAINER_API" -- python3 - <<'PY'
import urllib.request
import sys

url = "http://127.0.0.1:8000/health"
try:
    body = urllib.request.urlopen(url, timeout=8).read().decode("utf-8", "replace")
    print(body)
except Exception as exc:
    print(f"[ERRO] Falha no /health: {exc}")
    sys.exit(1)
PY
  local rc=$?
  if (( rc != 0 )); then
    err "/health falhou"
    return 1
  fi
  log "/health OK"
  return 0
}

run_assistant_chat_test() {
  section "Teste autenticado real de /assistant/chat"

  LAST_CHAT_STATUS=""
  LAST_CHAT_BODY=""
  LAST_CHAT_PROVIDER_OK=0

  if [[ -z "$API_USER" || -z "$API_PASS" ]]; then
    warn "API_USER/API_PASS não definidos; pulando teste autenticado"
    warn "Exemplo: API_USER=admin API_PASS='***' bash 10_portal_routellm.sh --test-only"
    return 2
  fi

  local pod
  pod="$(get_current_api_pod || true)"
  if [[ -z "$pod" ]]; then
    err "Sem pod API Running para teste de /assistant/chat"
    return 1
  fi

  local out rc
  out="$({
    k exec -i "$pod" -c "$CONTAINER_API" -- python3 - "$API_USER" "$API_PASS" "$ASSISTANT_MESSAGE" <<'PY'
import json
import sys
import urllib.error
import urllib.request

user = sys.argv[1]
passwd = sys.argv[2]
message = sys.argv[3]
base = "http://127.0.0.1:8000"


def call(method, path, body=None, headers=None):
    h = {"Content-Type": "application/json"}
    if headers:
        h.update(headers)
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(base + path, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            return resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")


def parse(raw):
    try:
        return json.loads(raw)
    except Exception:
        return raw

status, raw = call("POST", "/auth/login", {"username": user, "password": passwd})
if status != 200:
    status2, raw2 = call("POST", "/auth/login", {"email": user, "password": passwd})
    if status2 == 200:
        status, raw = status2, raw2

print(f"LOGIN_STATUS={status}")
login_obj = parse(raw)
if status != 200:
    print("CHAT_STATUS=0")
    print("CHAT_PROVIDER_OK=0")
    print("CHAT_BODY={\"detail\":\"falha_login\"}")
    sys.exit(0)

token = None
if isinstance(login_obj, dict):
    token = login_obj.get("access_token") or login_obj.get("token")
if not token:
    print("CHAT_STATUS=0")
    print("CHAT_PROVIDER_OK=0")
    print("CHAT_BODY={\"detail\":\"login_sem_token\"}")
    sys.exit(0)

headers = {"Authorization": f"Bearer {token}"}
status, raw = call("POST", "/assistant/chat", {"message": message}, headers=headers)
body_obj = parse(raw)
provider_ok = 1
text_body = raw
if isinstance(body_obj, dict):
    reply = body_obj.get("reply")
    if isinstance(reply, str):
        text_body = reply
    else:
        text_body = json.dumps(body_obj, ensure_ascii=False)
else:
    text_body = str(body_obj)

if "Não foi possível contactar o provedor de IA" in text_body:
    provider_ok = 0

print(f"CHAT_STATUS={status}")
print(f"CHAT_PROVIDER_OK={provider_ok}")
print("CHAT_BODY=" + text_body.replace("\n", " "))
PY
  } 2>&1)"
  rc=$?

  echo "$out"

  if (( rc != 0 )); then
    err "Falha ao executar teste de /assistant/chat no pod"
    return 1
  fi

  LAST_CHAT_STATUS="$(printf '%s\n' "$out" | awk -F= '/^CHAT_STATUS=/{print $2}' | tail -n1)"
  LAST_CHAT_PROVIDER_OK="$(printf '%s\n' "$out" | awk -F= '/^CHAT_PROVIDER_OK=/{print $2}' | tail -n1)"
  LAST_CHAT_BODY="$(printf '%s\n' "$out" | sed -n 's/^CHAT_BODY=//p' | tail -n1)"

  if [[ -z "$LAST_CHAT_STATUS" ]]; then
    warn "Não foi possível extrair CHAT_STATUS do teste"
    return 1
  fi

  log "Resultado /assistant/chat: status=${LAST_CHAT_STATUS} provider_ok=${LAST_CHAT_PROVIDER_OK}"
  return 0
}

backup_deployment_without_key() {
  local ts bkp_dir dst
  ts="$(current_ts)"
  bkp_dir="${BACKUP_BASE}/routellm-${ts}"
  dst="${bkp_dir}/deployment-blackwall-api.before.yaml"
  mkdir -p "$bkp_dir" || {
    err "Falha ao criar diretório de backup: $bkp_dir"
    return 1
  }

  local raw
  raw="$(k get deploy "$DEPLOY_API" -o yaml 2>/dev/null)"
  if [[ -z "$raw" ]]; then
    err "Falha ao obter YAML do deployment para backup"
    return 1
  fi

  printf '%s\n' "$raw" | python3 - "$dst" <<'PY'
import re
import sys

out_path = sys.argv[1]
text = sys.stdin.read().splitlines()

res = []
skipping = False
skip_indent = None

for line in text:
    if not skipping and re.match(r"^\s*-\s*name:\s*ROUTELM_API_KEY\s*$", line):
        skipping = True
        skip_indent = len(line) - len(line.lstrip(" "))
        continue

    if skipping:
        indent = len(line) - len(line.lstrip(" "))
        # próximo item da lista env no mesmo nível encerra skip
        if re.match(r"^\s*-\s*name:\s*", line) and indent == skip_indent:
            skipping = False
            skip_indent = None
            res.append(line)
        elif line.strip() == "":
            # mantém linhas vazias fora do bloco apenas quando não há conteúdo sensível
            continue
        elif indent > (skip_indent if skip_indent is not None else 0):
            # linha do value/valueFrom da variável secreta
            continue
        else:
            skipping = False
            skip_indent = None
            res.append(line)
    else:
        res.append(line)

with open(out_path, "w", encoding="utf-8") as f:
    f.write("\n".join(res) + "\n")
PY

  if grep -q 'ROUTELM_API_KEY' "$dst"; then
    err "Backup inválido: chave ainda aparece no YAML sanitizado"
    return 1
  fi

  echo "[INFO] Backup do deployment salvo em: $dst" >&2
  echo "$dst"
  return 0
}

apply_routellm_env() {
  section "Aplicação da chave ROUTELM_API_KEY no deployment"

  if [[ -z "${ROUTELLM_API_KEY:-}" ]]; then
    err "ROUTELLM_API_KEY não definido no ambiente."
    err "Use sem deixar rastro no histórico:"
    err "read -rsp \"Chave RouteLLM: \" ROUTELLM_API_KEY && export ROUTELLM_API_KEY"
    return 2
  fi

  log "ROUTELLM_API_KEY recebido (tamanho=$(safe_len "$ROUTELLM_API_KEY"), valor mascarado=***)"

  local current
  current="$(get_current_env_value || true)"
  if [[ -n "$current" && "$current" == "$ROUTELLM_API_KEY" ]]; then
    log "ROUTELM_API_KEY já está configurada com o mesmo tamanho/valor. SKIP (idempotente)."
    return 0
  fi

  local backup_file
  backup_file="$(backup_deployment_without_key)" || return 1
  [[ -f "$backup_file" ]] || {
    err "Backup não encontrado após geração"
    return 1
  }

  # Não ecoar valor da chave. Somente executar atualização.
  if ! k set env "deployment/${DEPLOY_API}" "ROUTELM_API_KEY=${ROUTELLM_API_KEY}" >/dev/null; then
    err "Falha ao aplicar ROUTELM_API_KEY no deployment"
    return 1
  fi

  log "Variável aplicada (valor não exibido)."

  if ! k rollout status "deployment/${DEPLOY_API}" --timeout=180s; then
    err "Rollout não concluiu com sucesso"
    return 1
  fi

  if ! check_health; then
    return 1
  fi

  if ! run_assistant_chat_test; then
    return 1
  fi

  if [[ "$LAST_CHAT_PROVIDER_OK" != "1" ]]; then
    err "Teste de /assistant/chat retornou erro do provedor de IA (ou resposta inválida)."
    err "Trecho da resposta: ${LAST_CHAT_BODY:-<vazio>}"
    return 1
  fi

  log "Validação pós-apply OK: /assistant/chat sem erro do provedor."
  return 0
}

find_latest_routellm_backup() {
  ls -1dt "$BACKUP_BASE"/routellm-* 2>/dev/null | head -n1 || true
}

rollback_routellm_env() {
  section "Rollback da ROUTELM_API_KEY"

  local latest bkp_file
  latest="$(find_latest_routellm_backup)"
  bkp_file=""
  if [[ -n "$latest" && -f "$latest/deployment-blackwall-api.before.yaml" ]]; then
    bkp_file="$latest/deployment-blackwall-api.before.yaml"
  fi

  if [[ -n "$bkp_file" ]]; then
    log "Restaurando deployment a partir de backup: $bkp_file"
    if ! k apply -f "$bkp_file" >/dev/null; then
      err "Falha ao aplicar backup do deployment"
      return 1
    fi
  else
    warn "Backup anterior não encontrado; removendo variável diretamente via set env -"
    if ! k set env "deployment/${DEPLOY_API}" ROUTELM_API_KEY- >/dev/null; then
      err "Falha ao remover ROUTELM_API_KEY"
      return 1
    fi
  fi

  if ! k rollout status "deployment/${DEPLOY_API}" --timeout=180s; then
    err "Rollout não concluiu após rollback"
    return 1
  fi

  if ! check_health; then
    return 1
  fi

  local current
  current="$(get_current_env_value || true)"
  if [[ -n "$current" ]]; then
    warn "ROUTELM_API_KEY ainda aparece como presente após rollback"
  else
    log "ROUTELM_API_KEY removida/ausente após rollback"
  fi

  return 0
}

run_rebuild_if_requested() {
  if (( DO_REBUILD == 0 )); then
    return 0
  fi

  section "Rebuild/rollout opcional"
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [[ ! -f "$here/03_build_rollout_v09.sh" ]]; then
    err "03_build_rollout_v09.sh não encontrado em $here"
    return 1
  fi

  log "Executando: bash 03_build_rollout_v09.sh --reuse-build-dir"
  bash "$here/03_build_rollout_v09.sh" --reuse-build-dir
}

run_diagnostics() {
  section "Resumo inicial"
  echo "Namespace: $NAMESPACE"
  echo "Deployment API: $DEPLOY_API"
  echo "Deployment Portal: $DEPLOY_PORTAL"
  echo "Modo: $MODE"

  diagnose_env_presence || true
  confirm_openapi_routes || true
  inspect_portal_script_capri || true
  run_assistant_chat_test || true
}

main() {
  parse_args "$@"

  need_cmd kubectl || exit 1
  need_cmd python3 || exit 1

  if [[ "$MODE" == "test-only" ]]; then
    run_assistant_chat_test
    exit $?
  fi

  run_diagnostics

  case "$MODE" in
    diag)
      ;;
    apply)
      apply_routellm_env || exit $?
      run_rebuild_if_requested || exit $?
      ;;
    rollback)
      rollback_routellm_env || exit $?
      ;;
    *)
      err "Modo desconhecido: $MODE"
      exit 2
      ;;
  esac

  section "Fim"
  log "Execução concluída."
}

main "$@"
