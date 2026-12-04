# Copyright (c) 2026 Huawei Technologies Co., Ltd.
# All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Offline chart render contracts for the frontend type switch and portal wiring."""
import os
from pathlib import Path
import shutil
import subprocess
import sys

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
HELM = os.environ.get("HELM_BIN") or shutil.which("helm")
CHART = ROOT / "containerized/offline-install/chart"
BASE = {"registry.image.tag": "contract", "orchestration.image.tag": "contract",
        "frontend.image.tag": "contract",
        # The installer always references its credential Secret; pure-Helm
        # deployments must provide it (or an explicit password) — the
        # hardcoded-default removal (issue #56) makes this required.
        "database.existingSecret": "openan-db-credentials"}


def render(settings=None, success=True):
    if not HELM:
        pytest.skip("Set HELM_BIN to run real Helm render validation")
    # Render against the chart's declared minimum so the result does not
    # depend on the K8s version compiled into the local helm binary.
    command = [HELM, "template", "contract", str(CHART), "--namespace", "openan",
                "--kube-version", "1.33.0"]
    for key, value in {**BASE, **(settings or {})}.items():
        command += ["--set", f"{key}={str(value).lower() if isinstance(value, bool) else value}"]
    result = subprocess.run(command, capture_output=True, text=True, encoding="utf-8", timeout=40)
    assert (result.returncode == 0) is success, result.stderr
    if not success:
        return result.stderr
    docs = {}
    for doc in yaml.safe_load_all(result.stdout):
        if doc:
            key = f"{doc['kind']}/{doc['metadata']['name']}"
            docs[key] = doc
    return docs


def test_portal_defaults_initcontainer_patches_js():
    # The portal JS hardcodes http://127.0.0.1:5001 as the backend default;
    # the BACKEND_URL env var only configures nginx, not the JS bundle. An
    # initContainer copies the HTML to an emptyDir and strips the absolute
    # URL so all API calls become relative (same-origin) and route through
    # the portal nginx proxy, which already proxies /rest/v1/orchestrate/
    # and /api/* to the backends (field-verified bug).
    docs = render()
    deployment = docs["Deployment/openan-frontend"]
    spec = deployment["spec"]["template"]["spec"]
    init = next(c for c in spec["initContainers"] if c["name"] == "patch-portal-defaults")
    command = " ".join(init["command"])
    assert "127.0.0.1:5001" in command or "127\\.0\\.0\\.1:5001" in command
    assert "127.0.0.1:5000" in command or "127\\.0\\.0\\.1:5000" in command
    # The sed strips the absolute URL (empty replacement), not a cluster DNS
    # name the browser cannot resolve
    assert "orchestration-center:5001" not in command
    # The main container serves the patched files from the emptyDir
    volumes = {v["name"]: v for v in spec["volumes"]}
    assert volumes["portal-html"]["emptyDir"] == {}
    container = spec["containers"][0]
    mounts = {m["mountPath"]: m["name"] for m in container["volumeMounts"]}
    assert mounts["/usr/share/nginx/html"] == "portal-html"


def test_frontend_defaults_to_portal():
    docs = render()
    deployment = docs["Deployment/openan-frontend"]
    container = deployment["spec"]["template"]["spec"]["containers"][0]
    assert "openan-portal" in container["image"]
    assert container["ports"][0]["containerPort"] == 8080
    env = {e["name"]: e["value"] for e in container["env"]}
    assert env["BACKEND_URL"] == "http://orchestration-center:5001"
    assert env["REGISTRY_URL"] == "http://registry-center:5000"
    # portal has only the JS-defaults patch initContainer (no nginx render);
    # no chart-managed nginx ConfigMap for the portal type
    init_names = [c["name"] for c in deployment["spec"]["template"]["spec"].get("initContainers", [])]
    assert init_names == ["patch-portal-defaults"]
    assert "ConfigMap/openan-frontend-nginx-config" not in docs
    assert "Deployment/workflow-designer" not in docs
    assert "Service/workflow-designer" not in docs
    # Service keeps the stable external port, targets the container port
    service = docs["Service/openan-frontend"]
    assert service["spec"]["ports"][0]["port"] == 80
    assert service["spec"]["ports"][0]["targetPort"] == 8080


def test_ingress_routes_frontend_and_registry_api():
    docs = render()
    frontend = docs["Ingress/openan-frontend-ingress"]
    backend = frontend["spec"]["rules"][0]["http"]["paths"][0]["backend"]["service"]
    assert backend["name"] == "openan-frontend"
    assert backend["port"]["number"] == 80
    registry_ingress = docs["Ingress/openan-registry-ingress"]
    paths = {p["path"]: p["backend"]["service"] for p in registry_ingress["spec"]["rules"][0]["http"]["paths"]}
    assert paths["/api/registry(/|$)(.*)"]["name"] == "registry-center"
    assert paths["/api/registry(/|$)(.*)"]["port"]["number"] == 5000
    assert paths["/registry(/|$)(.*)"]["name"] == "registry-center"
    annotations = registry_ingress["metadata"]["annotations"]
    assert annotations["nginx.ingress.kubernetes.io/use-regex"] == "true"
    assert annotations["nginx.ingress.kubernetes.io/rewrite-target"] == "/$2"


def test_oc_admin_password_secret_injection():
    docs = render({"orchestration.admin.initialPassword": "pw-contract"})
    secret = docs["Secret/orchestration-center-admin"]
    assert secret["stringData"]["admin-password"] == "pw-contract"
    env = docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]["containers"][0]["env"]
    entry = next(e for e in env if e["name"] == "OC_ADMIN_INITIAL_PASSWORD")
    assert entry["valueFrom"]["secretKeyRef"]["name"] == "orchestration-center-admin"
    assert entry["valueFrom"]["secretKeyRef"]["key"] == "admin-password"


def test_oc_admin_existing_secret_wins():
    docs = render({"orchestration.admin.existingSecret": "ops-admin",
                   "orchestration.admin.initialPassword": "pw-contract"})
    assert "Secret/orchestration-center-admin" not in docs
    env = docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]["containers"][0]["env"]
    entry = next(e for e in env if e["name"] == "OC_ADMIN_INITIAL_PASSWORD")
    assert entry["valueFrom"]["secretKeyRef"]["name"] == "ops-admin"


