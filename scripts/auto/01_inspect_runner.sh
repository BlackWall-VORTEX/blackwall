#!/usr/bin/env bash
# 🔍 SOMENTE LEITURA
# Inspeção defensiva do bw-runner na bw-auto.
# Não escreve, não reinicia, não aplica nada.

set -u
set -o pipefail

RUNNER_PATH="/opt/blackwall/scripts/bw-runner"
ENV_ROOT="/opt/blackwall/environments"
ENV_ID=""

usage() {
  cat <<'EOF'
Uso:
  bash 01_inspect_runner.sh [--env-id <ENV_ID>]

Opções:
  -e, --env-id   ID do ambiente em /opt/blackwall/environments
  -h, --help     Mostra esta ajuda
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -e|--env-id)
        shift
        [[ $# -gt 0 ]] || { echo "[ERRO] --env-id exige um valor"; exit 2; }
        ENV_ID="$1"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --)
        shift
        break
        ;;
      -*)
        echo "[ERRO] Opção inválida: $1"
        usage
        exit 2
        ;;
      *)
        if [[ -z "$ENV_ID" ]]; then
          ENV_ID="$1"
          shift
        else
          echo "[ERRO] Argumento inesperado: $1"
          usage
          exit 2
        fi
        ;;
    esac
  done

  if [[ $# -gt 0 ]]; then
    echo "[ERRO] Argumentos extras não reconhecidos: $*"
    usage
    exit 2
  fi
}

section() {
  echo
  echo "==== $1 ===="
}

warn() {
  echo "[AVISO] $*"
}

parse_args "$@"

if [[ ! -f "$RUNNER_PATH" ]]; then
  echo "[ERRO] Runner não encontrado: $RUNNER_PATH"
  exit 1
fi

section "1) Integridade e permissões do bw-runner"
sha256sum "$RUNNER_PATH"
ls -l "$RUNNER_PATH"

section "2) Ações aceitas (detecção por case/if)"
echo "-- labels de case (padrão: acao)) --"
grep -nE '^[[:space:]]*[a-zA-Z0-9_-]+\)[[:space:]]*$' "$RUNNER_PATH" || true

echo
echo "-- comparações de ação (if/case) --"
grep -nE '(ACTION|action|\$1|SSH_ORIGINAL_COMMAND).*(==|=~|case|in)|\b(apply|destroy|capacity|shutdown|start|restart|stop|delete)\b' "$RUNNER_PATH" || true

extract_case_block() {
  local label="$1"
  awk -v label="$label" '
    BEGIN { inblk=0 }
    {
      if ($0 ~ "^[[:space:]]*" label "\\)[[:space:]]*$") {
        inblk=1
      }
      if (inblk==1) {
        print
        if ($0 ~ "^[[:space:]]*;;[[:space:]]*$") {
          exit
        }
      }
    }
  ' "$RUNNER_PATH"
}

mask_secrets() {
  sed -E \
    -e 's/(Authorization:[[:space:]]*)([^"[:space:]]+)/\1***MASKED***/g' \
    -e 's/(PVEAPIToken=)[^"[:space:]]+/\1***MASKED***/g' \
    -e 's/(TOKEN|SECRET|PASSWORD|PASS|KEY)([[:space:]]*[:=][[:space:]]*)[^"[:space:]]+/\1\2***MASKED***/Ig'
}

section "3) Handler completo de capacity (com mascaramento de segredo)"
cap_block="$(extract_case_block capacity || true)"
if [[ -n "$cap_block" ]]; then
  printf '%s\n' "$cap_block" | mask_secrets
else
  warn "Handler 'capacity' não encontrado por padrão de case."
fi

section "4) Handler completo de destroy"
destroy_block="$(extract_case_block destroy || true)"
if [[ -n "$destroy_block" ]]; then
  printf '%s\n' "$destroy_block"
else
  warn "Handler 'destroy' não encontrado por padrão de case."
fi

section "5) Como o runner descobre VMIDs de um ambiente (evidências no código)"
echo "-- linhas relacionadas a vmid/state/terraform output/environments --"
grep -nE 'vmid|VMID|terraform|output|state|tfstate|/opt/blackwall/environments|node_count|nodes' "$RUNNER_PATH" || true

if [[ -z "$ENV_ID" ]]; then
  ENV_ID="$(find "$ENV_ROOT" -mindepth 2 -maxdepth 2 \( -name 'main.tf' -o -name 'terraform.tfstate' \) -printf '%h\n' 2>/dev/null | sort -u | head -n1 | xargs -r basename)"
fi

if [[ -n "$ENV_ID" && -d "$ENV_ROOT/$ENV_ID" ]]; then
  section "6) Evidências do ambiente detectado: $ENV_ID"
  ENV_DIR="$ENV_ROOT/$ENV_ID"
  echo "Diretório: $ENV_DIR"
  find "$ENV_DIR" -maxdepth 2 -type f \( -name '*.tf' -o -name '*.tfstate' -o -name '*.tfvars' -o -name '*.json' \) | sort || true

  if command -v terraform >/dev/null 2>&1; then
    if [[ -f "$ENV_DIR/terraform.tfstate" || -d "$ENV_DIR/.terraform" ]]; then
      echo
      echo "-- terraform output -json (somente leitura; pode falhar se o estado estiver ausente) --"
      terraform -chdir="$ENV_DIR" output -json 2>/dev/null | sed -n '1,200p' || warn "terraform output indisponível para $ENV_ID"
    else
      warn "Sem indícios de estado Terraform inicializado em $ENV_DIR"
    fi
  else
    warn "terraform não encontrado para tentar output do ambiente"
  fi
else
  warn "Nenhum ambiente encontrado em $ENV_ROOT (ou ENV_ID inválido)."
fi

section "7) Terraform e provider bpg/proxmox"
if command -v terraform >/dev/null 2>&1; then
  terraform version
else
  echo "terraform: NÃO ENCONTRADO"
fi

echo
echo "-- versão do provider bpg/proxmox em .terraform.lock.hcl --"
if [[ -d "$ENV_ROOT" ]]; then
  lock_files="$(find "$ENV_ROOT" -type f -name '.terraform.lock.hcl' 2>/dev/null | sort)"
  if [[ -n "$lock_files" ]]; then
    while IFS= read -r lf; do
      [[ -n "$lf" ]] || continue
      echo "Arquivo: $lf"
      awk '
        /provider "registry\.terraform\.io\/bpg\/proxmox"/ {inprov=1; print; next}
        inprov==1 {print}
        inprov==1 && /^}/ {inprov=0; print ""}
      ' "$lf"
    done <<< "$lock_files"
  else
    warn "Nenhum .terraform.lock.hcl encontrado em $ENV_ROOT"
  fi
else
  warn "Diretório de ambientes não encontrado: $ENV_ROOT"
fi

echo
echo "-- ocorrências de bpg/proxmox nos arquivos Terraform --"
if [[ -d "$ENV_ROOT" ]]; then
  grep -RInE --exclude-dir='.terraform' 'bpg/proxmox|source[[:space:]]*=[[:space:]]*"bpg/proxmox"|required_providers|proxmox' "$ENV_ROOT" 2>/dev/null | sed -n '1,200p' || true
else
  warn "Diretório de ambientes não encontrado: $ENV_ROOT"
fi

echo
echo "Fim da inspeção (somente leitura)."
