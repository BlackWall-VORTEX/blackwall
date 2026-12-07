#!/usr/bin/env bash
set -Eeuo pipefail

TOTAL_STEPS=10
TS="$(date +%Y%m%d-%H%M%S)"
API_DIR="/opt/blackwall/api-v08"
MAIN_PY="${API_DIR}/main.py"
RUNNER_PY="${API_DIR}/runner.py"
DB_PY="${API_DIR}/database.py"
BUILD_BASE="/home/ubuntu/blackwall-api-build-0.8"
BUILD_DIR="/home/ubuntu/blackwall-api-build-0.9"
IMAGE_TAG="0.9-${TS}"
IMAGE_NAME="docker.io/library/blackwall-api:${IMAGE_TAG}"
IMAGE_TAR="${BUILD_DIR}/blackwall-api-${IMAGE_TAG}.tar"
CTR_SOCK="/run/k3s/containerd/containerd.sock"
KNS="blackwall"
DEPLOY="blackwall-api"
ROLLBACK_ARMED=0

log() {
  local step="$1"
  shift
  echo "[${step}/${TOTAL_STEPS}] $*"
}

rollback_on_error() {
  local rc=$?
  if [[ ${ROLLBACK_ARMED} -eq 1 ]]; then
    echo "[ERRO] Falha após set image. Tentando rollback automático do deployment ${DEPLOY}."
    kubectl -n "${KNS}" rollout undo "deployment/${DEPLOY}" || true
    kubectl -n "${KNS}" rollout status "deployment/${DEPLOY}" --timeout=180s || true
  fi
  echo "[ERRO] Script encerrado com código ${rc}."
  exit "${rc}"
}
trap rollback_on_error ERR

require_file() {
  local f="$1"
  if [[ ! -f "$f" ]]; then
    echo "[ERRO] Arquivo obrigatório não encontrado: $f"
    exit 1
  fi
}

log 1 "Validando pré-requisitos e caminhos esperados."
require_file "${MAIN_PY}"
require_file "${RUNNER_PY}"
require_file "${DB_PY}"
require_file "${BUILD_BASE}/Dockerfile"
require_file "${BUILD_BASE}/requirements.txt"

log 2 "Aplicando patchs idempotentes em runner.py, main.py e database.py."
python3 - <<'PY'
from pathlib import Path
import re
import sys

api_dir = Path('/opt/blackwall/api-v08')
runner_path = api_dir / 'runner.py'
main_path = api_dir / 'main.py'
db_path = api_dir / 'database.py'


def ensure_import_line(text: str, module: str, name: str) -> str:
    pattern = re.compile(rf'^(from\s+{re.escape(module)}\s+import\s+)([^\n]+)$', re.MULTILINE)
    m = pattern.search(text)
    if not m:
        raise RuntimeError(f'Import de {module} não encontrado em main.py')
    names = [n.strip() for n in m.group(2).split(',') if n.strip()]
    if name in names:
        return text
    names.append(name)
    new_line = m.group(1) + ', '.join(names)
    return text[:m.start()] + new_line + text[m.end():]