def test_oc_admin_absent_when_unconfigured():
    docs = render()
    assert "Secret/orchestration-center-admin" not in docs
    env = docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]["containers"][0]["env"]
    assert not any(e["name"] == "OC_ADMIN_INITIAL_PASSWORD" for e in env)


def test_frontend_workflow_designer_fallback():
    docs = render({"frontend.type": "workflow-designer"})
    deployment = docs["Deployment/openan-frontend"]
    spec = deployment["spec"]["template"]["spec"]
    assert "workflow-designer" in spec["containers"][0]["image"]
    assert spec["containers"][0]["ports"][0]["containerPort"] == 80
    assert "initContainers" in spec
    assert "ConfigMap/openan-frontend-nginx-config" in docs
    assert docs["Service/openan-frontend"]["spec"]["ports"][0]["targetPort"] == 80


def test_frontend_invalid_type_fails():
    error = render({"frontend.type": "bogus"}, success=False)
    assert "frontend.type must be" in error


def test_frontend_backend_tls_mounts_for_mtls():
    # The frontend nginx needs TLS material to verify the backend server cert
    # and present a client certificate (mTLS) — the BFF proxy approach the
    # orchestration-center project itself uses (15-openan-backend.envsh).
    # Without it, HTTPS backends requiring client certs return 502.
    docs = render({"https.enabled": True,
                   "frontend.backendTlsSecret": "openan-ingress-client"})
    spec = docs["Deployment/openan-frontend"]["spec"]["template"]["spec"]
    volumes = {v["name"]: v for v in spec["volumes"]}
    assert volumes["backend-tls"]["secret"]["secretName"] == "openan-ingress-client"
    assert volumes["backend-tls"]["secret"]["defaultMode"] == 0o440
    mounts = spec["containers"][0]["volumeMounts"]
    assert any(m["mountPath"] == "/etc/nginx/backend-tls" and m["readOnly"]
               for m in mounts)
    # No TLS volume when the secret is not set
    default = render()
    default_volumes = {v["name"] for v in
                       default["Deployment/openan-frontend"]["spec"]["template"]["spec"]["volumes"]}
    assert "backend-tls" not in default_volumes


def test_frontend_nginx_tls_directives_follow_tls_values():
    # The workflow-designer nginxConfig must include proxy_ssl_* only when
    # HTTPS + backend TLS material are configured (field: NodePort 502 because
    # the frontend nginx never presented a client cert to the HTTPS backend).
    wd = {"frontend.type": "workflow-designer"}
    plain = render(wd)
    plain_conf = plain["ConfigMap/openan-frontend-nginx-config"]["data"]["default.conf"]
    assert "proxy_ssl_" not in plain_conf

    https = render({**wd, "https.enabled": True,
                    "frontend.backendTlsSecret": "openan-ingress-client"})
    conf = https["ConfigMap/openan-frontend-nginx-config"]["data"]["default.conf"]
    assert "proxy_ssl_verify on;" in conf
    assert "proxy_ssl_trusted_certificate /etc/nginx/backend-tls/trust.cer" in conf
    assert conf.count("proxy_ssl_trusted_certificate") == 2  # gateway + direct paths
    # mTLS client material only when verifyClient is on
    assert "proxy_ssl_certificate " not in conf

    mtls = render({**wd, "https.enabled": True, "https.verifyClient": True,
                   "frontend.backendTlsSecret": "openan-ingress-client",
                   "registry.ingressClientSecret": "rc-ingress-client",
                   "orchestration.ingressClientSecret": "ingress-client"})
    conf = mtls["ConfigMap/openan-frontend-nginx-config"]["data"]["default.conf"]
    assert "proxy_ssl_certificate /etc/nginx/backend-tls/client.cer" in conf
    assert "proxy_ssl_certificate_key /etc/nginx/backend-tls/client_key.pem" in conf


def test_portal_envs_follow_https_switch():
    docs = render({"https.enabled": True})
    container = docs["Deployment/openan-frontend"]["spec"]["template"]["spec"]["containers"][0]
    env = {e["name"]: e["value"] for e in container["env"]}
    assert env["BACKEND_URL"] == "https://orchestration-center:5001"
    assert env["REGISTRY_URL"] == "https://registry-center:5000"


def test_models_yaml_mounted_for_both_services():
    docs = render({"registry.llm.chat.model": "m-chat", "registry.llm.chat.url": "http://llm/v1/chat/completions",
                   "registry.llm.embed.model": "m-embed", "registry.llm.embed.url": "http://llm/v1/embeddings",
                   "orchestration.llm.chat.model": "m-orch", "orchestration.llm.chat.url": "http://llm/v1/chat/completions"})
    rc_models = docs["ConfigMap/registry-center-models"]["data"]["models.yaml"]
    assert "model: m-chat" in rc_models
    assert "model: m-embed" in rc_models
    assert "api_key_env: LLM_CHAT_API_KEY" in rc_models
    assert "api_key_env: LLM_EMBED_API_KEY" in rc_models
    assert "apiKey" not in rc_models  # secrets never in the ConfigMap
    oc_models = docs["ConfigMap/orchestration-center-models"]["data"]["models.yaml"]
    assert yaml.safe_load(oc_models)["models"]["chat"]["model"] == "m-orch"
    assert "embed:" not in oc_models  # OC embed is opt-in (unset in this render)
    rc_spec = docs["Deployment/registry-center"]["spec"]["template"]["spec"]
    rc_mounts = rc_spec["containers"][0]["volumeMounts"]
    assert any(m["mountPath"] == "/opt/registry-center/etc/config/models.yaml" and m["subPath"] == "models.yaml" for m in rc_mounts)
    oc_spec = docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]
    oc_mounts = oc_spec["containers"][0]["volumeMounts"]
    assert any(m["mountPath"] == "/opt/orchestration-center/etc/config/models.yaml" and m["subPath"] == "models.yaml" for m in oc_mounts)
    oc_env = {e["name"]: e.get("value", "") for e in oc_spec["containers"][0]["env"]}
    assert oc_env["LLM_CONFIG_FILE"] == "/opt/orchestration-center/etc/config/models.yaml"


