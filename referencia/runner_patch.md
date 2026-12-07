### Patch aditivo mínimo para `runner.py` (sem alterar fluxo Proxmox)

> Objetivo: aceitar IP público AWS no parse de nós e adicionar despacho de `apply-aws` / `destroy-aws` para o novo CLI `aws_overflow.py`.

```diff
--- a/runner.py
+++ b/runner.py
@@
+import ipaddress
+import subprocess
@@
+def parse_node_ips(payload):
+    """Aceita nós privados 10.20.x e IPv4 públicos globais (AWS)."""
+    raw_nodes = payload.get("node_ips") or payload.get("nodes") or []
+    valid = []
+
+    for raw in raw_nodes:
+        try:
+            ip = ipaddress.ip_address(str(raw).strip())
+        except ValueError:
+            continue
+
+        if ip.version != 4:
+            continue
+
+        ip_s = str(ip)
+
+        # Caminho legado Proxmox (mantido)
+        if ip_s.startswith("10.20."):
+            valid.append(ip_s)
+            continue
+
+        # Overflow AWS: qualquer IPv4 público global (não reservado)
+        if ip.is_global:
+            valid.append(ip_s)
+
+    return valid
@@
 def dispatch_action(action, payload):
+    if action == "apply-aws":
+        env_id = payload["env_id"]
+        cmd = [
+            "/opt/blackwall/scripts/aws_overflow.py",
+            "apply",
+            "--env-id",
+            env_id,
+        ]
+        if payload.get("nodes") is not None:
+            cmd.extend(["--nodes", str(payload["nodes"])])
+        if payload.get("region"):
+            cmd.extend(["--region", payload["region"]])
+
+        proc = subprocess.run(cmd, text=True, capture_output=True)
+        if proc.returncode != 0:
+            raise RuntimeError(proc.stderr.strip() or proc.stdout.strip() or "Falha em apply-aws")
+        return {"ok": True, "action": action, "stdout": proc.stdout.strip()}
+
+    if action == "destroy-aws":
+        env_id = payload["env_id"]
+        cmd = [
+            "/opt/blackwall/scripts/aws_overflow.py",
+            "destroy",
+            "--env-id",
+            env_id,
+        ]
+        proc = subprocess.run(cmd, text=True, capture_output=True)
+        if proc.returncode != 0:
+            raise RuntimeError(proc.stderr.strip() or proc.stdout.strip() or "Falha em destroy-aws")
+        return {"ok": True, "action": action, "stdout": proc.stdout.strip()}
+
     # restante do dispatcher atual permanece inalterado
     # ... fluxo Proxmox existente ...
```

#### Observações
- O patch é **somente aditivo**.
- O filtro `10.20.x` continua funcionando para Proxmox.
- Apenas amplia para aceitar IPv4 público válido (`ip.is_global`) no overflow AWS.
- Não altera rede/pfSense/bridges; só parser e dispatcher de ações novas.
