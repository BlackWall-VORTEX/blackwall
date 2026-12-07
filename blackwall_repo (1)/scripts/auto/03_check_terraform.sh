#!/usr/bin/env bash
# 🔍 SOMENTE LEITURA
# Confere se shutdown/start/restart exigem mudança no Terraform (expectativa: não).
# Não aplica nada.

set -u
set -o pipefail

ENV_ROOT="/opt/blackwall/environments"
ENV_ID=""

usage() {
  cat <<'EOF'
Uso:
  bash 03_check_terraform.sh [--env-id <ENV_ID>]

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

if ! command -v terraform >/dev/null 2>&1; then
  echo "[ERRO] terraform não encontrado no PATH"
  exit 1
fi

if [[ -z "$ENV_ID" ]]; then
  ENV_ID="$(find "$ENV_ROOT" -mindepth 2 -maxdepth 2 \( -name 'main.tf' -o -name 'terraform.tfstate' \) -printf '%h\n' 2>/dev/null | sort -u | head -n1 | xargs -r basename)"
fi

[[ -n "$ENV_ID" ]] || { echo "[ERRO] Nenhum ambiente encontrado em $ENV_ROOT"; exit 1; }
ENV_DIR="$ENV_ROOT/$ENV_ID"
[[ -d "$ENV_DIR" ]] || { echo "[ERRO] Ambiente não encontrado: $ENV_DIR"; exit 1; }

section "1) Contexto do ambiente"
echo "ENV_ID: $ENV_ID"
echo "ENV_DIR: $ENV_DIR"
find "$ENV_DIR" -maxdepth 2 -type f \( -name '*.tf' -o -name '*.tfstate' -o -name '*.tfvars' \) | sort || true

section "2) Terraform version"
terraform version

section "3) terraform validate (somente leitura lógica)"
if terraform -chdir="$ENV_DIR" validate; then
  echo "[OK] validate passou"
else
  echo "[ERRO] validate falhou"
  exit 2
fi

section "4) terraform plan -detailed-exitcode -lock=false (não aplica)"
PLAN_OUT="$(mktemp)"
set +e
terraform -chdir="$ENV_DIR" plan -input=false -lock=false -detailed-exitcode >"$PLAN_OUT" 2>&1
PLAN_RC=$?
set -e

cat "$PLAN_OUT"

echo
if [[ "$PLAN_RC" -eq 0 ]]; then
  echo "[RESULTADO] Plano vazio (sem alterações)."
  echo "[INTERPRETAÇÃO] Confirma que shutdown/start/restart são operações de runtime via API do Proxmox e não exigem mudança de infraestrutura no state Terraform."
elif [[ "$PLAN_RC" -eq 2 ]]; then
  echo "[RESULTADO] Plano com alterações detectadas."
  echo "[INTERPRETAÇÃO] Existe drift ou mudança pendente de infraestrutura; investigar antes de assumir que runtime não impacta state."
  echo
  echo "[RESUMO DAS MUDANÇAS]"
  grep -E '^(  #|Plan:|\s*[+~\-]|\s*<=)' "$PLAN_OUT" || true
else
  echo "[ERRO] terraform plan falhou (rc=$PLAN_RC)."
  echo "[INTERPRETAÇÃO] Não foi possível provar o estado sem alterações; revisar credenciais/provider/backend/log acima."
  exit 3
fi

rm -f "$PLAN_OUT" >/dev/null 2>&1 || true

echo
section "5) Conclusão"
echo "Nada foi aplicado. Este script é estritamente de conferência/read-only."