def test_orchestration_embed_rerank_llm_renders():
    # OC embed drives workflow semantic retrieval; rerank is optional.
    docs = render({"orchestration.llm.embed.model": "m-oc-embed",
                   "orchestration.llm.embed.url": "http://llm/v1/embeddings",
                   "orchestration.llm.embed.apiKey": "oc-embed-key",
                   "orchestration.llm.rerank.model": "m-oc-rerank",
                   "orchestration.llm.rerank.url": "http://llm/v1/rerank"})
    oc_models = docs["ConfigMap/orchestration-center-models"]["data"]["models.yaml"]
    oc_capabilities = yaml.safe_load(oc_models)["models"]
    assert oc_capabilities["embed"]["model"] == "m-oc-embed"
    assert oc_capabilities["embed"]["api_key_env"] == "LLM_EMBED_API_KEY"
    assert oc_capabilities["rerank"]["model"] == "m-oc-rerank"
    assert oc_capabilities["rerank"]["api_key_env"] == "LLM_RERANK_API_KEY"
    config = docs["ConfigMap/orchestration-center-config"]["data"]
    assert config["LLM_EMBED_MODEL"] == "m-oc-embed"
    assert config["LLM_RERANK_URL"] == "http://llm/v1/rerank"
    secret = docs["Secret/orchestration-center-secret"]["stringData"]
    assert secret["llm-embed-api-key"] == "oc-embed-key"
    assert "llm-rerank-api-key" not in secret  # no rerank apiKey set
    oc_env = {e["name"]: e.get("value", e.get("valueFrom", {}).get("secretKeyRef", {}).get("key", ""))
              for e in docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]["containers"][0]["env"]}
    assert oc_env["LLM_EMBED_API_KEY"] == "llm-embed-api-key"


def test_orchestration_verifies_registry_tls():
    docs = render({"https.enabled": True,
                   "orchestration.tls.mode": "secret", "orchestration.tls.existingSecret": "oc-tls",
                   "orchestration.clientVerifyServer": True,
                   "orchestration.registryClientSecret": "oc-registry-client"})
    config = docs["ConfigMap/orchestration-center-config"]["data"]
    assert config["ORCH_CLIENT_VERIFY_SERVER"] == "true"
    assert config["REGISTRY_CA_FILE"] == "/opt/orchestration-center/etc/registry_tls/trust.cer"
    assert "REGISTRY_CLIENT_CERT" not in config  # client cert only for registry mTLS
    spec = docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]
    volumes = {v["name"]: v for v in spec["volumes"]}
    assert volumes["registry-tls"]["secret"]["secretName"] == "oc-registry-client"
    mounts = [m["mountPath"] for m in spec["containers"][0]["volumeMounts"]]
    assert "/opt/orchestration-center/etc/registry_tls/trust.cer" in mounts
    # mTLS: client material mounted and env-pointed when the registry requires it
    # (https.verifyClient also makes the RC ingress require its client secret)
    mtls = render({"https.enabled": True, "https.verifyClient": True,
                   "registry.ingressClientSecret": "ingress-client",
                   "orchestration.registryClientSecret": "oc-registry-client",
                   "orchestration.clientVerifyServer": True})
    config = mtls["ConfigMap/orchestration-center-config"]["data"]
    assert config["REGISTRY_CLIENT_CERT"] == "/opt/orchestration-center/etc/registry_tls/client.cer"
    spec = mtls["Deployment/orchestration-center"]["spec"]["template"]["spec"]
    mounts = [m["mountPath"] for m in spec["containers"][0]["volumeMounts"]]
    assert "/opt/orchestration-center/etc/registry_tls/client_key.pem" in mounts
    # default render: verification off, no client material
    default = render()
    config = default["ConfigMap/orchestration-center-config"]["data"]
    assert config["ORCH_CLIENT_VERIFY_SERVER"] == "false"
    assert "REGISTRY_CA_FILE" not in config


def test_secret_volume_permissions_are_not_world_readable():
    # The registry-center service walks etc/ssl and rejects mounts whose
    # directory has world bits (a whole-directory secret mount creates a
    # kubelet-owned 0755 root — field crash). TLS/signing files must mount
    # per-key via subPath into the image's pre-created 0700 directories,
    # with defaultMode 0440 on the secret volume and fsGroup for ownership.
    docs = render({"https.enabled": True,
                   "registry.tls.mode": "secret", "registry.tls.existingSecret": "rc-tls",
                   "orchestration.tls.mode": "secret", "orchestration.tls.existingSecret": "oc-tls",
                   "orchestration.registryClientSecret": "oc-registry-client"})
    for deployment in ("Deployment/registry-center", "Deployment/orchestration-center"):
        spec = docs[deployment]["spec"]["template"]["spec"]
        assert spec["securityContext"]["fsGroup"] == 10001, deployment
        volumes = {v["name"]: v for v in spec["volumes"]}
        secret_volumes = [v for v in volumes.values() if "secret" in v]
        assert secret_volumes, deployment
        for volume in secret_volumes:
            assert volume["secret"]["defaultMode"] == 0o440, f"{deployment}/{volume['name']}"
    # RC TLS/signing files mount per-key (subPath) into the image directories
    rc = docs["Deployment/registry-center"]["spec"]["template"]["spec"]["containers"][0]
    mounts = rc["volumeMounts"]
    tls_paths = {m["mountPath"] for m in mounts if m.get("subPath") and "/etc/ssl/" in m["mountPath"]}
    assert tls_paths == {f"/opt/registry-center/etc/ssl/{k}"
                         for k in ("server.cer", "server_key.pem", "cert_pwd", "trust.cer")}
    signing_paths = {m["mountPath"] for m in mounts if m.get("subPath") and "/etc/sign_cert/" in m["mountPath"]}
    assert signing_paths == {f"/opt/registry-center/etc/sign_cert/{k}"
                             for k in ("sign.cer", "sign_key.pem", "cert_pwd")}
    # No whole-directory secret mounts remain on RC
    assert not any(m["mountPath"] == "/opt/registry-center/etc/ssl" and "subPath" not in m
                   for m in mounts)
    # OC TLS also mounts per-key (subPath) into the seeded emptyDir directory
    oc = docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]["containers"][0]
    oc_mounts = oc["volumeMounts"]
    oc_tls_paths = {m["mountPath"] for m in oc_mounts if m.get("subPath") and "/etc/ssl/" in m["mountPath"]}
    assert oc_tls_paths == {f"/opt/orchestration-center/etc/ssl/{k}"
                            for k in ("server.cer", "server_key.pem", "cert_pwd", "trust.cer")}
    # No whole-directory TLS mount on OC either
    assert not any(m["mountPath"] == "/opt/orchestration-center/etc/ssl" and "subPath" not in m
                   for m in oc_mounts)


