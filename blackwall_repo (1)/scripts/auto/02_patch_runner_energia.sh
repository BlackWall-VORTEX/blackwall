#!/usr/bin/env bash
# ⚠️ ESCRITA CONTROLADA
# Patch do bw-runner para ações shutdown/start/restart no Proxmox.
# Modo padrão: --dry-run (não escreve).
# Modos: --apply (aplica) | --rollback (restaura backup mais recente).

set -u
set -o pipefail

RUNNER_PATH="/opt/blackwall/scripts/bw-runner"
SCRIPT_DIR="/opt/blackwall/scripts"
MODE="dry-run"
TS="$(date +%Y%m%d-%H%M%S)"
WORKDIR="$(mktemp -d)"
TMP_NEW="$WORKDIR/bw-runner.new"
BACKUP_DIR="$SCRIPT_DIR/bw-runner.bak-energia-$TS"

cleanup() { rm -rf "$WORKDIR" >/dev/null 2>&1 || true; }
trap cleanup EXIT

die() {
  echo "[ERRO] $*" >&2
  exit 1
}

info() {
  echo "[INFO] $*"
}

usage() {
  cat <<'USAGE'
Uso:
  02_patch_runner_energia.sh --dry-run   # padrão (não escreve)
  02_patch_runner_energia.sh --apply     # aplica patch
  02_patch_runner_energia.sh --rollback  # restaura backup mais recente
USAGE
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Comando obrigatório ausente: $1"
}

cp_priv() {
  local src="$1" dst="$2"
  if cp -a "$src" "$dst" 2>/dev/null; then
    return 0
  fi
  if command -v sudo >/dev/null 2>&1; then
    sudo cp -a "$src" "$dst"
    return $?
  fi
  return 1
}

mkdir_priv() {
  local d="$1"
  if mkdir -p "$d" 2>/dev/null; then
    return 0
  fi
  if command -v sudo >/dev/null 2>&1; then
    sudo mkdir -p "$d"
    return $?
  fi
  return 1
}

sha_priv() {
  local p="$1"
  if sha256sum "$p" 2>/dev/null; then
    return 0
  fi
  if command -v sudo >/dev/null 2>&1; then
    sudo sha256sum "$p"
    return $?
  fi
  return 1
}

runner_contains_actions() {
  if grep -qE '^[[:space:]]*shutdown\|start\|restart\)[[:space:]]*$' "$RUNNER_PATH"; then
    return 0
  fi
  grep -qE '^[[:space:]]*shutdown\)[[:space:]]*$' "$RUNNER_PATH" && \
  grep -qE '^[[:space:]]*start\)[[:space:]]*$' "$RUNNER_PATH" && \
  grep -qE '^[[:space:]]*restart\)[[:space:]]*$' "$RUNNER_PATH"
}

