#!/usr/bin/env bash
# 🔍 Teste E2E de overflow Proxmox -> AWS (bw-auto)
# Projeto BlackWall — padrão seguro com diagnóstico detalhado.
#
# Padrão: somente leitura (NÃO cria/destrói recursos).
# Use --apply para criar ambiente de teste e --destroy para destruir.

set -u
set -o pipefail

SCRIPT_NAME="$(basename "$0")"

AWS_OVERFLOW_PY_DEFAULT="/opt/blackwall/scripts/aws_overflow.py"
BW_RUNNER_DEFAULT="/opt/blackwall/scripts/bw-runner"
TERRAFORM_DIR_DEFAULT="/opt/blackwall/aws"
STATE_DIR_DEFAULT="/opt/blackwall/aws/state"
AWS_CREDENTIALS_DEFAULT="$HOME/.aws/credentials"

AWS_OVERFLOW_PY="${AWS_OVERFLOW_PY:-$AWS_OVERFLOW_PY_DEFAULT}"
BW_RUNNER="${BW_RUNNER:-$BW_RUNNER_DEFAULT}"
TERRAFORM_DIR="${TERRAFORM_DIR:-$TERRAFORM_DIR_DEFAULT}"
STATE_DIR="${STATE_DIR:-$STATE_DIR_DEFAULT}"
AWS_CREDENTIALS_FILE="${AWS_CREDENTIALS_FILE:-$AWS_CREDENTIALS_DEFAULT}"

ENV_ID="bw-overflow-test-$(date +%Y%m%d-%H%M%S)"
REGION=""
NODES=3
DO_APPLY=0
DO_DESTROY=0
JSON_MODE=0

# sizing de referência para capacidade local (ajustável por variável de ambiente)
REQ_VCPU_PER_NODE="${BW_TEST_VCPU_PER_NODE:-3}"
REQ_MEM_GB_PER_NODE="${BW_TEST_MEM_GB_PER_NODE:-6}"

RESULT_FILE="$(mktemp)"
TMP_FILES=()

cleanup() {
  for f in "${TMP_FILES[@]:-}"; do
    if [[ -n "$f" && -f "$f" ]]; then
      rm -f "$f" >/dev/null 2>&1 || true
    fi
  done
  if [[ -f "$RESULT_FILE" ]]; then
    rm -f "$RESULT_FILE" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

usage() {
  cat <<EOF
Uso:
  $SCRIPT_NAME [opções]

Opções:
  --apply              Executa criação controlada via aws_overflow.py apply.
  --destroy            Executa destruição via aws_overflow.py destroy.
  --env-id <id>        ID do ambiente de teste (padrão: gerado automaticamente).
  --region <regiao>    Região AWS alvo (opcional).
  --nodes <n>          Quantidade de nós (padrão: 3).
  --json               Emite uma linha JSON consolidada no final.
  -h, --help           Exibe esta ajuda.

Comportamento:
- Sem --apply/--destroy: apenas diagnóstico (somente leitura).
- Com --apply: cria/atualiza o ambiente e valida outputs.
- Com --destroy: destrói o ambiente e valida limpeza do tfstate.

Variáveis úteis (opcional):
  AWS_OVERFLOW_PY       (padrão: $AWS_OVERFLOW_PY_DEFAULT)
  BW_RUNNER             (padrão: $BW_RUNNER_DEFAULT)
  TERRAFORM_DIR         (padrão: $TERRAFORM_DIR_DEFAULT)
  STATE_DIR             (padrão: $STATE_DIR_DEFAULT)
  AWS_CREDENTIALS_FILE  (padrão: $AWS_CREDENTIALS_DEFAULT)
  BW_TEST_VCPU_PER_NODE (padrão: 3)
  BW_TEST_MEM_GB_PER_NODE (padrão: 6)
EOF
}

log() { echo "[INFO] $*"; }
warn() { echo "[AVISO] $*"; }
err() { echo "[ERRO] $*" >&2; }
section() { echo; echo "===== $* ====="; }

json_escape() {
  python3 - <<'PY' "$1"
import json,sys
print(json.dumps(sys.argv[1], ensure_ascii=False))
PY
}

record_step() {
  local step="$1" title="$2" status="$3" detail="$4" next="$5"
  local d n
  d="${detail//$'\n'/ | }"
  n="${next//$'\n'/ | }"
  printf '%s\t%s\t%s\t%s\t%s\n' "$step" "$title" "$status" "$d" "$n" >> "$RESULT_FILE"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --apply)
        DO_APPLY=1
        shift
        ;;
      --destroy)
        DO_DESTROY=1
        shift
        ;;
      --env-id)
        ENV_ID="${2:-}"
        shift 2
        ;;
      --region)
        REGION="${2:-}"
        shift 2
        ;;
      --nodes)
        NODES="${2:-}"
        shift 2
        ;;
      --json)
        JSON_MODE=1
        shift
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

  if ! [[ "$NODES" =~ ^[0-9]+$ ]] || (( NODES <= 0 )); then
    err "--nodes deve ser inteiro > 0"
    exit 2
  fi

  if [[ -z "$ENV_ID" ]]; then
    err "--env-id não pode ser vazio"
    exit 2
  fi
}