def test_storage_class_names_prevent_pv_cross_binding():
    # Both PVs and PVCs without a storageClassName can cross-bind (field
    # crash: the OC runtime PVC claimed the MySQL PV). Each PV/PVC pair
    # must use a DISTINCT class name so binding is deterministic.
    text = (ROOT / "containerized/offline-install/scripts/install.sh").read_text(encoding="utf-8")
    # Database uses openan-local (with createStorageClass for binding mode)
    assert 'storageClassName: openan-local' in text
    assert 'createStorageClass: true' in text
    # OC runtime uses a distinct class name (no cross-binding with database)
    assert 'storageClassName: openan-oc-runtime' in text
    # Both appear in the hostpath/auto fallback branches
    assert text.count('storageClassName: openan-local') >= 1
    assert text.count('storageClassName: openan-oc-runtime') >= 1


def test_prepare_runtime_initcontainer_runs_as_root():
    # The hostPath PVC volume root is root:10001 mode 0755 (group no write);
    # the app user (10001) cannot mkdir. The initContainer must run as root,
    # create data/log, chown them to 10001 and make the root group-writable.
    docs = render()
    init = next(c for c in
                docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]["initContainers"]
                if c["name"] == "prepare-runtime")
    assert init["securityContext"]["runAsUser"] == 0
    command = " ".join(init["command"])
    assert "chown 10001:10001" in command
    assert "chmod 0770" in command


def test_frontend_backend_tls_mounts_for_mtls():
    # The frontend nginx needs TLS material to verify the backend server cert
    # and present a client certificate (mTLS) — the BFF proxy approach the
    # orchestration-center project itself uses (15-openan-backend.envsh).
    # Without it, HTTPS backends requiring client certs return 502.
    docs = render({"https.enabled": True,
                   "frontend.backendTlsSecret": "openan-ingress-client"})
    spec = docs["Deployment/openan-frontend"]["spec"]["template"]["spec"]
    volumes = {v["name"]: v for v in spec["volumes"]}
    assert volumes["backend-tls"]["secret"]["secretName"] == "openan-ingress-client"
    assert volumes["backend-tls"]["secret"]["defaultMode"] == 0o440
    mounts = spec["containers"][0]["volumeMounts"]
    assert any(m["mountPath"] == "/etc/nginx/backend-tls" and m["readOnly"]
               for m in mounts)
    # No TLS volume when the secret is not set
    default = render()
    default_volumes = {v["name"] for v in
                       default["Deployment/openan-frontend"]["spec"]["template"]["spec"]["volumes"]}
    assert "backend-tls" not in default_volumes


def test_installer_emits_frontend_backend_tls():
    # The installer wires the ingress client Secret as the frontend backend
    # TLS material so the frontend nginx can do mTLS to the backends.
    text = (ROOT / "containerized/offline-install/scripts/install.sh").read_text(encoding="utf-8")
    assert "backendTlsSecret" in text
    assert "INGRESS_CLIENT_SECRET" in text


def test_installer_deploys_with_helm_upgrade_install():
    # Re-running the installer upgrades an existing release in place instead
    # of aborting: the deploy step must be the idempotent helm upgrade
    # --install (revision history kept for rollback) and the legacy
    # "does not support upgrades" refusal must stay gone.
    text = (ROOT / "containerized/offline-install/scripts/install.sh").read_text(encoding="utf-8")
    assert '"$HELM" upgrade --install openan' in text
    assert '"$HELM" install openan' not in text
    assert "does not support upgrades" not in text
    # Upgrade mode is detected before the confirmation summary so the
    # operator sees what a re-run will do.
    assert "RELEASE_ACTION" in text


def test_external_database_type_renders_passthrough():
    # issue #36: a type without a database.backends entry is an EXTERNAL
    # database: no workload or storage renders, and the type reaches the
    # services verbatim (PERSISTENCE_MODE passthrough).
    docs = render({"database.type": "gauss", "database.host": "gauss.internal",
                   "database.port": 5432, "database.existingSecret": "db-cred"})
    assert "StatefulSet/openan-postgres" not in docs
    assert "StatefulSet/openan-mysql" not in docs
    for doc in ("ConfigMap/openan-postgres-init", "ConfigMap/openan-mysql-init"):
        assert doc not in docs
    for component in ("registry", "orchestration"):
        config = docs[f"ConfigMap/{component}-center-config"]["data"]
        assert config["PERSISTENCE_MODE"] == "gauss"
        assert config["DB_HOST"] == "gauss.internal"
        assert config["DB_PORT"] == "5432"
    # The application DB_PASSWORD reads the generic external credential key
    env = {e["name"]: e for e in
           docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]["containers"][0]["env"]}
    assert env["DB_PASSWORD"]["valueFrom"]["secretKeyRef"] == {"name": "db-cred", "key": "password"}


def test_unknown_type_without_host_fails_listing_bundled():
    # A typo must die at render time with the bundled names, not pass
    # through as a bogus PERSISTENCE_MODE and crash-loop at runtime.
    error = render({"database.type": "postgers"}, success=False)
    assert "is not a bundled backend" in error
    assert "mysql, postgresql" in error