def patch_runner(text: str) -> str:
    marker = 'def run_bw_runner_capacity('
    if marker in text:
        return text

    if 'import json' not in text:
        text = 'import json\n' + text

    if 'from typing import Any, Dict' not in text and 'typing import' not in text:
        text = text.replace('import subprocess\n', 'import subprocess\nfrom typing import Any, Dict\n', 1)

    block = '''

# --- v0.9 capacity begin ---
def run_bw_runner_capacity(timeout_sec: int = 60) -> Dict[str, Any]:
    bw_auto_ip = (os.getenv("BW_AUTO_IP") or "").strip()
    bw_auto_user = (os.getenv("BW_AUTO_USER") or "").strip()
    ssh_key_path = (os.getenv("SSH_KEY_PATH") or "").strip()

    if not bw_auto_ip or not bw_auto_user or not ssh_key_path:
        raise RuntimeError("BW_AUTO_IP/BW_AUTO_USER/SSH_KEY_PATH não configurados")

    key_candidates = []
    for p in [ssh_key_path, ssh_key_path + ".ed25519", ssh_key_path + ".rsa"]:
        if p and p not in key_candidates:
            key_candidates.append(p)

    key_file = None
    for candidate in key_candidates:
        if os.path.exists(candidate):
            key_file = candidate
            break

    if key_file is None:
        raise RuntimeError("Nenhuma chave SSH encontrada para acesso ao bw-auto")

    cmd = [
        "ssh",
        "-i",
        key_file,
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "ConnectTimeout=15",
        f"{bw_auto_user}@{bw_auto_ip}",
        "/opt/blackwall/scripts/bw-runner capacity",
    ]

    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout_sec)
    if proc.returncode != 0:
        raise RuntimeError(f"bw-runner capacity falhou: rc={proc.returncode} stderr={proc.stderr.strip()}")

    out = (proc.stdout or "").strip()
    if not out:
        raise RuntimeError("bw-runner capacity retornou saída vazia")

    last_line = out.splitlines()[-1].strip()
    try:
        payload = json.loads(last_line)
    except Exception as exc:
        raise RuntimeError(f"JSON inválido no capacity: {exc}") from exc

    if not isinstance(payload, dict):
        raise RuntimeError("capacity não retornou um objeto JSON")

    return payload
# --- v0.9 capacity end ---
'''

    return text.rstrip() + block + '\n'


def replace_decide_provider(text: str) -> str:
    new_func = '''def decide_provider(payload: dict):
    provider_req = (payload.get("provider") or "").strip().lower()
    region = (payload.get("region") or "").strip()

    if provider_req == "aws":
        logger.info("overflow_decision reason=explicit req_provider=aws region=%s", region)
        return "aws", region, "explicit"

    vcpu = int(payload.get("vcpu") or 0)
    memory_gb = int(payload.get("memory_gb") or 0)

    try:
        cap = run_bw_runner_capacity()
        if cap.get("ok") is True:
            free_vcpu = int(cap.get("cpu_free") or 0)
            free_mem_mb = int(cap.get("mem_free_mb") or 0)
            reserve_vcpu = int(os.getenv("BW_PROXMOX_RESERVE_VCPU", "1"))
            reserve_mem_mb = int(os.getenv("BW_PROXMOX_RESERVE_MEM_MB", "2048"))

            allow_vcpu = free_vcpu - reserve_vcpu
            allow_mem_mb = free_mem_mb - reserve_mem_mb
            req_mem_mb = memory_gb * 1024

            logger.info(
                "overflow_decision reason=capacity free_vcpu=%s free_mem_mb=%s reserve_vcpu=%s reserve_mem_mb=%s req_vcpu=%s req_mem_mb=%s node=%s source=%s",
                free_vcpu,
                free_mem_mb,
                reserve_vcpu,
                reserve_mem_mb,
                vcpu,
                req_mem_mb,
                cap.get("node", ""),
                cap.get("source", ""),
            )

            if vcpu > allow_vcpu or req_mem_mb > allow_mem_mb:
                return "aws", region, "capacity"

            return "proxmox", "", ""

        logger.warning("capacity_probe_retornou_ok_false")
    except Exception as exc:
        logger.warning("capacity_probe_falhou err=%s", exc)

    max_vcpu = int(os.getenv("BW_PROXMOX_MAX_VCPU", "48"))
    max_mem_gb = int(os.getenv("BW_PROXMOX_MAX_MEM_GB", "96"))
    logger.info(
        "overflow_decision reason=static max_vcpu=%s max_mem_gb=%s req_vcpu=%s req_mem_gb=%s",
        max_vcpu,
        max_mem_gb,
        vcpu,
        memory_gb,
    )

    if vcpu > max_vcpu or memory_gb > max_mem_gb:
        return "aws", region, "static"

    return "proxmox", "", ""
'''

    pattern = re.compile(r'def\s+decide_provider\(payload:\s*dict\):[\s\S]*?(?=\ndef\s+[a-zA-Z_][a-zA-Z0-9_]*\()', re.MULTILINE)
    if not pattern.search(text):
        raise RuntimeError('Função decide_provider não encontrada para substituição')
    return pattern.sub(new_func + '\n', text, count=1)


