#!/usr/bin/env bash
# ⚠️ ESCRITA CONTROLADA
# Patch multicloud da API BlackWall v0.9
# - adiciona providers azure/esxi no contrato de provisionamento
# - valida região por provider
# - mantém overflow Proxmox->AWS da lógica atual
# - adiciona ramos de provisionamento Azure/ESXi via run_bw_runner_cloud
#
# Padrão: --dry-run (não escreve)

set -Eeuo pipefail

SRC_APP_DEFAULT="/opt/blackwall/api-v08/app"
SRC_APP_BUILD="/home/ubuntu/blackwall-api-build-0.8/app"
SRC_APP=""
MAIN_PY=""
RUNNER_PY=""
BACKUP_BASE="/home/ubuntu/blackwall_api_backups"
PATCH_NAME="multicloud"
TS="$(date +%Y%m%d-%H%M%S)"
MODE="dry-run"
DO_REBUILD=0

WORKDIR="$(mktemp -d)"
TMPDIR_CLEANUP="$WORKDIR"

cleanup_tmpdir() { rm -rf "$TMPDIR_CLEANUP" >/dev/null 2>&1 || true; }
trap cleanup_tmpdir EXIT

die() { echo "[ERRO] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }

usage() {
  cat <<'USAGE'
Uso:
  bash 09_patch_multicloud.sh --dry-run                      # padrão (não escreve)
  bash 09_patch_multicloud.sh --apply                        # aplica patch
  bash 09_patch_multicloud.sh --apply --rebuild              # aplica + build/rollout
  bash 09_patch_multicloud.sh --rollback                     # restaura backup mais recente

Opções adicionais:
  --app-dir <dir>      Define diretório app manualmente (main.py + runner.py)
  --backup-base <dir>  Define base de backups (padrão: /home/ubuntu/blackwall_api_backups)
USAGE
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) MODE="dry-run"; shift ;;
      --apply) MODE="apply"; shift ;;
      --rollback) MODE="rollback"; shift ;;
      --rebuild) DO_REBUILD=1; shift ;;
      --app-dir) SRC_APP="${2:-}"; shift 2 ;;
      --backup-base) BACKUP_BASE="${2:-}"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) die "Argumento inválido: $1" ;;
    esac
  done
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Comando obrigatório ausente: $1"
}

resolve_src_app() {
  if [[ -n "$SRC_APP" ]]; then
    :
  elif [[ -f "${SRC_APP_DEFAULT}/main.py" && -f "${SRC_APP_DEFAULT}/runner.py" ]]; then
    SRC_APP="$SRC_APP_DEFAULT"
  elif [[ -f "${SRC_APP_BUILD}/main.py" && -f "${SRC_APP_BUILD}/runner.py" ]]; then
    SRC_APP="$SRC_APP_BUILD"
  else
    die "Nenhuma fonte app válida encontrada (testado: ${SRC_APP_DEFAULT} e ${SRC_APP_BUILD})"
  fi

  MAIN_PY="${SRC_APP}/main.py"
  RUNNER_PY="${SRC_APP}/runner.py"

  [[ -f "$MAIN_PY" ]] || die "Arquivo ausente: $MAIN_PY"
  [[ -f "$RUNNER_PY" ]] || die "Arquivo ausente: $RUNNER_PY"
}

rollback_latest() {
  local latest
  latest="$(ls -1dt "$BACKUP_BASE"/${PATCH_NAME}-* 2>/dev/null | head -n1 || true)"
  [[ -n "$latest" ]] || die "Nenhum backup encontrado em $BACKUP_BASE"
  [[ -f "$latest/main.py" ]] || die "Backup inválido: main.py ausente em $latest"
  [[ -f "$latest/runner.py" ]] || die "Backup inválido: runner.py ausente em $latest"

  resolve_src_app
  info "Restaurando backup: $latest"
  cp -f "$latest/main.py" "$MAIN_PY" || die "Falha ao restaurar main.py"
  cp -f "$latest/runner.py" "$RUNNER_PY" || die "Falha ao restaurar runner.py"

  python3 -m py_compile "$MAIN_PY" "$RUNNER_PY" || die "Arquivos restaurados com sintaxe inválida"
  info "Rollback concluído e py_compile OK."
}