def test_external_type_requires_port_and_secret():
    error = render({"database.type": "gauss", "database.host": "gauss.internal",
                    "database.existingSecret": "db-cred"}, success=False)
    assert "set database.port" in error
    # Clear the BASE credential: the external path must demand its own
    # existingSecret (the BASE installs the installer's bundled Secret).
    error = render({"database.type": "gauss", "database.host": "gauss.internal",
                    "database.port": 5432, "database.existingSecret": ""}, success=False)
    assert "database.existingSecret" in error


SECURITY_HEADERS = ("Content-Security-Policy", "X-Frame-Options", "X-Content-Type-Options",
                    "Referrer-Policy", "Permissions-Policy")


def test_web_entry_security_headers_render():
    # The Ingresses carry no response-header injection. Both ingress-nginx
    # mechanisms depend on cluster-wide controller settings that the chart
    # does not control: configuration-snippet is denied at admission unless
    # allow-snippet-annotations is on, and custom-headers is ignored (every
    # route answers 503) unless each header is allow-listed in
    # global-allowed-response-headers.
    docs = render()
    for name in ("openan-frontend-ingress", "openan-orchestration-ingress", "openan-registry-ingress"):
        annotations = docs["Ingress/" + name]["metadata"]["annotations"]
        assert "nginx.ingress.kubernetes.io/configuration-snippet" not in annotations, (
            f"{name} carries a configuration-snippet annotation"
        )
        assert "nginx.ingress.kubernetes.io/custom-headers" not in annotations, (
            f"{name} carries a custom-headers annotation"
        )
        assert annotations["nginx.ingress.kubernetes.io/proxy-read-timeout"] == "300"
    assert not [k for k in docs if k.endswith("-custom-headers")], "a custom-headers ConfigMap is rendered"
    # The designer entry nginx emits the full set at the server level (the
    # chart's default frontend is portal — the designer nginx config only
    # renders for frontend.type=workflow-designer).
    designer = render({"frontend.type": "workflow-designer"})
    conf = designer["ConfigMap/openan-frontend-nginx-config"]["data"]["default.conf"]
    for header in SECURITY_HEADERS:
        assert header in conf
    # Locations that set their own add_header repeat the set (nginx
    # inheritance breaks there): the cached-assets location carries it too.
    assert conf.count("Permissions-Policy") >= 2


def test_no_default_database_password():
    # Issue #56 (CWE-798): the chart shipped a hardcoded default database
    # password effective on direct helm install. The default is empty now
    # and validation fails without a credential; the known-default string
    # itself is rejected even when set explicitly.
    error = render({"database.existingSecret": ""}, success=False)
    assert "requires database.existingSecret or an explicit database.password" in error
    error = render({"database.existingSecret": "",
                    "database.password": "openan-db-password"}, success=False)
    assert "known default" in error
    # Explicit password or the installer's Secret both render cleanly.
    docs = render({"database.existingSecret": "",
                   "database.password": "operator-set-secret"})
    env = {e["name"]: e for e in
           docs["StatefulSet/openan-postgres"]["spec"]["template"]["spec"]["containers"][0]["env"]}
    assert env["POSTGRES_PASSWORD"]["value"] == "operator-set-secret"


def test_oc_llm_env_no_duplicates_with_keys():
    # Issue #65: when embed/rerank apiKey or existingSecret is non-empty,
    # the generic range loop AND stale dedicated embed/rerank sections both
    # rendered LLM_EMBED_API_KEY / LLM_RERANK_API_KEY — the duplicate env
    # entries made helm upgrade fail on $setElementOrder (the API server
    # rejects a patch list with two unanchored same-name elements). The
    # dedicated sections are removed; each env name must appear exactly once
    # for both injection paths (apiKey inline and existingSecret reference).
    from collections import Counter
    for extra in (
        {"orchestration.llm.embed.apiKey": "sk-embed",
         "orchestration.llm.rerank.apiKey": "sk-rerank"},
        {"orchestration.llm.embed.existingSecret": "llm-keys",
         "orchestration.llm.embed.existingSecretKey": "embed-key",
         "orchestration.llm.rerank.existingSecret": "llm-keys",
         "orchestration.llm.rerank.existingSecretKey": "rerank-key"},
    ):
        docs = render({"orchestration.llm.embed.model": "text-embedding-v3",
                       "orchestration.llm.embed.url": "http://test/v1/embeddings",
                       "orchestration.llm.rerank.model": "gte-rerank",
                       "orchestration.llm.rerank.url": "http://test/v1/rerank",
                       **extra})
        container = docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]["containers"][0]
        names = [e["name"] for e in container["env"]]
        dupes = {k: v for k, v in Counter(names).items() if v > 1}
        assert not dupes, f"duplicate env entries: {dupes}"
        assert names.count("LLM_EMBED_API_KEY") == 1
        assert names.count("LLM_RERANK_API_KEY") == 1
        assert names.count("LLM_CHAT_API_KEY") <= 1


def test_oc_probes_are_tcp_socket_on_the_named_port():
    # OC has no unauthenticated HTTP endpoint (all routes return 401), so
    # the liveness signal is the TCP listener; every kubelet exec probe
    # would cold-start a fresh Python process and crash-loop healthy pods on
    # constrained nodes (field regression on the online line). All three
    # probes target the NAMED service port: orchestration.port changes flow
    # into the probes without any probe edit.
    docs = render()
    oc = docs["Deployment/orchestration-center"]["spec"]["template"]["spec"]["containers"][0]
    assert oc["ports"] == [{"containerPort": 5001, "name": "http"}]
    for probe in ("startupProbe", "livenessProbe", "readinessProbe"):
        assert oc[probe]["tcpSocket"]["port"] == "http"
        assert "exec" not in oc[probe] and "httpGet" not in oc[probe]
    moved = render({"orchestration.port": 5501})
    oc = moved["Deployment/orchestration-center"]["spec"]["template"]["spec"]["containers"][0]
    assert oc["ports"] == [{"containerPort": 5501, "name": "http"}]
    assert oc["startupProbe"]["tcpSocket"]["port"] == "http"
    assert moved["ConfigMap/orchestration-center-config"]["data"]["ORCH_PORT"] == "5501"