def patch_main(text: str) -> str:
    text = ensure_import_line(text, 'runner', 'run_bw_runner_capacity')

    text = replace_decide_provider(text)

    text = re.sub(
        r'provider\s*,\s*region\s*=\s*decide_provider\(([^\n]+)\)',
        r'provider, region, overflow_reason = decide_provider(\1)',
        text,
        count=1,
    )

    if 'ENV_OVERFLOW_AWS' not in text:
        anchor = 'provider, region, overflow_reason = decide_provider(payload)'
        idx = text.find(anchor)
        if idx == -1:
            raise RuntimeError('Chamada decide_provider(payload) não encontrada')
        insert_at = idx + len(anchor)
        snippet = '''
    if provider == "aws" and overflow_reason in ("capacity", "static"):
        log_audit(
            "ENV_OVERFLOW_AWS",
            {
                "provider": provider,
                "region": region,
                "overflow_reason": overflow_reason,
            },
        )
'''
        text = text[:insert_at] + snippet + text[insert_at:]

    if 'overflow_reason' not in text or 'ENV_PROVISION_REQUEST' in text:
        text = text.replace(
            '"provider": provider,\n            "region": region,',
            '"provider": provider,\n            "region": region,\n            "overflow_reason": overflow_reason,',
        )

    text = text.replace(
        '"provider": provider,\n        "region": region,',
        '"provider": provider,\n        "region": region,\n        "overflow_reason": overflow_reason,',
    )

    if 'overflow_reason TEXT' not in text and '_migrate_db_v08' in text:
        mig_pattern = re.compile(r'def\s+_migrate_db_v08\([\s\S]*?\n\s*except\s+Exception\s+as\s+e:[\s\S]*?\n', re.MULTILINE)
        m = mig_pattern.search(text)
        if m:
            block = m.group(0)
            if 'overflow_reason' not in block:
                injection = '''\n        try:\n            conn.execute("ALTER TABLE environments ADD COLUMN overflow_reason TEXT")\n        except Exception:\n            pass\n        try:\n            conn.execute("ALTER TABLE environments ADD COLUMN admin_notified INTEGER NOT NULL DEFAULT 0")\n        except Exception:\n            pass\n'''
                block2 = block.replace('    except Exception as e:\n', injection + '    except Exception as e:\n', 1)
                text = text[:m.start()] + block2 + text[m.end():]

    if 'overflow_reason TEXT' not in text and '_migrate_db_v09' not in text:
        add_mig = '''

def _migrate_db_v09(conn):
    try:
        try:
            conn.execute("ALTER TABLE environments ADD COLUMN overflow_reason TEXT")
        except Exception:
            pass
        try:
            conn.execute("ALTER TABLE environments ADD COLUMN admin_notified INTEGER NOT NULL DEFAULT 0")
        except Exception:
            pass
        conn.commit()
    except Exception as e:
        logger.warning("migrate_v09_warning=%s", e)
'''
        if '_migrate_db_v08(' in text:
            text = text.replace('\ndef _migrate_db_v08', add_mig + '\ndef _migrate_db_v08', 1)
        else:
            text = text.rstrip() + add_mig + '\n'

    if '/admin/notifications' not in text:
        endpoints = '''

@app.get("/admin/notifications", dependencies=[Depends(require_admin)])
def admin_notifications():
    with db_conn() as conn:
        rows = conn.execute(
            """
            SELECT id, name, status, provider, region, overflow_reason, created_at
            FROM environments
            WHERE provider = 'aws' AND COALESCE(admin_notified, 0) = 0
            ORDER BY created_at DESC
            """
        ).fetchall()
    out = []
    for r in rows:
        out.append(
            {
                "id": r[0],
                "name": r[1],
                "status": r[2],
                "provider": r[3],
                "region": r[4],
                "overflow_reason": r[5],
                "created_at": r[6],
            }
        )
    return {"items": out}


@app.post("/admin/notifications/{env_id}/ack", dependencies=[Depends(require_admin)])
def admin_notifications_ack(env_id: str):
    with db_conn() as conn:
        row = conn.execute("SELECT id FROM environments WHERE id = ?", (env_id,)).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="Ambiente não encontrado")
        conn.execute("UPDATE environments SET admin_notified = 1 WHERE id = ?", (env_id,))
        conn.commit()

    log_audit("ENV_OVERFLOW_ACK", {"env_id": env_id})
    return {"ok": True, "env_id": env_id, "admin_notified": 1}
'''
        if '@app.get("/health")' in text:
            text = text.replace('\n@app.get("/health")', endpoints + '\n@app.get("/health")', 1)
        else:
            text = text.rstrip() + endpoints + '\n'

    return text