create_backup() {
  local bkp
  bkp="${BACKUP_BASE}/${PATCH_NAME}-${TS}"
  mkdir -p "$bkp" || die "Falha ao criar diretório de backup"

  cp -f "$MAIN_PY" "$bkp/main.py" || die "Falha ao copiar main.py para backup"
  cp -f "$RUNNER_PY" "$bkp/runner.py" || die "Falha ao copiar runner.py para backup"

  (
    cd "$bkp"
    sha256sum main.py runner.py > SHA256SUMS
  ) || die "Falha ao gerar SHA256SUMS"

  [[ -f "$bkp/SHA256SUMS" ]] || die "Backup sem SHA256SUMS"
  info "Backup criado em: $bkp" >&2
  echo "$bkp"
}

write_patcher() {
  cat > "$WORKDIR/patcher.py" <<'PY'
import re
import sys
from pathlib import Path

MAIN_MARK_PROVIDER = "# BW_MULTICLOUD_PROVIDER_V09"
MAIN_MARK_DECIDE = "# BW_MULTICLOUD_DECIDE_PROVIDER_V09"
MAIN_MARK_TASK = "# BW_MULTICLOUD_TASK_PROVISION_V09"
MAIN_MARK_HELPER = "# BW_MULTICLOUD_RUNNER_HELPER_V09"
RUNNER_MARK = "# >>> BW_RUNNER_CLOUD_V09_BEGIN"


def replace_function(text: str, name: str, new_body: str) -> tuple[str, bool]:
    pat = re.compile(rf"^def\s+{re.escape(name)}\s*\(.*?(?=^def\s+|^class\s+|^@app\.|^# >>>|\Z)", re.M | re.S)
    m = pat.search(text)
    if not m:
        return text, False
    return text[:m.start()] + new_body.rstrip() + "\n\n" + text[m.end():], True


def find_block(text: str, prefix_regex: str):
    pat = re.compile(prefix_regex, re.M)
    m = pat.search(text)
    if not m:
        return None
    start = m.start()
    rest = text[m.end():]
    next_m = re.search(r"^def\s+|^class\s+|^@app\.|^# >>>", rest, flags=re.M)
    end = m.end() + (next_m.start() if next_m else len(rest))
    return start, end


def ensure_imports_main(text: str) -> str:
    if "import re" not in text:
        text = text.replace("import json\n", "import json\nimport re\n", 1) if "import json\n" in text else "import re\n" + text

    text = re.sub(
        r"from pydantic import ([^\n]+)",
        lambda m: "from pydantic import " + _ensure_name_list(m.group(1), "model_validator"),
        text,
        count=1,
    )

    text = re.sub(
        r"from app\.runner import ([^\n]+)",
        lambda m: "from app.runner import " + _ensure_name_list(m.group(1), "run_bw_runner_cloud"),
        text,
        count=1,
    )

    return text


def ensure_imports_runner(text: str) -> str:
    if "import json" not in text:
        text = "import json\n" + text
    if "import os" not in text:
        text = "import os\n" + text
    if "import re" not in text:
        text = "import re\n" + text
    if "import shlex" not in text:
        text = "import shlex\n" + text
    return text


def _ensure_name_list(raw: str, name: str) -> str:
    items = [x.strip() for x in raw.split(",") if x.strip()]
    if name not in items:
        items.append(name)
    return ", ".join(items)


def patch_provision_request(text: str) -> str:
    m = re.search(r"class\s+ProvisionRequest\(BaseModel\):", text)
    if not m:
        raise SystemExit("ERRO: classe ProvisionRequest não encontrada")

    start = m.start()
    rest = text[m.end():]
    n = re.search(r"^class\s+|^def\s+|^@app\.", rest, flags=re.M)
    end = m.end() + (n.start() if n else len(rest))

    block = text[start:end]
    if MAIN_MARK_PROVIDER in block:
        return text

    if "provider:" not in block or "region:" not in block:
        raise SystemExit("ERRO: campos provider/region não encontrados em ProvisionRequest")

    block2 = re.sub(
        r'provider\s*:\s*Literal\[[^\]]+\]\s*=\s*"[^"]+"',
        'provider: Literal["proxmox", "aws", "azure", "esxi"] = "proxmox"  # BW_MULTICLOUD_PROVIDER_V09',
        block,
        count=1,
    )
    if block2 == block:
        raise SystemExit("ERRO: não foi possível atualizar Literal de provider em ProvisionRequest")

    block = block2
    block2 = re.sub(
        r'region\s*:\s*str\s*=\s*Field\([^\n]*\)',
        'region: str = Field(default="bw-k3s", min_length=2, max_length=40)',
        block,
        count=1,
    )
    if block2 == block:
        raise SystemExit("ERRO: não foi possível atualizar campo region em ProvisionRequest")

    block = block2

    validator_src = '''

    @model_validator(mode="after")
    def _validate_region_for_provider(self):
        provider = (self.provider or "proxmox").strip().lower()
        region = (self.region or "").strip()
        self.region = _bw_validate_region_for_provider(provider, region)
        self.provider = provider
        return self
'''

    if "_validate_region_for_provider" not in block:
        block = block.rstrip() + validator_src

    return text[:start] + block + text[end:]


def ensure_region_helper(text: str) -> str:
    if "def _bw_validate_region_for_provider(" in text:
        return text

    anchor = "class ProvisionRequest(BaseModel):"
    idx = text.find(anchor)
    if idx < 0:
        raise SystemExit("ERRO: âncora de ProvisionRequest não encontrada para inserir validador de região")

    helper = '''

_AWS_REGION_RE = re.compile(r"^[a-z]{2}-[a-z]+-[0-9]$")
_AZURE_REGION_RE = re.compile(r"^[a-z]{2,20}$")
_ESXI_REGION_RE = re.compile(r"^[A-Za-z0-9._-]{1,40}$")


def _bw_validate_region_for_provider(provider: str, region: str) -> str:
    provider = (provider or "proxmox").strip().lower()
    region = (region or "").strip()

    if provider == "aws":
        val = region or "us-east-1"
        if not _AWS_REGION_RE.match(val):
            raise ValueError("Região AWS inválida. Use formato ex.: us-east-1")
        return val

    if provider == "azure":
        val = (region or "brazilsouth").lower()
        if not _AZURE_REGION_RE.match(val):
            raise ValueError("Região Azure inválida. Ex.: brazilsouth, eastus, westus2")
        return val

    if provider == "esxi":
        val = region or "lab-esxi-01"
        if not _ESXI_REGION_RE.match(val):
            raise ValueError("Rótulo de região ESXi inválido. Ex.: lab-esxi-01")
        return val

    # proxmox e demais fluxos internos: mantém comportamento local
    return region or "bw-k3s"
'''

    return text[:idx] + helper + "\n\n" + text[idx:]


def patch_decide_provider(text: str) -> str:
    if MAIN_MARK_DECIDE in text:
        return text

    m = re.search(r"^def\s+decide_provider\s*\(.*?(?=^def\s+|^class\s+|^@app\.|\Z)", text, flags=re.M | re.S)
    if not m:
        raise SystemExit("ERRO: função decide_provider não encontrada")

    old = m.group(0)
    legacy = old.replace("def decide_provider(", "def _bw_decide_provider_legacy(", 1)

    new = '''
def decide_provider(provider: str, region: str, vcpu: int, memory_gb: int) -> tuple:
    # BW_MULTICLOUD_DECIDE_PROVIDER_V09
    provider = (provider or "proxmox").strip().lower()
    region = _bw_validate_region_for_provider(provider, region)

    if provider in {"aws", "azure", "esxi"}:
        return provider, region

    return _bw_decide_provider_legacy(provider, region, vcpu, memory_gb)
'''.strip("\n")

    return text[:m.start()] + legacy.rstrip() + "\n\n" + new + "\n\n" + text[m.end():]


def ensure_task_helper(text: str) -> str:
    if "def _bw_runner_apply_multicloud(" in text:
        return text

    anchor = "def task_provision_environment("
    idx = text.find(anchor)
    if idx < 0:
        raise SystemExit("ERRO: task_provision_environment não encontrada para inserir helper multicloud")

    helper = '''

def _bw_runner_apply_multicloud(provider_real: str, env_id: str, nodes: int, region: str):
    # BW_MULTICLOUD_RUNNER_HELPER_V09
    if provider_real == "aws":
        return run_bw_runner_aws("apply-aws", env_id, nodes, region)
    if provider_real == "azure":
        return run_bw_runner_cloud("apply-azure", env_id, nodes, region)
    if provider_real == "esxi":
        return run_bw_runner_cloud("apply-esxi", env_id, nodes, region)
    raise RuntimeError(f"Provider não suportado no helper multicloud: {provider_real}")
'''

    return text[:idx] + helper + "\n\n" + text[idx:]


def patch_task_provision(text: str) -> str:
    if MAIN_MARK_TASK in text:
        return text

    if 'run_bw_runner_aws("apply-aws"' not in text:
        raise SystemExit("ERRO: chamada run_bw_runner_aws(\"apply-aws\") não encontrada")

    text2 = text.replace(
        'run_bw_runner_aws("apply-aws", env_id, nodes, region)',
        '_bw_runner_apply_multicloud(provider_real, env_id, nodes, region)',
        1,
    )

    if text2 == text:
        raise SystemExit("ERRO: não foi possível substituir chamada AWS na task")

    text = text2

    # amplia ramo cloud para azure/esxi mantendo fluxo existente
    text = re.sub(
        r'if\s+provider_real\s*==\s*"aws"\s*:',
        'if provider_real in {"aws", "azure", "esxi"}:  # BW_MULTICLOUD_TASK_PROVISION_V09',
        text,
        count=1,
    )

    if MAIN_MARK_TASK not in text:
        raise SystemExit("ERRO: não foi possível atualizar ramo cloud em task_provision_environment")

    return text


def patch_limits_message(text: str) -> str:
    # mantém 501 para providers não proxmox e cita provider atual
    if "provider atual: {provider}" in text:
        return text

    pat = re.compile(
        r'if\s+provider\s*!=\s*"proxmox"\s*:\s*\n\s*raise\s+HTTPException\(\s*status_code\s*=\s*501\s*,\s*detail\s*=\s*"[^"]*"\s*\)',
        re.M,
    )

    rep = (
        'if provider != "proxmox":\n'
        '        raise HTTPException(\n'
        '            status_code=501,\n'
        '            detail=f"Operação suportada apenas para ambientes Proxmox (provider atual: {provider})",\n'
        '        )'
    )

    text2, n = pat.subn(rep, text, count=1)
    if n == 0:
        raise SystemExit("ERRO: regra 501 de /limits (provider != proxmox) não encontrada")
    return text2


def patch_runner_cloud(text: str) -> str:
    if RUNNER_MARK in text:
        return text

    cloud_fn = '''

# >>> BW_RUNNER_CLOUD_V09_BEGIN

def run_bw_runner_cloud(action, env_id, nodes=3, region="bw-k3s"):
    """Encaminha ações cloud (azure/esxi) para o bw-auto por SSH."""
    allowed = {"apply-azure", "destroy-azure", "apply-esxi", "destroy-esxi"}
    if action not in allowed:
        raise ValueError("Ação cloud não permitida")

    provider = "azure" if action.endswith("azure") else "esxi"
    region = (region or "").strip()

    if provider == "azure":
        if not re.match(r"^[a-z]{2,20}$", region or "brazilsouth"):
            raise ValueError("Região Azure inválida")
        region = (region or "brazilsouth").lower()
    else:
        if not re.match(r"^[A-Za-z0-9._-]{1,40}$", region or "lab-esxi-01"):
            raise ValueError("Rótulo de região ESXi inválido")
        region = region or "lab-esxi-01"

    try:
        import paramiko  # type: ignore
    except Exception as exc:  # noqa: BLE001
        raise RuntimeError(f"paramiko indisponível para run_bw_runner_cloud: {exc}")

    bw_auto_ip = os.environ.get("BW_AUTO_IP", "10.20.40.102")
    ssh_user = os.environ.get("BW_AUTO_USER", "ubuntu")
    ssh_key_path = os.environ.get("SSH_KEY_PATH", "/etc/bw-ssh/id_rsa")

    cmd = (
        f"python3 /opt/blackwall/scripts/bw-runner {shlex.quote(action)} "
        f"{shlex.quote(str(env_id))} {int(nodes)} {shlex.quote(region)}"
    )

    client = paramiko.SSHClient()
    client.set_missing_host_key_policy(paramiko.AutoAddPolicy())

    try:
        pkey = paramiko.RSAKey.from_private_key_file(ssh_key_path)
        client.connect(hostname=bw_auto_ip, username=ssh_user, pkey=pkey, timeout=20)
        _stdin, stdout, stderr = client.exec_command(cmd, timeout=2400)
        out = stdout.read().decode("utf-8", "replace").strip()
        err = stderr.read().decode("utf-8", "replace").strip()
    finally:
        try:
            client.close()
        except Exception:
            pass

    if not out and err:
        raise RuntimeError(f"bw-runner cloud sem saída JSON: {err[:300]}")

    lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
    raw = lines[-1] if lines else out
    try:
        payload = json.loads(raw)
    except Exception as exc:  # noqa: BLE001
        raise RuntimeError(f"JSON inválido do bw-runner cloud: {exc}; payload={raw[:300]!r}")

    if isinstance(payload, dict) and payload.get("ok") is False:
        msg = payload.get("message") or payload.get("error") or "falha no bw-runner cloud"
        raise RuntimeError(str(msg))

    return payload

# <<< BW_RUNNER_CLOUD_V09_END
'''

    return text.rstrip() + "\n" + cloud_fn + "\n"


def main():
    main_src, runner_src, main_dst, runner_dst = sys.argv[1:5]
    main_text = Path(main_src).read_text(encoding="utf-8")
    runner_text = Path(runner_src).read_text(encoding="utf-8")

    mandatory = [
        "class ProvisionRequest(BaseModel):",
        "def decide_provider(",
        "def task_provision_environment(",
        '@app.post("/provision")',
        '@app.patch("/environments/{env_id}/limits")',
    ]
    for token in mandatory:
        if token not in main_text:
            raise SystemExit(f"ERRO: âncora obrigatória ausente em main.py: {token}")

    if "def run_bw_runner_aws(" not in runner_text:
        raise SystemExit("ERRO: âncora obrigatória ausente em runner.py: def run_bw_runner_aws(")

    main_text = ensure_imports_main(main_text)
    main_text = ensure_region_helper(main_text)
    main_text = patch_provision_request(main_text)
    main_text = patch_decide_provider(main_text)
    main_text = ensure_task_helper(main_text)
    main_text = patch_task_provision(main_text)
    main_text = patch_limits_message(main_text)

    runner_text = ensure_imports_runner(runner_text)
    runner_text = patch_runner_cloud(runner_text)

    if MAIN_MARK_PROVIDER not in main_text:
        raise SystemExit("ERRO: patch de provider não aplicado")
    if MAIN_MARK_DECIDE not in main_text:
        raise SystemExit("ERRO: patch de decide_provider não aplicado")
    if MAIN_MARK_TASK not in main_text:
        raise SystemExit("ERRO: patch de task_provision_environment não aplicado")
    if MAIN_MARK_HELPER not in main_text:
        raise SystemExit("ERRO: helper multicloud não aplicado")
    if RUNNER_MARK not in runner_text:
        raise SystemExit("ERRO: patch run_bw_runner_cloud não aplicado")

    Path(main_dst).write_text(main_text, encoding="utf-8")
    Path(runner_dst).write_text(runner_text, encoding="utf-8")
    print("PATCH_OK")


if __name__ == "__main__":
    main()
PY
}