def test_bundled_mysql_renders_from_descriptor():
    # The generic database/statefulset.yaml renders the mysql descriptor:
    # same workload names, env, probes and init script as the historical
    # per-type templates (selector-compatible across upgrades).
    docs = render({"database.type": "mysql", "database.existingSecret": "db-cred"})
    container = docs["StatefulSet/openan-mysql"]["spec"]["template"]["spec"]["containers"][0]
    assert container["image"] == "mysql:8.4.3"
    assert "--character-set-server" in container["args"]
    env = {e["name"]: e for e in container["env"]}
    assert env["MYSQL_ROOT_PASSWORD"]["valueFrom"]["secretKeyRef"] == {
        "name": "db-cred", "key": "mysql-root-password"}
    assert "mysqladmin ping" in " ".join(container["readinessProbe"]["exec"]["command"])
    init = docs["ConfigMap/openan-mysql-init"]["data"]["create-databases.sh"]
    assert "CREATE DATABASE IF NOT EXISTS registry_center" in init
    # Operator passwords may contain single quotes: the bootstrap escapes
    # them by doubling before interpolating into the SQL literal.
    assert "${MYSQL_ROOT_PASSWORD//\\'/\\'\\'}" in init
    assert "IDENTIFIED BY '${ESCAPED_ROOT_PASSWORD}'" in init
    # The postgres bootstrap carries the same escape for its password literal.
    pg_docs = render({"database.type": "postgresql"})
    pg_init = pg_docs["ConfigMap/openan-postgres-init"]["data"]["create-databases.sh"]
    assert "${POSTGRES_PASSWORD//\\'/\\'\\'}" in pg_init
    assert "PASSWORD '${ESCAPED_PASSWORD}'" in pg_init


def test_installer_emits_unified_database_block():
    # issue #36: the per-type postgresql:/mysql: values duplication is gone.
    # The installer emits ONE database block; the bundled backend image
    # override lives under database.backends.<type> and is generic (chart
    # bundleImage descriptor + legacy config.env knobs), storage under
    # database.storage, external types carry host/port/passwordKey.
    text = (ROOT / "containerized/offline-install/scripts/install.sh").read_text(encoding="utf-8")
    assert 'echo "  backends:"' in text
    assert 'echo "    ${DB_TYPE}:"' in text
    assert 'echo "  host: \\"${DB_HOST}\\"' in text
    assert 'echo "  passwordKey: password"' in text
    assert '"password=${DB_PASSWORD}"' in text  # external credential key
    assert 'echo "postgresql:"' not in text
    assert 'echo "mysql:"' not in text
    # Generic image emission: the registry-relative ref comes from the chart
    # descriptor (bundleImage), with the legacy POSTGRES_IMAGE/MYSQL_IMAGE
    # config.env knobs kept working for the two historical types.
    assert 'bundled_db_field "$DB_TYPE" bundleImage' in text
    assert 'echo "      image: \\"${REG_HOST}/${DB_IMAGE_OVERRIDE}\\"' in text
    # No per-type emission branch remains.
    assert 'if [ "$DB_TYPE" = "mysql" ]; then' not in text
    assert "postgresql|mysql) DB_BUNDLED" not in text


def test_offline_installer_database_menu_is_chart_data_driven():
    # The interactive menu, the bundled/external classification and the
    # image override follow database.backends in the bundled chart data —
    # adding a bundled backend to the chart never touches the installer
    # (zero-hardcode contract; the awk parser has a bash-side runtime test
    # where bash is available).
    script = (ROOT / "containerized/offline-install/scripts/install.sh").read_text(encoding="utf-8")
    assert "bundled_db_types()" in script
    assert "bundled_db_field()" in script
    assert 'ask_choice "  Database backend:" $DB_MENU' in script
    # The chart carries the registry-relative bundleImage the installer emits.
    chart = (ROOT / "containerized/offline-install/chart/values.yaml").read_text(encoding="utf-8")
    assert 'bundleImage: "library/postgres:15-alpine"' in chart
    assert 'bundleImage: "library/mysql:8.4.3"' in chart


def test_gen_certs_tool_resolves_inside_the_bundle():
    # Issue #67: the scripts resolved the gen_certs tool via
    # REPO_ROOT="$BUNDLE_DIR/../.." — a source-tree-only relative path
    # that breaks on any machine other than the build machine. The tool
    # now ships INSIDE the bundle ($BUNDLE_DIR/tool/) and the scripts
    # reference it there; the builder copies from the repo root
    # (where the tools actually live after 1c6367f), not from the
    # offline-install subdirectory (which only has a stale symlink).
    for script in ("containerized/offline-install/scripts/check-env.sh",
                   "containerized/offline-install/scripts/install.sh"):
        text = (ROOT / script).read_text(encoding="utf-8")
        # The tool is referenced inside the bundle, not two levels outside.
        assert "$BUNDLE_DIR/tool/gen_certs_offline.py" in text, script
        # The source-tree-only REPO_ROOT resolution is gone.
        assert 'REPO_ROOT="$(cd "$BUNDLE_DIR/../.." && pwd)"' not in text, script
        assert "$REPO_ROOT/tool/" not in text, script
    # The builder copies from the repo root, not from the (stale) subdirectory.
    builder = (ROOT / "containerized/offline-install/build/build-offline.sh").read_text(encoding="utf-8")
    assert 'cp -r "$REPO_ROOT/tool" "$BUNDLE/tool"' in builder
    assert 'cp -r "$OFFLINE_SRC/tool" "$BUNDLE/tool"' not in builder


def test_oc_verify_client_follows_values():
    # The OC image defaults to ORCH_VERIFY_CLIENT=true; without the configmap
    # override, the OC always requires client certificates regardless of the
    # chart value, and the portal nginx (which has no client cert) gets 502.
    docs = render()
    config = docs["ConfigMap/orchestration-center-config"]["data"]
    assert config["ORCH_VERIFY_CLIENT"] == "false"  # follows https.verifyClient default
    mtls = render({"https.enabled": True, "https.verifyClient": True,
                   "registry.ingressClientSecret": "ingress-client"})
    assert mtls["ConfigMap/orchestration-center-config"]["data"]["ORCH_VERIFY_CLIENT"] == "true"