run_cmd_capture() {
  local timeout_s="$1"
  shift
  local out_file err_file
  out_file="$(mktemp)"; err_file="$(mktemp)"
  TMP_FILES+=("$out_file" "$err_file")

  if command -v timeout >/dev/null 2>&1; then
    timeout "$timeout_s" "$@" >"$out_file" 2>"$err_file"
  else
    "$@" >"$out_file" 2>"$err_file"
  fi
  local rc=$?
  cat "$out_file"
  cat "$err_file" >&2
  return "$rc"
}

step1_aws_identity() {
  section "[1/9] Identidade AWS e sessão"

  local identity_out identity_err
  identity_out="$(mktemp)"; identity_err="$(mktemp)"
  TMP_FILES+=("$identity_out" "$identity_err")

  aws sts get-caller-identity --output json >"$identity_out" 2>"$identity_err"
  local rc=$?

  local detail next status
  detail=""
  next=""
  status="OK"

  if (( rc == 0 )); then
    local parsed
    parsed="$(python3 - "$identity_out" <<'PY'
import json,sys
p=sys.argv[1]
obj=json.load(open(p,encoding='utf-8'))
print(f"Conta={obj.get('Account','?')} | Arn={obj.get('Arn','?')}")
PY
)"
    echo "$parsed"
    detail="$parsed"
  else
    local msg
    msg="$(tr '\n' ' ' < "$identity_err" | sed 's/[[:space:]]\+/ /g')"
    err "aws sts get-caller-identity falhou: $msg"
    status="FALHA"
    detail="Falha no get-caller-identity: $msg"
    next="Renovar laboratório AWS Academy e atualizar ~/.aws/credentials na bw-auto."
  fi

  echo "Arquivo de credenciais: $AWS_CREDENTIALS_FILE"
  if [[ -f "$AWS_CREDENTIALS_FILE" ]]; then
    python3 - "$AWS_CREDENTIALS_FILE" <<'PY'
import configparser,sys
cfg=configparser.RawConfigParser()
cfg.read(sys.argv[1], encoding='utf-8')
profile='default' if cfg.has_section('default') else (cfg.sections()[0] if cfg.sections() else None)
if not profile:
    print("Credenciais: arquivo sem perfis detectáveis")
    raise SystemExit(0)
print(f"Perfil inspecionado: {profile}")
for key in ["aws_access_key_id","aws_secret_access_key","aws_session_token"]:
    v = cfg.get(profile,key,fallback="")
    print(f"- {key}: {'preenchida' if bool(v.strip()) else 'vazia/ausente'}")
PY
  else
    warn "Arquivo de credenciais não encontrado"
    if [[ "$status" == "OK" ]]; then
      status="AVISO"
    fi
    detail="$detail | Credenciais não localizadas em $AWS_CREDENTIALS_FILE"
  fi

  local rem_txt rem_rc
  rem_txt=""
  rem_rc=0

  if (( rc == 0 )); then
    rem_txt="$(python3 - <<'PY'
import json,subprocess,datetime,sys

def run(cmd):
    p=subprocess.run(cmd,text=True,capture_output=True)
    return p.returncode,p.stdout,p.stderr

def parse_dt(s):
    s=s.strip().replace('Z','+00:00')
    try:
        return datetime.datetime.fromisoformat(s)
    except Exception:
        return None