main() {
  need_cmd python3
  need_cmd diff
  need_cmd sha256sum

  parse_args "$@"

  if [[ "$MODE" == "rollback" ]]; then
    rollback_latest
    exit 0
  fi

  resolve_src_app
  info "Fonte app detectada: $SRC_APP"

  write_patcher

  set +e
  PATCH_OUT="$(python3 "$WORKDIR/patcher.py" "$MAIN_PY" "$RUNNER_PY" "$WORKDIR/main.py.new" "$WORKDIR/runner.py.new" 2>&1)"
  PATCH_RC=$?
  set -e

  echo "$PATCH_OUT"

  if (( PATCH_RC != 0 )); then
    die "Falha ao gerar patch multicloud. Nenhuma escrita foi feita."
  fi

  if cmp -s "$MAIN_PY" "$WORKDIR/main.py.new" && cmp -s "$RUNNER_PY" "$WORKDIR/runner.py.new"; then
    info "Patch já aplicado (idempotente). Nada a fazer."
    exit 0
  fi

  python3 -m py_compile "$WORKDIR/main.py.new" "$WORKDIR/runner.py.new" || die "Patch gerado com sintaxe inválida; abortando sem escrita"

  echo
  info "Diff proposto (main.py):"
  diff -u "$MAIN_PY" "$WORKDIR/main.py.new" || true
  echo
  info "Diff proposto (runner.py):"
  diff -u "$RUNNER_PY" "$WORKDIR/runner.py.new" || true

  if [[ "$MODE" == "dry-run" ]]; then
    echo
    info "Dry-run concluído. Nenhuma alteração foi aplicada."
    exit 0
  fi

  local bkp
  bkp="$(create_backup)"

  cp -f "$WORKDIR/main.py.new" "$MAIN_PY" || die "Falha ao gravar main.py"
  cp -f "$WORKDIR/runner.py.new" "$RUNNER_PY" || {
    cp -f "$bkp/main.py" "$MAIN_PY" || true
    die "Falha ao gravar runner.py (main.py restaurado do backup)"
  }

  if ! python3 -m py_compile "$MAIN_PY" "$RUNNER_PY"; then
    cp -f "$bkp/main.py" "$MAIN_PY" || true
    cp -f "$bkp/runner.py" "$RUNNER_PY" || true
    die "Sintaxe inválida após gravação; backup restaurado automaticamente"
  fi

  info "Patch multicloud aplicado com sucesso em $SRC_APP"
  info "Backup: $bkp"

  if (( DO_REBUILD == 1 )); then
    local here
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    [[ -f "$here/03_build_rollout_v09.sh" ]] || die "03_build_rollout_v09.sh não encontrado em $here"
    info "Executando rebuild + rollout..."
    bash "$here/03_build_rollout_v09.sh" --reuse-build-dir
  else
    info "Para publicar: bash 03_build_rollout_v09.sh --reuse-build-dir"
  fi
}

main "$@"