def test_oc_runtime_pv_fallback_renders():
    # PR #31 added the runtime PVC; clusters without a StorageClass left it
    # Pending forever (field crash). The fallback mirrors the database
    # storage blocks: createPV + useHostPath + nodeName + storageClassName.
    docs = render({"orchestration.persistence.createPV": True,
                   "orchestration.persistence.useHostPath": True,
                   "orchestration.persistence.nodeName": "node185",
                   "orchestration.persistence.storageClassName": "openan-local"})
    pv = docs["PersistentVolume/openan-oc-runtime-pv"]
    assert pv["spec"]["hostPath"]["path"] == "/data/openan-orchestration-runtime"
    assert pv["spec"]["storageClassName"] == "openan-local"
    affinity = pv["spec"]["nodeAffinity"]["required"]["nodeSelectorTerms"][0]["matchExpressions"][0]
    assert affinity["values"] == ["node185"]
    pvc = docs["PersistentVolumeClaim/orchestration-center-runtime"]
    assert pvc["spec"]["storageClassName"] == "openan-local"
    # Default render: no PV created
    default = render()
    assert "PersistentVolume/openan-oc-runtime-pv" not in default


def test_installer_emits_orchestration_persistence():
    # The installer must set the runtime PVC storage from STORAGE_MODE,
    # matching the database fallback (field crash: PVC Pending, no SC).
    text = (ROOT / "containerized/offline-install/scripts/install.sh").read_text(encoding="utf-8")
    assert "createPV: true" in text
    assert "/data/openan-orchestration-runtime" in text
    # Appear in both the database section and the orchestration section
    assert text.count("createPV: true") >= 2


def test_installer_security_contract():
    # Security batch: strict mode, no default DB password, credentials only as
    # Secret references (never inlined into the generated values file).
    text = (ROOT / "containerized/offline-install/scripts/install.sh").read_text(encoding="utf-8")
    assert "set -euo pipefail" in text
    assert "openan-db-password" not in text
    assert "initialPassword" not in text
    assert "existingSecret: openan-db-credentials" in text
    assert "existingSecret: openan-admin" in text
    assert "create_secret_from_pairs" in text  # stdin JSON, never argv


def test_example_values_really_render():
    # The pure-Helm entry point documented in chart/README.md: the shipped
    # example must render and carry Secret references, not inline credentials.
    if not HELM:
        pytest.skip("Set HELM_BIN to run real Helm render validation")
    example = ROOT / "containerized/offline-install/example.values.yaml"
    result = subprocess.run([HELM, "template", "openan", str(CHART), "--namespace", "openan",
                             "--kube-version", "1.33.0", "-f", str(example)],
                            capture_output=True, text=True, encoding="utf-8", timeout=40)
    assert result.returncode == 0, result.stderr
    docs = list(yaml.safe_load_all(result.stdout))
    assert any(d and d.get("kind") == "Deployment" for d in docs)
    rendered = result.stdout
    assert "openan-rc-tls" in rendered and "openan-ingress-client" in rendered
    assert "proxy-ssl-verify" in rendered  # backend verification on
    text = example.read_text(encoding="utf-8")
    assert "initialPassword" not in text
    assert "apiKey:" not in text


def test_frontend_image_override_beats_type_default():
    docs = render({"frontend.image.repository": "harbor.local/openan/portal-custom",
                   "frontend.image.tag": "custom"})
    container = docs["Deployment/openan-frontend"]["spec"]["template"]["spec"]["containers"][0]
    assert container["image"] == "harbor.local/openan/portal-custom:custom"


def test_frontend_disabled_renders_nothing():
    docs = render({"frontend.enabled": False})
    for key in ("Deployment/openan-frontend", "Service/openan-frontend",
                "ConfigMap/openan-frontend-nginx-config", "Ingress/openan-frontend-ingress"):
        assert key not in docs
    assert "Ingress/openan-registry-ingress" in docs


def test_designer_initcontainer_follows_https_switch():
    docs = render({"frontend.type": "workflow-designer", "https.enabled": True})
    init = docs["Deployment/openan-frontend"]["spec"]["template"]["spec"]["initContainers"][0]
    env = {e["name"]: e["value"] for e in init["env"]}
    assert env["BACKEND_SCHEME"] == "https"


HTTPS_SETTINGS = {"https.enabled": True,
                  "registry.tls.mode": "secret", "registry.tls.existingSecret": "rc-tls",
                  "orchestration.tls.mode": "secret", "orchestration.tls.existingSecret": "oc-tls",
                  "ingress.backendVerifyServer": True,
                  "registry.ingressClientSecret": "ingress-client",
                  "orchestration.ingressClientSecret": "ingress-client"}


def test_ingress_verifies_https_backends():
    docs = render(HTTPS_SETTINGS)
    for name, service in [("Ingress/openan-registry-ingress", "registry-center"),
                          ("Ingress/openan-orchestration-ingress", "orchestration-center")]:
        annotations = docs[name]["metadata"]["annotations"]
        assert annotations["nginx.ingress.kubernetes.io/backend-protocol"] == "HTTPS"
        assert annotations["nginx.ingress.kubernetes.io/proxy-ssl-verify"] == "on"
        assert annotations["nginx.ingress.kubernetes.io/proxy-ssl-server-name"] == "true"
        assert annotations["nginx.ingress.kubernetes.io/proxy-ssl-name"] == service
        assert annotations["nginx.ingress.kubernetes.io/proxy-ssl-secret"] == "openan/ingress-client"
    # the frontend ingress backend stays plain HTTP: no verification there
    annotations = docs["Ingress/openan-frontend-ingress"]["metadata"]["annotations"]
    assert "nginx.ingress.kubernetes.io/proxy-ssl-verify" not in annotations