rc,out,err=run(["aws","sts","get-session-token","--duration-seconds","900","--output","json"])
if rc==0:
    try:
        obj=json.loads(out)
        exp=((obj.get("Credentials") or {}).get("Expiration") or "").strip()
        dt=parse_dt(exp)
        if dt:
            now=datetime.datetime.now(datetime.timezone.utc)
            mins=max(0,int((dt.astimezone(datetime.timezone.utc)-now).total_seconds()//60))
            print(f"Tempo restante estimado (via get-session-token): ~{mins} min")
            raise SystemExit(0)
    except Exception:
        pass

# fallback: aws configure get aws_session_expiration
rc2,out2,err2=run(["aws","configure","get","aws_session_expiration"])
if rc2==0 and out2.strip():
    dt=parse_dt(out2)
    if dt:
        now=datetime.datetime.now(datetime.timezone.utc)
        mins=max(0,int((dt.astimezone(datetime.timezone.utc)-now).total_seconds()//60))
        print(f"Tempo restante estimado (via aws_session_expiration): ~{mins} min")
        raise SystemExit(0)

print("Tempo restante estimado: indisponível (sem campo de expiração acessível por leitura segura)")
raise SystemExit(1)
PY
)" || rem_rc=$?
    echo "$rem_txt"

    if (( rem_rc != 0 )) && [[ "$status" == "OK" ]]; then
      status="AVISO"
      detail="$detail | Sem estimativa de expiração da sessão"
    else
      detail="$detail | $rem_txt"
    fi
  else
    rem_txt="Tempo restante estimado: indisponível (falha na validação de identidade AWS)"
    echo "$rem_txt"
    detail="$detail | $rem_txt"
  fi

  record_step "1" "Identidade AWS/sessão" "$status" "$detail" "$next"
}

step2_tools() {
  section "[2/9] Ferramentas"

  local status="OK"
  local detail=""
  local next=""
  local missing_critical=0
  local missing_optional=0

  for c in aws terraform python3 jq; do
    if command -v "$c" >/dev/null 2>&1; then
      echo "- $c: OK"
      detail+="$c=ok; "
    else
      echo "- $c: AUSENTE"
      detail+="$c=ausente; "
      if [[ "$c" == "jq" ]]; then
        missing_optional=1
      else
        missing_critical=1
      fi
    fi
  done

  if (( missing_critical == 1 )); then
    status="FALHA"
    next="Instalar ferramentas críticas ausentes (aws/terraform/python3) antes do teste."
  elif (( missing_optional == 1 )); then
    status="AVISO"
    next="Instalar jq para facilitar inspeções manuais (opcional para este script)."
  fi

  record_step "2" "Ferramentas disponíveis" "$status" "$detail" "$next"
}

step3_terraform_checks() {
  section "[3/9] Terraform validate/fmt (somente leitura)"

  local status="OK"
  local detail=""
  local next=""

  if [[ ! -d "$TERRAFORM_DIR" ]]; then
    status="FALHA"
    detail="Diretório Terraform ausente: $TERRAFORM_DIR"
    next="Verificar caminho do stack AWS na bw-auto."
    record_step "3" "terraform validate/fmt" "$status" "$detail" "$next"
    return
  fi

  local out_file err_file rc
  out_file="$(mktemp)"; err_file="$(mktemp)"
  TMP_FILES+=("$out_file" "$err_file")

  terraform -chdir="$TERRAFORM_DIR" validate -no-color >"$out_file" 2>"$err_file"
  rc=$?
  if (( rc == 0 )); then
    log "terraform validate: OK"
    detail+="validate=ok; "
  else
    status="FALHA"
    warn "terraform validate falhou"
    detail+="validate=falha: $(tr '\n' ' ' < "$err_file" | sed 's/[[:space:]]\+/ /g'); "
    next="Corrigir validação Terraform em $TERRAFORM_DIR."
  fi

  : >"$out_file"; : >"$err_file"
  terraform -chdir="$TERRAFORM_DIR" fmt -check -recursive >"$out_file" 2>"$err_file"
  rc=$?
  if (( rc == 0 )); then
    log "terraform fmt -check: OK"
    detail+="fmt_check=ok"
  else
    if [[ "$status" == "OK" ]]; then
      status="FALHA"
    fi
    warn "terraform fmt -check encontrou divergências"
    detail+="fmt_check=falha: $(tr '\n' ' ' < "$err_file" | sed 's/[[:space:]]\+/ /g')"
    [[ -n "$next" ]] || next="Executar terraform fmt no diretório AWS e revisar diffs."
  fi

  record_step "3" "terraform validate/fmt" "$status" "$detail" "$next"
}

step4_capacity() {
  section "[4/9] Capacidade local do Proxmox"

  local status="OK"
  local detail=""
  local next=""

  if [[ ! -x "$BW_RUNNER" && ! -f "$BW_RUNNER" ]]; then
    status="FALHA"
    detail="bw-runner não encontrado em $BW_RUNNER"
    next="Confirmar presença do runner na bw-auto."
    record_step "4" "Capacidade Proxmox" "$status" "$detail" "$next"
    return
  fi

  local raw rc json_line
  raw="$($BW_RUNNER capacity 2>&1)"
  rc=$?
  echo "$raw"

  json_line="$(echo "$raw" | grep -Eo '\{.*\}' | tail -n 1 || true)"

  if (( rc != 0 )) || [[ -z "$json_line" ]]; then
    status="FALHA"
    detail="Falha ao obter JSON de capacity (rc=$rc)"
    next="Verificar ação capacity no bw-runner e conectividade com Proxmox."
    record_step "4" "Capacidade Proxmox" "$status" "$detail" "$next"
    return
  fi

  local parse
  parse="$(python3 - <<'PY' "$json_line" "$NODES" "$REQ_VCPU_PER_NODE" "$REQ_MEM_GB_PER_NODE"
import json,sys
obj=json.loads(sys.argv[1])
nodes=int(sys.argv[2])
vcpu_per_node=int(sys.argv[3])
mem_gb_per_node=int(sys.argv[4])

cpu_total=int(obj.get('cpu_total') or 0)
cpu_free=int(obj.get('cpu_free') or 0)
mem_free_mb=int(obj.get('mem_free_mb') or 0)
mem_total_mb=int(obj.get('mem_total_mb') or 0)

req_cpu=nodes*vcpu_per_node
req_mem_mb=nodes*mem_gb_per_node*1024
ok = cpu_free >= req_cpu and mem_free_mb >= req_mem_mb

print(f"cpu_total={cpu_total}, cpu_free={cpu_free}, mem_total_mb={mem_total_mb}, mem_free_mb={mem_free_mb}")
print(f"sizing_referencia: nodes={nodes}, vcpu_por_no={vcpu_per_node}, mem_gb_por_no={mem_gb_per_node}, req_cpu={req_cpu}, req_mem_mb={req_mem_mb}")
print("fit=sim" if ok else "fit=nao")
PY
)"
  echo "$parse"

  if echo "$parse" | grep -q 'fit=sim'; then
    detail="$(echo "$parse" | tr '\n' ' | ')"
    status="OK"
    next="Capacidade local aparenta suportar mais 1 ambiente com sizing de referência."
  else
    detail="$(echo "$parse" | tr '\n' ' | ')"
    status="AVISO"
    next="Capacidade local insuficiente para o sizing de referência; overflow para AWS é esperado."
  fi

  record_step "4" "Capacidade Proxmox" "$status" "$detail" "$next"
}

terraform_state_empty() {
  if [[ ! -d "$TERRAFORM_DIR" ]]; then
    echo "indeterminado"
    return 0
  fi
  local out err
  out="$(mktemp)"; err="$(mktemp)"
  TMP_FILES+=("$out" "$err")

  terraform -chdir="$TERRAFORM_DIR" state list >"$out" 2>"$err"
  local rc=$?
  if (( rc == 0 )); then
    if [[ -s "$out" ]]; then
      echo "nao"
    else
      echo "sim"
    fi
    return 0
  fi
  if grep -qi 'no state file was found' "$err"; then
    echo "sim"
  else
    echo "indeterminado"
  fi
}

step5_overflow_state() {
  section "[5/9] Estado atual do overflow AWS"

  local status="OK"
  local detail=""
  local next=""

  if [[ ! -f "$AWS_OVERFLOW_PY" ]]; then
    status="FALHA"
    detail="aws_overflow.py não encontrado em $AWS_OVERFLOW_PY"
    next="Verificar instalação do script na bw-auto."
    record_step "5" "Status/outputs do overflow" "$status" "$detail" "$next"
    return
  fi

  echo "Comando: python3 $AWS_OVERFLOW_PY status"
  local st_out st_err
  st_out="$(mktemp)"; st_err="$(mktemp)"
  TMP_FILES+=("$st_out" "$st_err")
  python3 "$AWS_OVERFLOW_PY" status >"$st_out" 2>"$st_err"
  local rc=$?
  cat "$st_out"
  cat "$st_err" >&2

  if (( rc != 0 )); then
    status="FALHA"
    detail="status falhou (rc=$rc): $(tr '\n' ' ' < "$st_err" | sed 's/[[:space:]]\+/ /g')"
    next="Revisar aws_overflow.py e credenciais AWS."
  else
    detail="status=ok; "
  fi

  local env_files=()
  if [[ -d "$STATE_DIR" ]]; then
    while IFS= read -r f; do
      env_files+=("$f")
    done < <(find "$STATE_DIR" -maxdepth 1 -type f -name '*.json' | sort)
  fi

  if (( ${#env_files[@]} == 0 )); then
    echo "Nenhum estado JSON por ambiente em $STATE_DIR"
    detail+="state_files=0; "
  else
    echo "Estados detectados: ${#env_files[@]}"
    local count=0
    for f in "${env_files[@]}"; do
      local env
      env="$(basename "$f" .json)"
      echo "- env_id=$env"
      local out_file err_file
      out_file="$(mktemp)"; err_file="$(mktemp)"
      TMP_FILES+=("$out_file" "$err_file")
      python3 "$AWS_OVERFLOW_PY" outputs --env-id "$env" >"$out_file" 2>"$err_file"
      local orc=$?
      if (( orc == 0 )); then
        head -n 20 "$out_file"
      else
        warn "outputs falhou para env_id=$env"
        cat "$err_file" >&2
        [[ "$status" == "OK" ]] && status="AVISO"
      fi
      count=$((count + 1))
      (( count >= 5 )) && { echo "(limite de exibição: 5 ambientes)"; break; }
    done
    detail+="state_files=${#env_files[@]}; "
  fi

  local empty_state
  empty_state="$(terraform_state_empty)"
  echo "tfstate vazio: $empty_state"
  detail+="tfstate_vazio=$empty_state"

  record_step "5" "Status/outputs do overflow" "$status" "$detail" "$next"
}

step6_network_ssh_prereq() {
  section "[6/9] Pré-requisitos de rede/SSH (somente leitura)"

  local status="OK"
  local detail=""
  local next=""

  if [[ ! -d "$TERRAFORM_DIR" ]]; then
    status="FALHA"
    detail="Diretório Terraform ausente: $TERRAFORM_DIR"
    next="Verificar stack AWS na bw-auto."
    record_step "6" "Pré-requisitos rede/SSH" "$status" "$detail" "$next"
    return
  fi

  local analysis
  analysis="$(python3 - "$TERRAFORM_DIR" <<'PY'
import pathlib,re,sys,json
root=pathlib.Path(sys.argv[1])
files=list(root.rglob('*.tf'))+list(root.rglob('*.tfvars'))
text='\n'.join([p.read_text(encoding='utf-8',errors='ignore') for p in files])

# candidatos de chave ssh por padrões simples
cands=set()
for m in re.finditer(r'(~?/\.ssh/[A-Za-z0-9_./-]+)', text):
    cands.add(m.group(1))
for m in re.finditer(r'key_name\s*=\s*"([^"]+)"', text):
    cands.add(m.group(1))

# portas em blocos ingress
allow22=False
allow27017=False
for blk in re.findall(r'ingress\s*\{([\s\S]*?)\}', text):
    fm=re.search(r'from_port\s*=\s*(-?\d+)', blk)
    tm=re.search(r'to_port\s*=\s*(-?\d+)', blk)
    if fm and tm:
        f=int(fm.group(1)); t=int(tm.group(1))
        lo=min(f,t); hi=max(f,t)
        if lo<=22<=hi: allow22=True
        if lo<=27017<=hi: allow27017=True

# fallback simples por presença textual
if not allow22 and re.search(r'\b22\b', text):
    if re.search(r'ingress|security_group|aws_security_group', text):
        allow22=True
if not allow27017 and re.search(r'\b27017\b', text):
    if re.search(r'ingress|security_group|aws_security_group', text):
        allow27017=True

print(json.dumps({
    'candidates': sorted(cands),
    'allow22': allow22,
    'allow27017': allow27017,
}, ensure_ascii=False))
PY
)"

  echo "Análise Terraform: $analysis"

  local key_status
  key_status="$(python3 - <<'PY' "$analysis"
import json,sys
obj=json.loads(sys.argv[1])
cands=obj.get('candidates') or []
print('\n'.join(cands))
PY
)"

  local key_found=0
  local key_checked=0
  if [[ -n "$key_status" ]]; then
    while IFS= read -r cand; do
      [[ -z "$cand" ]] && continue
      key_checked=1
      # heurística: paths com ~/.ssh ou absolutos são tratados como arquivo
      local expanded="$cand"
      expanded="${expanded/#\~/$HOME}"
      if [[ "$expanded" == /* || "$expanded" == *"/.ssh/"* ]]; then
        if [[ -f "$expanded" ]]; then
          echo "- chave detectada e existente: $expanded"
          key_found=1
        else
          echo "- chave referenciada não encontrada localmente: $expanded"
        fi
      else
        echo "- referência de key_name/identificador: $cand"
      fi
    done <<< "$key_status"
  else
    echo "- nenhum candidato explícito de chave detectado nos .tf/.tfvars"
  fi

  local sg22 sg27017
  sg22="$(python3 - <<'PY' "$analysis"
import json,sys
o=json.loads(sys.argv[1]); print('sim' if o.get('allow22') else 'nao')
PY
)"
  sg27017="$(python3 - <<'PY' "$analysis"
import json,sys
o=json.loads(sys.argv[1]); print('sim' if o.get('allow27017') else 'nao')
PY
)"

  echo "- security group permite 22: $sg22"
  echo "- security group permite 27017: $sg27017"

  detail="sg22=$sg22; sg27017=$sg27017; "

  if [[ "$sg22" != "sim" || "$sg27017" != "sim" ]]; then
    status="FALHA"
    next="Ajustar regras de ingress do Security Group para 22 e 27017 antes do apply."
  fi

  if (( key_checked == 1 )) && (( key_found == 0 )); then
    if [[ "$status" == "OK" ]]; then
      status="AVISO"
    fi
    detail+="chave_ssh=nao_confirmada"
    [[ -n "$next" ]] || next="Confirmar caminho/arquivo da chave SSH utilizada pelo Terraform."
  elif (( key_checked == 0 )); then
    if [[ "$status" == "OK" ]]; then
      status="AVISO"
    fi
    detail+="chave_ssh=nao_detectada"
    [[ -n "$next" ]] || next="Definir/documentar explicitamente a chave SSH no Terraform/tfvars."
  else
    detail+="chave_ssh=confirmada"
  fi

  record_step "6" "Pré-requisitos rede/SSH" "$status" "$detail" "$next"
}

validate_apply_outputs() {
  local outputs_json="$1"
  local expected_nodes="$2"
  local wanted_region="$3"

  python3 - <<'PY' "$outputs_json" "$expected_nodes" "$wanted_region"
import json,ipaddress,sys
obj=json.loads(sys.argv[1])
expected=int(sys.argv[2])
wanted=(sys.argv[3] or '').strip()

ips=obj.get('node_ips') or []
inst=obj.get('instance_ids') or []
region=str(obj.get('region') or '')
sg=str(obj.get('security_group_id') or '')

errors=[]

if len(ips) != expected:
    errors.append(f"node_ips esperado={expected} obtido={len(ips)}")
if len(inst) != expected:
    errors.append(f"instance_ids esperado={expected} obtido={len(inst)}")
if len(set(map(str,ips))) != len(ips):
    errors.append("IPs públicos repetidos")
if len(set(map(str,inst))) != len(inst):
    errors.append("instance_ids repetidos")

for ip in ips:
    try:
        p=ipaddress.ip_address(str(ip))
        if p.version != 4 or not p.is_global:
            errors.append(f"IP não público/global: {ip}")
    except Exception:
        errors.append(f"IP inválido: {ip}")

if not sg:
    errors.append("security_group_id vazio")
if not region:
    errors.append("region vazia")
if wanted and region and wanted != region:
    errors.append(f"region divergente: esperado={wanted} obtido={region}")

if errors:
    print("FALHA|" + " ; ".join(errors))
else:
    print("OK|outputs válidos")
PY
}

step7_apply_if_requested() {
  section "[7/9] Apply controlado (opcional)"

  local status="AVISO"
  local detail="Etapa não executada (use --apply)."
  local next="Rodar com --apply para provisionar e validar outputs AWS."

  if (( DO_APPLY == 0 )); then
    record_step "7" "Apply + validação de outputs" "$status" "$detail" "$next"
    return
  fi

  if [[ ! -f "$AWS_OVERFLOW_PY" ]]; then
    status="FALHA"
    detail="aws_overflow.py não encontrado em $AWS_OVERFLOW_PY"
    next="Corrigir caminho do script antes de aplicar."
    record_step "7" "Apply + validação de outputs" "$status" "$detail" "$next"
    return
  fi

  local cmd=(python3 "$AWS_OVERFLOW_PY" apply --env-id "$ENV_ID" --nodes "$NODES")
  if [[ -n "$REGION" ]]; then
    cmd+=(--region "$REGION")
  fi

  echo "Comando: ${cmd[*]}"
  local out_file err_file t0 t1 rc
  out_file="$(mktemp)"; err_file="$(mktemp)"
  TMP_FILES+=("$out_file" "$err_file")

  t0="$(date +%s)"
  if command -v timeout >/dev/null 2>&1; then
    timeout 2100 "${cmd[@]}" >"$out_file" 2>"$err_file"
  else
    "${cmd[@]}" >"$out_file" 2>"$err_file"
  fi
  rc=$?
  t1="$(date +%s)"
  local elapsed=$((t1 - t0))

  cat "$out_file"
  cat "$err_file" >&2

  if (( rc == 124 )); then
    status="FALHA"
    detail="Timeout no apply após ${elapsed}s"
    next="Reexecutar após validar sessão AWS e conectividade; apply pode levar vários minutos."
    record_step "7" "Apply + validação de outputs" "$status" "$detail" "$next"
    return
  fi

  if (( rc != 0 )); then
    status="FALHA"
    detail="apply falhou (rc=$rc) após ${elapsed}s"
    next="Inspecionar logs do aws_overflow.py e Terraform; renovar sessão AWS se necessário."
    record_step "7" "Apply + validação de outputs" "$status" "$detail" "$next"
    return
  fi

  local apply_note=""
  if grep -qi 'Sem mudanças' "$out_file"; then
    apply_note="Sem mudanças detectadas (idempotente para este env_id)."
  fi

  local outputs_file outputs_err
  outputs_file="$(mktemp)"; outputs_err="$(mktemp)"
  TMP_FILES+=("$outputs_file" "$outputs_err")
  python3 "$AWS_OVERFLOW_PY" outputs --env-id "$ENV_ID" >"$outputs_file" 2>"$outputs_err"
  local orc=$?
  if (( orc != 0 )); then
    status="FALHA"
    detail="apply ok (${elapsed}s), mas outputs falhou para env_id=$ENV_ID"
    next="Validar estado em $STATE_DIR e executar outputs manualmente."
    record_step "7" "Apply + validação de outputs" "$status" "$detail" "$next"
    return
  fi

  cat "$outputs_file"

  local raw_json verdict val_detail
  raw_json="$(cat "$outputs_file")"
  verdict="$(validate_apply_outputs "$raw_json" "$NODES" "$REGION")"

  if [[ "$verdict" == OK* ]]; then
    status="OK"
    val_detail="${verdict#OK|}"
    detail="apply_ok_em_${elapsed}s; $val_detail"
    [[ -n "$apply_note" ]] && detail+="; $apply_note"
    next="Ambiente de pé (env_id=$ENV_ID). Para destruir: python3 $AWS_OVERFLOW_PY destroy --env-id $ENV_ID"
  else
    status="FALHA"
    val_detail="${verdict#FALHA|}"
    detail="apply_ok_em_${elapsed}s, porém validação falhou: $val_detail"
    next="Não considerar ambiente validado até corrigir outputs e repetir teste."
  fi

  record_step "7" "Apply + validação de outputs" "$status" "$detail" "$next"
}

step8_destroy_if_requested() {
  section "[8/9] Destroy controlado (opcional)"

  local status="AVISO"
  local detail="Etapa não executada (use --destroy)."
  local next="Rodar com --destroy para validar limpeza pós-teste."

  if (( DO_DESTROY == 0 )); then
    record_step "8" "Destroy + limpeza tfstate" "$status" "$detail" "$next"
    return
  fi

  if [[ ! -f "$AWS_OVERFLOW_PY" ]]; then
    status="FALHA"
    detail="aws_overflow.py não encontrado em $AWS_OVERFLOW_PY"
    next="Corrigir caminho do script antes do destroy."
    record_step "8" "Destroy + limpeza tfstate" "$status" "$detail" "$next"
    return
  fi

  local out_file err_file t0 t1 rc
  out_file="$(mktemp)"; err_file="$(mktemp)"
  TMP_FILES+=("$out_file" "$err_file")

  t0="$(date +%s)"
  if command -v timeout >/dev/null 2>&1; then
    timeout 2100 python3 "$AWS_OVERFLOW_PY" destroy --env-id "$ENV_ID" >"$out_file" 2>"$err_file"
  else
    python3 "$AWS_OVERFLOW_PY" destroy --env-id "$ENV_ID" >"$out_file" 2>"$err_file"
  fi
  rc=$?
  t1="$(date +%s)"
  local elapsed=$((t1 - t0))

  cat "$out_file"
  cat "$err_file" >&2

  if (( rc == 124 )); then
    status="FALHA"
    detail="Timeout no destroy após ${elapsed}s"
    next="Reexecutar destroy após checar sessão AWS e estado Terraform."
    record_step "8" "Destroy + limpeza tfstate" "$status" "$detail" "$next"
    return
  fi

  if (( rc != 0 )); then
    status="FALHA"
    detail="destroy falhou (rc=$rc) após ${elapsed}s"
    next="Inspecionar erro do Terraform e repetir destroy."
    record_step "8" "Destroy + limpeza tfstate" "$status" "$detail" "$next"
    return
  fi

  local empty_state
  empty_state="$(terraform_state_empty)"
  local state_file="$STATE_DIR/$ENV_ID.json"

  if [[ "$empty_state" == "sim" && ! -f "$state_file" ]]; then
    status="OK"
    detail="destroy_ok_em_${elapsed}s; tfstate_vazio=sim; state_file_removido=sim"
    next="Limpeza concluída."
  else
    status="FALHA"
    detail="destroy executado, mas limpeza inconsistente: tfstate_vazio=$empty_state; state_file_existe=$([[ -f "$state_file" ]] && echo sim || echo nao)"
    next="Confirmar terraform state list vazio e remover estado residual do env manualmente."
  fi

  record_step "8" "Destroy + limpeza tfstate" "$status" "$detail" "$next"
}

print_summary_table() {
  section "[9/9] Resumo final"

  printf '%-5s | %-38s | %-7s | %s\n' "Etapa" "Item" "Status" "Detalhe"
  printf '%s\n' "------|----------------------------------------|---------|--------------------------------------------------------------"

  local step title status detail next
  while IFS=$'\t' read -r step title status detail next; do
    printf '%-5s | %-38s | %-7s | %s\n' "$step" "$title" "$status" "$detail"
  done < "$RESULT_FILE"

  echo
  echo "Próximas ações recomendadas:"
  while IFS=$'\t' read -r step title status detail next; do
    [[ -z "$next" ]] && continue
    echo "- Etapa $step ($title): $next"
  done < "$RESULT_FILE"
}

emit_json_line() {
  local step_json
  step_json="$(python3 - "$RESULT_FILE" "$ENV_ID" "$REGION" "$NODES" "$DO_APPLY" "$DO_DESTROY" <<'PY'
import json,sys
f=sys.argv[1]
meta={
  "env_id":sys.argv[2],
  "region":sys.argv[3],
  "nodes":int(sys.argv[4]),
  "apply":bool(int(sys.argv[5])),
  "destroy":bool(int(sys.argv[6])),
}
steps=[]
has_fail=False
has_warn=False
for line in open(f,encoding='utf-8'):
    parts=line.rstrip('\n').split('\t')
    if len(parts)<5:
        continue
    step,title,status,detail,nexta=parts[:5]
    if status == 'FALHA':
        has_fail=True
    if status == 'AVISO':
        has_warn=True
    steps.append({
        "step":int(step),
        "title":title,
        "status":status,
        "detail":detail,
        "next_action":nexta,
    })

if has_fail:
    overall='FALHA'
elif has_warn:
    overall='AVISO'
else:
    overall='OK'

out={"overall":overall,"meta":meta,"steps":steps}
print(json.dumps(out, ensure_ascii=False, separators=(',',':')))
PY
)"
  echo "$step_json"
}

main() {
  parse_args "$@"

  section "Contexto de execução"
  echo "Modo padrão: somente leitura"
  echo "--apply=$DO_APPLY | --destroy=$DO_DESTROY | --json=$JSON_MODE"
  echo "env_id=$ENV_ID | region=${REGION:-<default>} | nodes=$NODES"
  echo "aws_overflow.py=$AWS_OVERFLOW_PY"
  echo "bw-runner=$BW_RUNNER"
  echo "terraform_dir=$TERRAFORM_DIR"
  echo "state_dir=$STATE_DIR"

  step1_aws_identity
  step2_tools
  step3_terraform_checks
  step4_capacity
  step5_overflow_state
  step6_network_ssh_prereq
  step7_apply_if_requested
  step8_destroy_if_requested

  # etapa 9 é o resumo final consolidado
  record_step "9" "Resumo/veredito" "OK" "Resumo impresso em tabela textual" "Executar etapas com status FALHA antes de considerar overflow validado."

  print_summary_table

  if (( JSON_MODE == 1 )); then
    section "JSON consolidado (uma linha)"
    emit_json_line
  fi
}

main "$@"