select_anchor_pattern() {
  local patterns=(
    '^[[:space:]]*destroy\)[[:space:]]*$'
    '^[[:space:]]*capacity\)[[:space:]]*$'
    '^[[:space:]]*apply-aws\)[[:space:]]*$'
  )
  local p c
  for p in "${patterns[@]}"; do
    c="$(grep -Ec "$p" "$RUNNER_PATH" || true)"
    if [[ "$c" == "1" ]]; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

make_backup() {
  info "Criando backup obrigatório em: $BACKUP_DIR"
  mkdir_priv "$BACKUP_DIR" || die "Falha ao criar diretório de backup"
  cp_priv "$RUNNER_PATH" "$BACKUP_DIR/bw-runner" || die "Falha ao copiar runner para backup"

  {
    sha_priv "$BACKUP_DIR/bw-runner" || die "Falha ao gerar checksum do backup"
    sha_priv "$RUNNER_PATH" || die "Falha ao gerar checksum do runner atual"
  } > "$WORKDIR/SHA256SUMS" || die "Falha ao montar SHA256SUMS"

  cp_priv "$WORKDIR/SHA256SUMS" "$BACKUP_DIR/SHA256SUMS" || die "Falha ao salvar SHA256SUMS"
  info "Backup concluído com checksum."
}

rollback_latest() {
  local latest
  latest="$(ls -1dt "$SCRIPT_DIR"/bw-runner.bak-energia-* 2>/dev/null | head -n1 || true)"
  [[ -n "$latest" ]] || die "Nenhum backup encontrado em $SCRIPT_DIR"
  [[ -f "$latest/bw-runner" ]] || die "Backup inválido: $latest/bw-runner ausente"

  info "Restaurando backup: $latest"
  cp_priv "$latest/bw-runner" "$RUNNER_PATH" || die "Falha ao restaurar runner"
  if ! bash -n "$RUNNER_PATH" 2>/dev/null; then
    die "Rollback restaurou arquivo com sintaxe inválida (verifique manualmente)"
  fi
  info "Rollback concluído com sucesso."
}

build_injected_block() {
  cat > "$WORKDIR/injected.block" <<'BLOCK'
  shutdown|start|restart)
    _bw_energy_action="${ACTION:-${1:-shutdown}}"
    _bw_env_id="${ENV_ID:-${2:-}}"

    _bw_energy_emit_json() {
      local ok="$1" action="$2" env_id="$3" changed="$4" unchanged="$5" failed="$6" msg="$7"
      python3 - "$ok" "$action" "$env_id" "$changed" "$unchanged" "$failed" "$msg" <<'PY'
import json, sys
ok = sys.argv[1].lower() == 'true'
action = sys.argv[2]
env_id = sys.argv[3]
changed = int(sys.argv[4])
unchanged = int(sys.argv[5])
failed = int(sys.argv[6])
msg = sys.argv[7]
out = {
  "ok": ok,
  "action": action,
  "env_id": env_id,
  "changed": changed,
  "unchanged": unchanged,
  "failed": failed,
  "message": msg,
}
print(json.dumps(out, ensure_ascii=False, separators=(",", ":")))
PY
    }

    _bw_energy_log() {
      local line="$1"
      local log_file="/opt/blackwall/logs/${_bw_env_id}.log"
      mkdir -p /opt/blackwall/logs >/dev/null 2>&1 || true
      printf '[%s] [energia:%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${_bw_energy_action}" "$line" >> "$log_file" 2>/dev/null || true
    }

    _bw_energy_fail() {
      local reason="${1:-erro-desconhecido}"
      _bw_energy_log "ERRO: ${reason}"
      _bw_energy_emit_json false "${_bw_energy_action}" "${_bw_env_id}" 0 0 1 "$reason"
      exit 0
    }

    _bw_energy_norm_base() {
      local base="$1"
      base="${base%/}"
      if [[ "$base" == *"/api2/json" ]]; then
        printf '%s' "$base"
      else
        printf '%s/api2/json' "$base"
      fi
    }

    _bw_energy_extract_from_files() {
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
              gsub(/^["\047[:space:]]+|["\047[:space:]]+$/, "", line)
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

    _bw_energy_resolve_auth() {
      _bw_energy_base=""
      _bw_energy_header=""

      if [[ -n "${PROXMOX_VE_ENDPOINT:-}" && -n "${PROXMOX_VE_TOKEN_ID:-}" && -n "${PROXMOX_VE_API_TOKEN:-}" ]]; then
        _bw_energy_base="$(_bw_energy_norm_base "$PROXMOX_VE_ENDPOINT")"
        if [[ "${PROXMOX_VE_API_TOKEN}" == PVEAPIToken=* ]]; then
          _bw_energy_header="Authorization: ${PROXMOX_VE_API_TOKEN}"
        elif [[ "${PROXMOX_VE_API_TOKEN}" == *"="* ]]; then
          _bw_energy_header="Authorization: PVEAPIToken=${PROXMOX_VE_API_TOKEN}"
        else
          _bw_energy_header="Authorization: PVEAPIToken=${PROXMOX_VE_TOKEN_ID}=${PROXMOX_VE_API_TOKEN}"
        fi
        return 0
      fi

      if [[ -n "${PROXMOX_VE_ENDPOINT:-}" && -n "${PROXMOX_VE_API_TOKEN:-}" ]]; then
        _bw_energy_base="$(_bw_energy_norm_base "$PROXMOX_VE_ENDPOINT")"
        if [[ "${PROXMOX_VE_API_TOKEN}" == PVEAPIToken=* ]]; then
          _bw_energy_header="Authorization: ${PROXMOX_VE_API_TOKEN}"
        else
          _bw_energy_header="Authorization: PVEAPIToken=${PROXMOX_VE_API_TOKEN}"
        fi
        return 0
      fi

      if [[ -n "${PM_API_URL:-}" && -n "${PM_API_TOKEN_ID:-}" && -n "${PM_API_TOKEN_SECRET:-}" ]]; then
        _bw_energy_base="$(_bw_energy_norm_base "$PM_API_URL")"
        _bw_energy_header="Authorization: PVEAPIToken=${PM_API_TOKEN_ID}=${PM_API_TOKEN_SECRET}"
        return 0
      fi

      local scan_files pm_url pm_id pm_secret
      scan_files="$(find /opt/blackwall -type f \( -name '*.tfvars' -o -name '*.tf' -o -name '*.env' \) 2>/dev/null || true)"
      if [[ -n "$scan_files" ]]; then
        pm_url="$(_bw_energy_extract_from_files "pm_api_url" "$scan_files" || true)"
        pm_id="$(_bw_energy_extract_from_files "pm_api_token_id" "$scan_files" || true)"
        pm_secret="$(_bw_energy_extract_from_files "pm_api_token_secret" "$scan_files" || true)"
        if [[ -n "$pm_url" && -n "$pm_id" && -n "$pm_secret" ]]; then
          _bw_energy_base="$(_bw_energy_norm_base "$pm_url")"
          _bw_energy_header="Authorization: PVEAPIToken=${pm_id}=${pm_secret}"
          return 0
        fi
      fi

      return 1
    }

    _bw_energy_collect_targets() {
      local env_dir="$1"
      python3 - "$env_dir" <<'PY'
import json, os, subprocess, sys

env_dir = sys.argv[1]
results = []
seen = set()


def add(node, vmid):
    node = (node or '').strip()
    vmid_s = str(vmid).strip()
    if not node or not vmid_s.isdigit():
        return
    key = (node, vmid_s)
    if key not in seen:
        seen.add(key)
        results.append(key)

# 1) tenta terraform output -json
try:
    proc = subprocess.run(
        ['terraform', f'-chdir={env_dir}', 'output', '-json'],
        text=True,
        capture_output=True,
        timeout=20,
        check=False,
    )
    if proc.returncode == 0 and proc.stdout.strip():
        out = json.loads(proc.stdout)
        node_val = None
        for nk in ('node', 'node_name', 'target_node', 'proxmox_node'):
            if nk in out and isinstance(out[nk], dict):
                node_val = str(out[nk].get('value') or '').strip() or node_val
        for k in ('vmid', 'vmids', 'node_vmids', 'vm_ids'):
            if k in out and isinstance(out[k], dict):
                val = out[k].get('value')
                if isinstance(val, list):
                    for it in val:
                        if isinstance(it, dict):
                            add(str(it.get('node') or node_val), it.get('vmid'))
                        else:
                            add(node_val, it)
                elif isinstance(val, dict):
                    for n, v in val.items():
                        if isinstance(v, list):
                            for one in v:
                                add(str(n), one)
                        else:
                            add(str(n), v)
                else:
                    add(node_val, val)
except Exception:
    pass

# 2) fallback: terraform.tfstate
state_path = os.path.join(env_dir, 'terraform.tfstate')
if os.path.isfile(state_path):
    try:
        with open(state_path, 'r', encoding='utf-8') as f:
            st = json.load(f)
        for res in st.get('resources', []) or []:
            if 'proxmox_virtual_environment_vm' not in str(res.get('type', '')):
                continue
            for inst in res.get('instances', []) or []:
                attrs = inst.get('attributes', {}) or {}
                node = attrs.get('node_name') or attrs.get('node') or ''
                vmid = attrs.get('vm_id') or attrs.get('vmid') or attrs.get('id')
                add(str(node), vmid)
    except Exception:
        pass

for node, vmid in results:
    print(f'{node}|{vmid}')
PY
    }

    _bw_energy_api_call() {
      local method="$1"
      local path="$2"
      local data="${3:-}"
      local url="${_bw_energy_base}${path}"
      if [[ -n "$data" ]]; then
        curl -kfsS --connect-timeout 5 --max-time 25 -X "$method" -H "${_bw_energy_header}" -H "Content-Type: application/x-www-form-urlencoded" --data "$data" "$url"
      else
        curl -kfsS --connect-timeout 5 --max-time 25 -X "$method" -H "${_bw_energy_header}" "$url"
      fi
    }

    _bw_energy_do_action() {
      local action="$1"
      local node="$2"
      local vmid="$3"
      local status="$4"

      case "$action" in
        shutdown)
          if [[ "$status" == "stopped" ]]; then
            echo "unchanged:ja-parada"
            return 0
          fi
          if _bw_energy_api_call POST "/nodes/${node}/qemu/${vmid}/status/shutdown" "" >/dev/null 2>&1; then
            echo "changed:shutdown-ok"
            return 0
          fi
          echo "failed:shutdown-falhou"
          return 0
          ;;
        start)
          if [[ "$status" == "running" ]]; then
            echo "unchanged:ja-rodando"
            return 0
          fi
          if _bw_energy_api_call POST "/nodes/${node}/qemu/${vmid}/status/start" "" >/dev/null 2>&1; then
            echo "changed:start-ok"
            return 0
          fi
          echo "failed:start-falhou"
          return 0
          ;;
        restart)
          if [[ "$status" == "running" ]]; then
            if _bw_energy_api_call POST "/nodes/${node}/qemu/${vmid}/status/reboot" "" >/dev/null 2>&1; then
              echo "changed:reboot-ok"
              return 0
            fi
            echo "failed:reboot-falhou"
            return 0
          fi
          if [[ "$status" == "stopped" ]]; then
            if _bw_energy_api_call POST "/nodes/${node}/qemu/${vmid}/status/start" "" >/dev/null 2>&1; then
              echo "changed:restart-iniciou-parada"
              return 0
            fi
            echo "failed:restart-start-falhou"
            return 0
          fi
          if _bw_energy_api_call POST "/nodes/${node}/qemu/${vmid}/status/reboot" "" >/dev/null 2>&1; then
            echo "changed:reboot-ok-status-${status}"
            return 0
          fi
          echo "failed:reboot-falhou-status-${status}"
          return 0
          ;;
      esac

      echo "failed:acao-invalida"
      return 0
    }

    [[ -n "${_bw_env_id}" ]] || _bw_energy_fail "env_id-ausente"
    _bw_env_dir="/opt/blackwall/environments/${_bw_env_id}"
    [[ -d "${_bw_env_dir}" ]] || _bw_energy_fail "env-dir-ausente:${_bw_env_dir}"

    if ! _bw_energy_resolve_auth; then
      _bw_energy_fail "credenciais-proxmox-indisponiveis"
    fi

    mapfile -t _bw_targets < <(_bw_energy_collect_targets "${_bw_env_dir}" 2>/dev/null || true)
    [[ ${#_bw_targets[@]} -gt 0 ]] || _bw_energy_fail "vmids-nao-encontrados-no-terraform:${_bw_env_dir}"

    _bw_changed=0
    _bw_unchanged=0
    _bw_failed=0

    for _bw_pair in "${_bw_targets[@]}"; do
      _bw_node="${_bw_pair%%|*}"
      _bw_vmid="${_bw_pair##*|}"
      if [[ -z "${_bw_node}" || -z "${_bw_vmid}" ]]; then
        _bw_failed=$((_bw_failed + 1))
        _bw_energy_log "par-invalido=${_bw_pair}"
        continue
      fi

      _bw_status_json="$(_bw_energy_api_call GET "/nodes/${_bw_node}/qemu/${_bw_vmid}/status/current" "" 2>/dev/null || true)"
      _bw_status="$(python3 -c 'import json,sys
raw=sys.stdin.read().strip()
try:
 o=json.loads(raw)
 d=o.get("data",{}) if isinstance(o,dict) else {}
 print((d.get("status") or "").strip())
except Exception:
 print("")
' <<< "${_bw_status_json}")"

      _bw_result="$(_bw_energy_do_action "${_bw_energy_action}" "${_bw_node}" "${_bw_vmid}" "${_bw_status}")"
      _bw_kind="${_bw_result%%:*}"
      _bw_msg="${_bw_result#*:}"

      case "${_bw_kind}" in
        changed)
          _bw_changed=$((_bw_changed + 1))
          ;;
        unchanged)
          _bw_unchanged=$((_bw_unchanged + 1))
          ;;
        *)
          _bw_failed=$((_bw_failed + 1))
          ;;
      esac

      _bw_energy_log "node=${_bw_node} vmid=${_bw_vmid} status=${_bw_status:-desconhecido} resultado=${_bw_result}"
    done

    if (( _bw_failed > 0 )); then
      _bw_energy_emit_json false "${_bw_energy_action}" "${_bw_env_id}" "${_bw_changed}" "${_bw_unchanged}" "${_bw_failed}" "alguns-vmids-falharam"
    else
      _bw_energy_emit_json true "${_bw_energy_action}" "${_bw_env_id}" "${_bw_changed}" "${_bw_unchanged}" 0 "ok"
    fi
    exit 0
    ;;