def test_https_without_backend_verify_keeps_verify_off():
    docs = render({"https.enabled": True})
    for name in ("Ingress/openan-registry-ingress", "Ingress/openan-orchestration-ingress"):
        annotations = docs[name]["metadata"]["annotations"]
        assert annotations["nginx.ingress.kubernetes.io/proxy-ssl-verify"] == "off"
        assert "nginx.ingress.kubernetes.io/proxy-ssl-secret" not in annotations


def test_backend_verify_requires_ingress_client_secret():
    error = render({"https.enabled": True, "ingress.backendVerifyServer": True}, success=False)
    assert "ingressClientSecret" in error


def test_https_backends_mount_operator_tls_secrets():
    docs = render(HTTPS_SETTINGS)
    for deployment, secret in [("Deployment/registry-center", "rc-tls"),
                               ("Deployment/orchestration-center", "oc-tls")]:
        volumes = {v["name"]: v for v in docs[deployment]["spec"]["template"]["spec"]["volumes"]}
        assert volumes["tls-certs"]["secret"]["secretName"] == secret


def test_https_disabled_renders_no_tls_material():
    # Issue #68: with https.enabled=false the installer used to leave tls.mode
    # at the chart default (auto), so RC still generated and mounted a
    # certificate nobody uses. Two layers of defense: the installer now emits
    # tls.mode: off explicitly, and the chart templates gate on https.enabled
    # (matching the OC templates). Both paths are verified here.
    base = {"registry.image.tag": "t", "orchestration.image.tag": "t",
            "frontend.image.tag": "t", "database.existingSecret": "test"}

    def count_tls(docs):
        mounts = secrets = 0
        for d in docs.values():
            if d.get("kind") == "Deployment":
                spec = d["spec"]["template"]["spec"]
                for c in spec.get("initContainers", []) + spec.get("containers", []):
                    mounts += sum(1 for m in c.get("volumeMounts", [])
                                  if "/etc/ssl/" in m.get("mountPath", ""))
            if d.get("kind") == "Secret" and "tls" in d["metadata"]["name"]:
                secrets += 1
        return mounts, secrets

    # Path 1: installer emits tls.mode=off (what install.sh writes now)
    docs = render({**base, "https.enabled": False, "registry.tls.mode": "off",
                   "orchestration.tls.mode": "off"})
    mounts, secrets = count_tls(docs)
    assert mounts == 0 and secrets == 0

    # Path 2: chart-level defense — https.enabled=false alone blocks TLS even
    # without the explicit mode override (the RC templates now check it).
    docs = render({**base, "https.enabled": False})
    mounts, secrets = count_tls(docs)
    assert mounts == 0 and secrets == 0

    # Sanity: HTTPS on still renders TLS material.
    docs = render({**base, "https.enabled": True,
                   "registry.tls.mode": "secret", "registry.tls.existingSecret": "rc-tls",
                   "orchestration.tls.mode": "secret", "orchestration.tls.existingSecret": "oc-tls"})
    mounts, secrets = count_tls(docs)
    assert mounts > 0 and secrets >= 0


def test_uninstall_metallb_pool_is_opt_in():
    # Issue #69: the uninstaller removed the shared MetalLB pool by default
    # (--yes always deleted it), taking unrelated LoadBalancer services down.
    # The default answer is now "no" and the prompt warns about shared use.
    text = (ROOT / "containerized/offline-install/scripts/uninstall.sh").read_text(encoding="utf-8")
    assert 'ask_yes_no "Remove the OpenAN MetalLB pool' in text
    # The default must be "no" (opt-in for shared infrastructure), not "yes"
    assert '"yes"' not in text.split("Remove the OpenAN MetalLB pool")[1].split("fi")[0].split("\n    fi")[0]
    # External LoadBalancer users are checked before deletion
    assert "outside" in text
    assert "Skipping the MetalLB pool removal" in text


def test_gen_certs_tool_builds_a_verifiable_chain(tmp_path):
    openssl = shutil.which("openssl")
    if not openssl:
        pytest.skip("openssl unavailable")
    tool = ROOT / "tool/gen_certs_offline.py"
    out = tmp_path / "certs"
    command = [sys.executable, str(tool), "--out", str(out), "--namespace", "openan",
               "--ingress-host", "openan.test", "--ingress-ip", "192.0.2.10",
               "--ca-password", "ContractCA#2026"]
    result = subprocess.run(command, capture_output=True, text=True, encoding="utf-8", timeout=180)
    assert result.returncode == 0, result.stderr
    for rel in ("ca/ca.cer", "ca/ca_key.pem", "ca/cert_pwd",
                "registry-center/server.cer", "registry-center/server_key.pem",
                "registry-center/trust.cer", "registry-center/cert_pwd",
                "orchestration-center/server.cer",
                "ingress/tls.crt", "ingress/tls.key",
                "ingress-client/tls.crt", "ingress-client/tls.key"):
        assert (out / rel).is_file(), rel
    for cert in ("registry-center/server.cer", "orchestration-center/server.cer",
                 "ingress/tls.crt", "ingress-client/tls.crt"):
        check = subprocess.run([openssl, "verify", "-CAfile", str(out / "ca" / "ca.cer"),
                                str(out / cert)], capture_output=True, text=True)
        assert check.returncode == 0, check.stderr
    text = subprocess.run([openssl, "x509", "-in", str(out / "registry-center" / "server.cer"),
                           "-noout", "-text"], capture_output=True, text=True).stdout
    assert "DNS:registry-center.openan.svc.cluster.local" in text
    assert "DNS:localhost" in text
    # app-consumed keys are encrypted; ingress keys stay plain for nginx
    app_key = (out / "registry-center" / "server_key.pem").read_text(encoding="utf-8")
    assert "ENCRYPTED PRIVATE KEY" in app_key or "DEK-Info" in app_key
    for plain_key in ("ingress/tls.key", "ingress-client/tls.key"):
        content = (out / plain_key).read_text(encoding="utf-8")
        assert "ENCRYPTED" not in content and "DEK-Info" not in content
    # re-runs never overwrite existing material
    rerun = subprocess.run(command, capture_output=True, text=True, encoding="utf-8", timeout=180)
    assert rerun.returncode == 0, rerun.stderr
    assert "SKIPPED (exists)" in rerun.stdout