def patch_db(text: str) -> str:
    if 'overflow_reason TEXT' in text and 'admin_notified INTEGER NOT NULL DEFAULT 0' in text:
        return text

    pattern = re.compile(r'(instance_ids_json\s+TEXT\s*,?)', re.IGNORECASE)
    m = pattern.search(text)
    if not m:
        raise RuntimeError('Âncora instance_ids_json não encontrada em database.py')

    insert = m.group(1)
    replacement = insert + '\n        overflow_reason TEXT,\n        admin_notified INTEGER NOT NULL DEFAULT 0,'
    return text[:m.start()] + replacement + text[m.end():]


runner = runner_path.read_text(encoding='utf-8')
main = main_path.read_text(encoding='utf-8')
db = db_path.read_text(encoding='utf-8')

runner_new = patch_runner(runner)
main_new = patch_main(main)
db_new = patch_db(db)

runner_path.write_text(runner_new, encoding='utf-8')
main_path.write_text(main_new, encoding='utf-8')
db_path.write_text(db_new, encoding='utf-8')

print('PATCH_APLICADO')
PY

log 3 "Validando sintaxe Python dos três arquivos patchados."
python3 -m py_compile "${RUNNER_PY}" "${MAIN_PY}" "${DB_PY}"
echo "COMPILE_OK"

log 4 "Montando contexto de build v0.9 em ${BUILD_DIR}."
rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"
cp "${BUILD_BASE}/Dockerfile" "${BUILD_DIR}/Dockerfile"
cp "${BUILD_BASE}/requirements.txt" "${BUILD_DIR}/requirements.txt"
cp "${RUNNER_PY}" "${BUILD_DIR}/runner.py"
cp "${MAIN_PY}" "${BUILD_DIR}/main.py"
cp "${DB_PY}" "${BUILD_DIR}/database.py"

log 5 "Extraindo auth.py e __init__.py do pod atual (label app=blackwall-api)."
POD_CURRENT="$(kubectl -n "${KNS}" get pods -l app=blackwall-api -o jsonpath='{.items[0].metadata.name}')"
if [[ -z "${POD_CURRENT}" ]]; then
  echo "[ERRO] Não foi possível resolver pod por label app=blackwall-api."
  exit 1
fi
kubectl -n "${KNS}" exec "${POD_CURRENT}" -c api -- cat /app/auth.py > "${BUILD_DIR}/auth.py"
kubectl -n "${KNS}" exec "${POD_CURRENT}" -c api -- cat /app/__init__.py > "${BUILD_DIR}/__init__.py"

log 6 "Construindo imagem ${IMAGE_NAME}."
docker build -t "${IMAGE_NAME}" "${BUILD_DIR}"

log 7 "Salvando e importando imagem no containerd do k3s (sem prune)."
docker save "${IMAGE_NAME}" -o "${IMAGE_TAR}"
sudo ctr --address "${CTR_SOCK}" -n k8s.io images import "${IMAGE_TAR}"