BLOCK
}

generate_patched_file() {
  local anchor_pattern="$1"

  build_injected_block

  awk -v anchor="$anchor_pattern" -v block_file="$WORKDIR/injected.block" '
    BEGIN {
      while ((getline line < block_file) > 0) {
        block = block line "\n"
      }
      close(block_file)
    }
    {
      if ($0 ~ anchor && inserted==0) {
        printf "%s", block
        inserted=1
      }
      print
    }
    END {
      if (inserted==0) exit 3
    }
  ' "$RUNNER_PATH" > "$TMP_NEW" || return 1

  return 0
}

parse_args() {
  if [[ $# -eq 0 ]]; then
    MODE="dry-run"
    return 0
  fi

  case "$1" in
    --dry-run) MODE="dry-run" ;;
    --apply) MODE="apply" ;;
    --rollback) MODE="rollback" ;;
    -h|--help) usage; exit 0 ;;
    *) die "Argumento inválido: $1" ;;
  esac
}

main() {
  need_cmd awk
  need_cmd grep
  need_cmd diff
  need_cmd bash
  need_cmd sha256sum
  need_cmd python3
  need_cmd curl

  parse_args "$@"

  [[ -f "$RUNNER_PATH" ]] || die "Runner não encontrado: $RUNNER_PATH"

  if [[ "$MODE" == "rollback" ]]; then
    rollback_latest
    exit 0
  fi

  if runner_contains_actions; then
    info "Runner já contém ações shutdown/start/restart (idempotente). Nenhuma alteração necessária."
    exit 0
  fi

  anchor_pattern="$(select_anchor_pattern || true)"
  [[ -n "$anchor_pattern" ]] || die "Não foi possível encontrar âncora única de dispatch (destroy/capacity/apply-aws). Nenhuma escrita foi feita."
  info "Âncora de inserção selecionada: $anchor_pattern"

  generate_patched_file "$anchor_pattern" || die "Falha ao gerar arquivo patchado a partir da âncora. Nenhuma escrita foi feita."

  if ! bash -n "$TMP_NEW"; then
    die "Patch gerado com sintaxe inválida; abortando sem escrita."
  fi

  echo
  info "Diff proposto:"
  diff -u "$RUNNER_PATH" "$TMP_NEW" || true

  if [[ "$MODE" == "dry-run" ]]; then
    echo
    info "Dry-run concluído. Nenhuma alteração foi aplicada."
    exit 0
  fi

  make_backup

  info "Aplicando patch no runner..."
  cp_priv "$TMP_NEW" "$RUNNER_PATH" || die "Falha ao gravar runner patchado."

  if ! bash -n "$RUNNER_PATH"; then
    echo "[ERRO] Sintaxe inválida após gravação. Iniciando rollback automático." >&2
    cp_priv "$BACKUP_DIR/bw-runner" "$RUNNER_PATH" || die "Rollback automático falhou ao restaurar runner"
    bash -n "$RUNNER_PATH" || die "Rollback restaurou arquivo com sintaxe inválida"
    die "Patch revertido automaticamente por falha de sintaxe."
  fi

  info "Patch aplicado com sucesso."
  info "Backup: $BACKUP_DIR"
  info "Para reverter: $0 --rollback"
}

main "$@"
