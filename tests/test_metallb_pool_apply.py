# Copyright (c) 2026 Huawei Technologies Co., Ltd.
# All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Issue #81: the MetalLB pool must wait for, and retry against, the webhook.

The IPAddressPool / L2Advertisement are validated by a webhook that the MetalLB
controller pod serves. On a fresh cluster that pod is not up yet when the
installers reach the pool step, so the first apply is refused. These tests run
the installers' own apply_metallb_pool function with a stubbed kubectl.
"""
import re
import subprocess

import pytest

from test_deployment_contract import BASH, ROOT
from test_offline_compose_contract import shell_path

SCRIPTS = [
    "containerized/online-install/install.sh",
    "containerized/offline-install/scripts/install.sh",
]

# kubectl stub: logs every call; the first $FAIL_APPLIES applies fail the way
# the MetalLB webhook does before its controller is ready.
STUB = r'''
CALLS="$WORK/calls"; COUNT="$WORK/applies"
log_info() { echo "INFO $1"; }
log_warn() { echo "WARN $1"; }
log_error() { echo "ERROR $1" >&2; }
sleep() { :; }
kubectl() {
    echo "$*" >> "$CALLS"
    case "$*" in
        *"get deployment controller"*) return "${NO_CONTROLLER:-0}" ;;
        *"rollout status"*) return 0 ;;
        "apply -f -")
            cat > "$WORK/manifest"
            n=$(( $(cat "$COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$COUNT"
            if [ "$n" -le "${FAIL_APPLIES:-0}" ]; then
                echo 'Error from server (InternalError): failed calling webhook "ipaddresspoolvalidationwebhook.metallb.io": connect: connection refused' >&2
                return 1
            fi
            echo "ipaddresspool.metallb.io/openan-pool created" ;;
    esac
}
KUBECTL=kubectl
. "$FUNC"
apply_metallb_pool 10.0.0.200-10.0.0.250
echo "RETURNED"
'''


def extract_function(script):
    text = (ROOT / script).read_text(encoding="utf-8")
    match = re.search(r"^apply_metallb_pool\(\) \{\n.*?^\}\n", text, re.M | re.S)
    assert match, f"apply_metallb_pool missing from {script}"
    return match.group(0)


def run(tmp_path, script, **env):
    if not BASH:
        pytest.skip("Set BASH_BIN")
    func = tmp_path / "func.sh"
    func.write_text(extract_function(script), encoding="utf-8", newline="\n")
    variables = {"WORK": shell_path(tmp_path), "FUNC": shell_path(func),
                 "METALLB_POOL_APPLY_TRIES": "4", **env}
    prefix = "".join(f"{k}='{v}'; " for k, v in variables.items())
    result = subprocess.run([BASH, "-c", prefix + STUB], capture_output=True,
                            text=True, encoding="utf-8")
    calls = (tmp_path / "calls").read_text(encoding="utf-8").splitlines()
    return result, calls


@pytest.mark.parametrize("script", SCRIPTS)
def test_waits_for_controller_then_retries_until_webhook_answers(tmp_path, script):
    result, calls = run(tmp_path, script, FAIL_APPLIES="2")
    assert result.returncode == 0, result.stderr
    assert "RETURNED" in result.stdout
    rollout = calls.index("-n metallb-system rollout status deployment/controller --timeout=180s")
    applies = [i for i, call in enumerate(calls) if call == "apply -f -"]
    assert len(applies) == 3 and rollout < applies[0]
    assert "attempt 1/4" in result.stdout and "attempt 2/4" in result.stdout
    assert "ipaddresspool.metallb.io/openan-pool created" in result.stdout
    manifest = (tmp_path / "manifest").read_text(encoding="utf-8")
    assert "- 10.0.0.200-10.0.0.250" in manifest and "kind: L2Advertisement" in manifest


@pytest.mark.parametrize("script", SCRIPTS)
def test_gives_up_with_the_webhook_error_and_a_hint(tmp_path, script):
    result, calls = run(tmp_path, script, FAIL_APPLIES="99")
    assert result.returncode == 1
    assert "RETURNED" not in result.stdout
    assert calls.count("apply -f -") == 4
    assert "connection refused" in result.stderr
    assert "after 4 attempts" in result.stderr and "metallb-system get pods" in result.stderr


@pytest.mark.parametrize("script", SCRIPTS)
def test_existing_metallb_without_controller_deployment_still_applies(tmp_path, script):
    # A MetalLB installed another way (e.g. Helm) names its deployment
    # differently; the pool must still be applied, without the rollout wait.
    result, calls = run(tmp_path, script, NO_CONTROLLER="1")
    assert result.returncode == 0, result.stderr
    assert not any("rollout status" in call for call in calls)
    assert calls.count("apply -f -") == 1


@pytest.mark.parametrize("script", SCRIPTS)
def test_pool_goes_through_the_helper_and_no_dead_wait_remains(script):
    text = (ROOT / script).read_text(encoding="utf-8")
    assert "deploy/metallb-controller" not in text
    body = text.split("apply_metallb_pool() {", 1)[1].split("\n}\n", 1)[1]
    assert "kind: IPAddressPool" not in body
    assert re.search(r'^\s+apply_metallb_pool "\$METALLB_POOL(_CFG)?"$', body, re.M)