log 8 "Aplicando rollout com set image e aguardando deployment."
PREV_IMAGE="$(kubectl -n "${KNS}" get deployment "${DEPLOY}" -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].image}')"
echo "[8/${TOTAL_STEPS}] Imagem anterior detectada: ${PREV_IMAGE}"
ROLLBACK_ARMED=1
kubectl -n "${KNS}" set image "deployment/${DEPLOY}" "api=${IMAGE_NAME}"
kubectl -n "${KNS}" rollout status "deployment/${DEPLOY}" --timeout=240s

log 9 "Testando /health com até 15 tentativas (primeira pode falhar por connection refused)."
HEALTH_OK=0
for i in $(seq 1 15); do
  POD_HEALTH="$(kubectl -n "${KNS}" get pods -l app=blackwall-api -o jsonpath='{.items[0].metadata.name}')"
  if [[ -n "${POD_HEALTH}" ]]; then
    if kubectl -n "${KNS}" exec "${POD_HEALTH}" -c api -- sh -c 'curl -fsS http://127.0.0.1:8000/health >/dev/null 2>&1 || wget -q -O- http://127.0.0.1:8000/health >/dev/null 2>&1'; then
      echo "[9/${TOTAL_STEPS}] /health OK na tentativa ${i}."
      HEALTH_OK=1
      break
    fi
  fi
  echo "[9/${TOTAL_STEPS}] Tentativa ${i}/15 ainda sem /health pronto; aguardando 4s."
  sleep 4
done

if [[ ${HEALTH_OK} -ne 1 ]]; then
  echo "[ERRO] /health não respondeu com sucesso após 15 tentativas."
  exit 1
fi
ROLLBACK_ARMED=0

log 10 "Conferindo esquema da tabela environments e imagens blackwall-api disponíveis para rollback."
DB_PATH="$(python3 - <<'PY'
from pathlib import Path
import re

cands = [
    Path('/opt/blackwall/api-v08/blackwall.db'),
    Path('/opt/blackwall/api-v08/data/blackwall.db'),
    Path('/opt/blackwall/blackwall.db'),
]
for c in cands:
    if c.exists():
        print(c)
        raise SystemExit(0)

for src in [Path('/opt/blackwall/api-v08/database.py'), Path('/opt/blackwall/api-v08/main.py')]:
    if not src.exists():
        continue
    txt = src.read_text(encoding='utf-8', errors='ignore')
    for m in re.finditer(r'sqlite3\.connect\(([^\)]+)\)', txt):
        raw = m.group(1)
        lit = re.findall(r'["\']([^"\']+\.db)["\']', raw)
        if lit:
            p = Path(lit[0])
            if not p.is_absolute():
                p = (src.parent / p).resolve()
            print(p)
            raise SystemExit(0)
print('')
PY
)"

if [[ -n "${DB_PATH}" && -f "${DB_PATH}" ]]; then
  echo "[10/${TOTAL_STEPS}] Banco detectado: ${DB_PATH}"
  sqlite3 "${DB_PATH}" "PRAGMA table_info(environments);"
  if sqlite3 "${DB_PATH}" "PRAGMA table_info(environments);" | grep -q 'overflow_reason'; then
    echo "[10/${TOTAL_STEPS}] Coluna overflow_reason confirmada."
  else
    echo "[10/${TOTAL_STEPS}] AVISO: coluna overflow_reason não encontrada."
  fi
  if sqlite3 "${DB_PATH}" "PRAGMA table_info(environments);" | grep -q 'admin_notified'; then
    echo "[10/${TOTAL_STEPS}] Coluna admin_notified confirmada."
  else
    echo "[10/${TOTAL_STEPS}] AVISO: coluna admin_notified não encontrada."
  fi
else
  echo "[10/${TOTAL_STEPS}] AVISO: não foi possível detectar automaticamente o banco SQLite para verificar colunas."
fi

echo "[10/${TOTAL_STEPS}] Imagens blackwall-api no containerd (0.8 deve continuar presente para rollback):"
sudo ctr --address "${CTR_SOCK}" -n k8s.io images ls | grep 'blackwall-api' || true

echo "[10/${TOTAL_STEPS}] Concluído com sucesso."
