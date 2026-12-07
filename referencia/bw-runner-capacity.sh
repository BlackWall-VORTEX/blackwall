#!/usr/bin/env bash
set -Eeuo pipefail

TOTAL_STEPS=8
RUNNER_PATH="/opt/blackwall/scripts/bw-runner"
BACKUP_DIR="/opt/blackwall/scripts"
TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_PATH="${BACKUP_DIR}/bw-runner.bak-capacity-${TS}"
TMP_FILE="$(mktemp)"
cleanup() {
  rm -f "${TMP_FILE}" || true
}
trap cleanup EXIT

log() {
  local step="$1"
  shift
  echo "[${step}/${TOTAL_STEPS}] $*"
}

if [[ ! -f "${RUNNER_PATH}" ]]; then
  log 1 "ERRO: arquivo não encontrado em ${RUNNER_PATH}."
  exit 1
fi

CAPACITY_BLOCK=$(cat <<'CAPACITY_EOF'
  capacity)
    _bw_cap_fail() {
      local reason="${1:-erro-desconhecido}"
      echo "{\"ok\":false,\"error\":\"${reason}\"}"
      exit 0
    }

    _bw_cap_emit() {
      local source="$1"
      local node="$2"
      local raw_json="$3"
      python3 - "$source" "$node" "$raw_json" <<'PY'
import json
import math
import sys

source = sys.argv[1]
node = sys.argv[2]
raw = sys.argv[3]

try:
    obj = json.loads(raw)
except Exception:
    print('{"ok":false,"error":"json-invalido"}')
    raise SystemExit(0)

if isinstance(obj, dict) and "data" in obj:
    obj = obj["data"]

if isinstance(obj, list):
    if not obj:
        print('{"ok":false,"error":"status-vazio"}')
        raise SystemExit(0)
    obj = obj[0]

if not isinstance(obj, dict):
    print('{"ok":false,"error":"status-invalido"}')
    raise SystemExit(0)

def to_int(value, default=0):
    try:
        if value is None:
            return default
        return int(float(value))
    except Exception:
        return default

cpu_total = to_int(obj.get("maxcpu"), 0)
cpu_frac = 0.0
try:
    cpu_frac = float(obj.get("cpu") or 0.0)
except Exception:
    cpu_frac = 0.0

cpu_used = int(round(cpu_frac * cpu_total)) if cpu_total > 0 else 0
cpu_used = max(0, min(cpu_used, cpu_total))
cpu_free = max(cpu_total - cpu_used, 0)

maxmem = to_int(obj.get("maxmem"), 0)
mem = to_int(obj.get("mem"), 0)
mem_total_mb = maxmem // (1024 * 1024)
mem_used_mb = mem // (1024 * 1024)
mem_free_mb = max(mem_total_mb - mem_used_mb, 0)

maxdisk = to_int(obj.get("maxdisk"), 0)
disk_used = to_int(obj.get("disk"), 0)

if maxdisk <= 0 and isinstance(obj.get("rootfs"), dict):
    rootfs = obj["rootfs"]
    maxdisk = to_int(rootfs.get("total"), 0)
    disk_used = to_int(rootfs.get("used"), 0)

disk_free_gb = max(maxdisk - disk_used, 0) // (1024 * 1024 * 1024)

out = {
    "ok": True,
    "source": source,
    "node": node,
    "cpu_total": cpu_total,
    "cpu_used": cpu_used,
    "cpu_free": cpu_free,
    "mem_total_mb": mem_total_mb,
    "mem_used_mb": mem_used_mb,
    "mem_free_mb": mem_free_mb,
    "disk_free_gb": disk_free_gb,
}
print(json.dumps(out, separators=(",", ":")))
PY
      exit 0
    }

    _bw_cap_first_node() {
      local raw="$1"
      python3 - "$raw" <<'PY'
import json
import sys
raw = sys.argv[1]
try:
    obj = json.loads(raw)
except Exception:
    print("")
    raise SystemExit(0)

if isinstance(obj, dict) and "data" in obj:
    obj = obj["data"]

if isinstance(obj, list) and obj:
    item = obj[0]
    if isinstance(item, dict):
        print(str(item.get("node") or ""))
        raise SystemExit(0)

if isinstance(obj, dict):
    print(str(obj.get("node") or ""))
    raise SystemExit(0)

print("")
PY
    }

    _bw_cap_norm_base() {
      local base="$1"
      base="${base%/}"
      if [[ "$base" == *"/api2/json" ]]; then
        printf '%s' "$base"
      else
        printf '%s/api2/json' "$base"
      fi
    }

    _bw_cap_try_api() {
      local source="$1"
      local endpoint="$2"
      local auth_header="$3"

      local base
      base="$(_bw_cap_norm_base "$endpoint")"

      local nodes_json node status_json
      nodes_json="$(curl -kfsS --connect-timeout 5 --max-time 20 -H "$auth_header" "${base}/nodes" 2>/dev/null || true)"
      [[ -n "$nodes_json" ]] || return 1

      node="$(_bw_cap_first_node "$nodes_json")"
      [[ -n "$node" ]] || return 1

      status_json="$(curl -kfsS --connect-timeout 5 --max-time 20 -H "$auth_header" "${base}/nodes/${node}/status/current" 2>/dev/null || true)"
      if [[ -z "$status_json" ]]; then
        status_json="$(curl -kfsS --connect-timeout 5 --max-time 20 -H "$auth_header" "${base}/nodes/${node}/status" 2>/dev/null || true)"
      fi
      [[ -n "$status_json" ]] || return 1

      _bw_cap_emit "$source" "$node" "$status_json"
      return 0
    }

    _bw_cap_try_pvesh() {
      command -v pvesh >/dev/null 2>&1 || return 1
      local nodes_json node status_json
      nodes_json="$(pvesh get /nodes --output-format json 2>/dev/null || true)"
      [[ -n "$nodes_json" ]] || return 1

      node="$(_bw_cap_first_node "$nodes_json")"
      [[ -n "$node" ]] || return 1

      status_json="$(pvesh get "/nodes/${node}/status" --output-format json 2>/dev/null || true)"
      if [[ -z "$status_json" ]]; then
        status_json="$(pvesh get "/nodes/${node}/status/current" --output-format json 2>/dev/null || true)"
      fi
      [[ -n "$status_json" ]] || return 1

      _bw_cap_emit "pvesh" "$node" "$status_json"
      return 0
    }

    _bw_cap_extract_from_files() {
      local key="$1"
      local files="$2"
      local val=""
      while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        val="$(awk -v want="$key" '
          BEGIN { IGNORECASE=1 }
          {
            line=$0
            sub(/[[:space:]]*#.*/,"",line)
            sub(/[[:space:]]*\/\/.*/,"",line)
            if (match(line, "^[[:space:]]*" want "[[:space:]]*[:=][[:space:]]*")) {
              sub("^[[:space:]]*" want "[[:space:]]*[:=][[:space:]]*", "", line)
              gsub(/^[\"'"'"'[:space:]]+|[\"'"'"'[:space:]]+$/, "", line)
              if (length(line) > 0) {
                print line
                exit
              }
            }
          }
        ' "$f" 2>/dev/null || true)"
        if [[ -n "$val" ]]; then
          printf '%s' "$val"
          return 0
        fi
      done <<< "$files"
      return 1
    }

    if _bw_cap_try_pvesh; then
      exit 0
    fi

    _bw_header_from_env=""
    if [[ -n "${PROXMOX_VE_ENDPOINT:-}" && -n "${PROXMOX_VE_API_TOKEN:-}" ]]; then
      if [[ "${PROXMOX_VE_API_TOKEN}" == PVEAPIToken=* ]]; then
        _bw_header_from_env="Authorization: ${PROXMOX_VE_API_TOKEN}"
      else
        _bw_header_from_env="Authorization: PVEAPIToken=${PROXMOX_VE_API_TOKEN}"
      fi
      if _bw_cap_try_api "api" "${PROXMOX_VE_ENDPOINT}" "${_bw_header_from_env}"; then
        exit 0
      fi
    fi

    if [[ -n "${PM_API_URL:-}" && -n "${PM_API_TOKEN_ID:-}" && -n "${PM_API_TOKEN_SECRET:-}" ]]; then
      _bw_header_from_env="Authorization: PVEAPIToken=${PM_API_TOKEN_ID}=${PM_API_TOKEN_SECRET}"
      if _bw_cap_try_api "api" "${PM_API_URL}" "${_bw_header_from_env}"; then
        exit 0
      fi
    fi

    _bw_scan_files="$(find /opt/blackwall -type f \( -name '*.tfvars' -o -name '*.tf' -o -name '*.env' \) 2>/dev/null || true)"
    if [[ -n "${_bw_scan_files}" ]]; then
      _bw_pm_url="$(_bw_cap_extract_from_files "pm_api_url" "${_bw_scan_files}" || true)"
      _bw_pm_id="$(_bw_cap_extract_from_files "pm_api_token_id" "${_bw_scan_files}" || true)"
      _bw_pm_secret="$(_bw_cap_extract_from_files "pm_api_token_secret" "${_bw_scan_files}" || true)"
      if [[ -n "${_bw_pm_url}" && -n "${_bw_pm_id}" && -n "${_bw_pm_secret}" ]]; then
        _bw_header_from_env="Authorization: PVEAPIToken=${_bw_pm_id}=${_bw_pm_secret}"
        if _bw_cap_try_api "tfvars" "${_bw_pm_url}" "${_bw_header_from_env}"; then
          exit 0
        fi
      fi
    fi

    _bw_cap_fail "capacity-unavailable"
    ;;
CAPACITY_EOF
)

