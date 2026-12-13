#
# Copyright 2026 Canonical, Ltd.
#

import re
import shlex

import pytest
from k8s_test_harness.util import docker_util, fips_util
from test_util import config, rock

IMAGE_NAME = "cilium"
IMAGE_BASE = f"ghcr.io/canonical/{IMAGE_NAME}"
IMAGE_ENTRYPOINT = "cilium-agent --version"


def get_cilium_params():
    return rock.get_rock_test_param(IMAGE_NAME, config.IMAGE_ARCH)


@pytest.mark.parametrize("rock_param", get_cilium_params(), ids=rock.rock_param_id)
def test_executable(rock_param: rock.RockTestParam):
    rock.run_image_direct(rock_param.image, rock_param.version, IMAGE_ENTRYPOINT)


@pytest.mark.parametrize("rock_param", get_cilium_params(), ids=rock.rock_param_id)
def test_pebble_executable(rock_param: rock.RockTestParam):
    if rock_param.variant == "static":
        # Static variants use different rockcraft channels with different pebble versions
        rock.check_pebble_direct(rock_param.image)
    else:
        rock.check_pebble_direct(rock_param.image, config.PEBBLE_VERSION)


@pytest.mark.parametrize("GOFIPS", [0, 1], ids=lambda v: f"GOFIPS={v}")
@pytest.mark.parametrize("rock_param", get_cilium_params(), ids=rock.rock_param_id)
def test_fips(rock_param: rock.RockTestParam, GOFIPS):
    rockcraft_yaml_path = config.REPO_PATH / rock_param.path / "rockcraft.yaml"
    rockcraft_yaml = rockcraft_yaml_path.read_text()

    # TODO: Remove this once this is solved: https://bugs.launchpad.net/go-snap/+bug/2131731
    if GOFIPS == 1 and not fips_util.is_fips_rock(rockcraft_yaml):
        pytest.skip("This version of the ROCK is not built for FIPS")

    entrypoint = shlex.split(IMAGE_ENTRYPOINT)

    docker_env = ["-e", f"GOFIPS={GOFIPS}"]
    process = docker_util.run_in_docker(
        rock_param.image, entrypoint, check_exit_code=False, docker_args=docker_env
    )

    expected_returncode, expected_error = fips_util.fips_expectations(
        rockcraft_yaml, GOFIPS
    )

    assert (
        process.returncode == expected_returncode
    ), f"Return code mismatch for {entrypoint} in image {rock_param.image}, stderr: {process.stderr}"
    assert (
        expected_error in process.stderr
    ), f"Error message mismatch for {entrypoint} in image {rock_param.image}, stderr: {process.stderr}"


@pytest.mark.parametrize("rock_param", get_cilium_params(), ids=rock.rock_param_id)
def test_envoy_openssl(rock_param: rock.RockTestParam):
    rockcraft_yaml_path = config.REPO_PATH / rock_param.path / "rockcraft.yaml"
    rockcraft_yaml = rockcraft_yaml_path.read_text()

    if "--config=openssl" not in rockcraft_yaml:
        pytest.skip("This version of the ROCK does not build Envoy with OpenSSL")

    version_process = docker_util.run_in_docker(
        rock_param.image,
        ["/usr/bin/cilium-envoy", "--version"],
        check_exit_code=False,
    )
    assert version_process.returncode == 0, (
        f"cilium-envoy --version failed in {rock_param.image}: "
        f"{version_process.stderr}"
    )
    assert "OpenSSL" in version_process.stdout, (
        f"Expected OpenSSL in cilium-envoy --version stdout: "
        f"{version_process.stdout}"
    )
    assert "BoringSSL" not in version_process.stdout, (
        f"Unexpected BoringSSL in cilium-envoy --version stdout: "
        f"{version_process.stdout}"
    )

    ld_process = docker_util.run_in_docker(
        rock_param.image,
        ["/usr/bin/cilium-envoy", "--version"],
        check_exit_code=False,
        docker_args=["-e", "LD_DEBUG=libs"],
    )
    assert ld_process.returncode == 0, (
        f"LD_DEBUG=libs cilium-envoy --version failed in {rock_param.image}: "
        f"{ld_process.stderr}"
    )
    assert re.search(
        r"calling init: (?:/usr)?/lib/[^/\s]+-linux-gnu/libcrypto\.so\.3",
        ld_process.stderr,
    ), (
        f"Expected system libcrypto.so.3 under /lib/ in LD_DEBUG output: "
        f"{ld_process.stderr}"
    )