log 2 "Verificando se a ação capacity já existe no bw-runner."
if grep -Eq '^[[:space:]]*capacity\)[[:space:]]*$' "${RUNNER_PATH}"; then
  log 3 "Ação capacity já existe; não será duplicada (idempotente)."
else
  log 3 "Criando backup obrigatório antes de alterar: ${BACKUP_PATH}"
  if ! sudo cp -a "${RUNNER_PATH}" "${BACKUP_PATH}"; then
    log 3 "ERRO: falha ao criar backup. Abortando sem alterar o arquivo."
    exit 1
  fi

  log 4 "Inserindo bloco capacity imediatamente antes de status)."
  if ! awk -v block="${CAPACITY_BLOCK}" '
    BEGIN { inserted=0 }
    {
      if ($0 ~ /^[[:space:]]*status\)[[:space:]]*$/ && inserted==0) {
        print block
        inserted=1
      }
      print
    }
    END {
      if (inserted==0) {
        exit 2
      }
    }
  ' "${RUNNER_PATH}" > "${TMP_FILE}"; then
    log 4 "ERRO: não foi possível inserir bloco capacity (âncora status) não encontrada."
    exit 1
  fi

  log 5 "Gravando patch no bw-runner com sudo."
  sudo cp "${TMP_FILE}" "${RUNNER_PATH}"
  log 5 "CAPACITY_ACTION_OK"
fi

log 6 "Validando sintaxe do bw-runner patchado com bash -n."
bash -n "${RUNNER_PATH}"
echo "SYNTAX_OK"

log 7 "Executando teste real: /opt/blackwall/scripts/bw-runner capacity"
CAPACITY_JSON="$(${RUNNER_PATH} capacity 2>&1 || true)"
if [[ -z "${CAPACITY_JSON}" ]]; then
  log 7 "ERRO: saída vazia ao executar capacity."
  echo '{"ok":false,"error":"saida-vazia"}'
else
  echo "${CAPACITY_JSON}" | tail -n 1
fi

log 8 "Concluído."
