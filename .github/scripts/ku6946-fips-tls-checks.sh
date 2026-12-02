#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 <amd64|arm64> | --local-smoke <image-ref>" >&2
  exit 2
}

if [[ $# -lt 1 ]]; then
  usage
fi

LOCAL_SMOKE_IMAGE=""
ARCH=""
if [[ "$1" == "--local-smoke" ]]; then
  [[ $# -eq 2 ]] || usage
  LOCAL_SMOKE_IMAGE="$2"
  ARCH="amd64"
else
  ARCH="$1"
fi

case "$ARCH" in
  amd64) TRIPLET="x86_64-linux-gnu" ;;
  arm64) TRIPLET="aarch64-linux-gnu" ;;
  *) usage ;;
esac

PORT=18443
BASE_ID=200
WORKDIR=$(mktemp -d /tmp/ku6946-tls.XXXXXX)
SUMMARY_FILE="${GITHUB_STEP_SUMMARY:-$WORKDIR/summary.md}"
ACTIVE_ROOTFS=""
ACTIVE_ENVOY_PID=""
ACTIVE_SMOKE_CID=""

unmount_rootfs() {
  local rootfs="$1"
  [[ -n "$rootfs" && -d "$rootfs" ]] || return 0

  if mountpoint -q "$rootfs/proc/sys" 2>/dev/null; then
    umount "$rootfs/proc/sys" || { sleep 0.5; umount "$rootfs/proc/sys"; }
  fi
  if mountpoint -q "$rootfs/dev" 2>/dev/null; then
    umount -R "$rootfs/dev" || { sleep 0.5; umount -R "$rootfs/dev"; }
  fi
  if mountpoint -q "$rootfs/proc" 2>/dev/null; then
    umount "$rootfs/proc" || { sleep 0.5; umount "$rootfs/proc"; }
  fi
}

stop_envoy() {
  if [[ -n "$ACTIVE_ENVOY_PID" ]]; then
    kill "$ACTIVE_ENVOY_PID" 2>/dev/null || true
    wait "$ACTIVE_ENVOY_PID" 2>/dev/null || true
    ACTIVE_ENVOY_PID=""
  fi
  if [[ -n "$ACTIVE_SMOKE_CID" ]]; then
    docker rm -f "$ACTIVE_SMOKE_CID" >/dev/null 2>&1 || true
    ACTIVE_SMOKE_CID=""
  fi
}

cleanup() {
  stop_envoy
  if [[ -n "$ACTIVE_ROOTFS" ]]; then
    unmount_rootfs "$ACTIVE_ROOTFS" || true
  fi
  if [[ -z "$ACTIVE_ROOTFS" ]] || { ! mountpoint -q "$ACTIVE_ROOTFS/dev" 2>/dev/null && ! mountpoint -q "$ACTIVE_ROOTFS/proc" 2>/dev/null; }; then
    rm -rf "$WORKDIR"
  fi
}
trap cleanup EXIT

retry_cmd() {
  local attempts="$1"
  shift
  local n=1
  until "$@"; do
    if (( n >= attempts )); then
      return 1
    fi
    echo "Command failed (attempt $n/$attempts), retrying in 5s: $*" >&2
    sleep 5
    (( n++ ))
  done
}

generate_certs() {
  local dir="$1"
  mkdir -p "$dir"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
    -keyout "$dir/ecdsa-p256.key" -out "$dir/ecdsa-p256.crt" \
    -days 1 -nodes -subj "/CN=localhost" 2>/dev/null
  openssl req -x509 -newkey rsa:2048 -sha256 \
    -keyout "$dir/rsa-2048.key" -out "$dir/rsa-2048.crt" \
    -days 1 -nodes -subj "/CN=localhost" 2>/dev/null
  openssl req -x509 -newkey rsa:2560 -sha256 \
    -keyout "$dir/rsa-2560.key" -out "$dir/rsa-2560.crt" \
    -days 1 -nodes -subj "/CN=localhost" 2>/dev/null
  openssl req -x509 -newkey ed25519 \
    -keyout "$dir/ed25519.key" -out "$dir/ed25519.crt" \
    -days 1 -nodes -subj "/CN=localhost" 2>/dev/null
  chmod 644 "$dir"/*.key "$dir"/*.crt
}

write_envoy_config() {
  local out="$1"
  local bind_addr="$2"
  local cert_path="$3"
  local key_path="$4"
  local with_policy="${5:-0}"

  local policy_block=""
  if [[ "$with_policy" == "1" ]]; then
    policy_block="            tls_params:
              compliance_policies:
              - FIPS_202205"
  fi

  cat >"$out" <<EOF
static_resources:
  listeners:
  - name: tls_listener
    address:
      socket_address:
        address: ${bind_addr}
        port_value: ${PORT}
    filter_chains:
    - transport_socket:
        name: envoy.transport_sockets.tls
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
          common_tls_context:
${policy_block}
            tls_certificates:
            - certificate_chain:
                filename: ${cert_path}
              private_key:
                filename: ${key_path}
      filters:
      - name: envoy.filters.network.http_connection_manager
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
          stat_prefix: ingress_https
          route_config:
            name: local_route
            virtual_hosts:
            - name: local_service
              domains: ["*"]
              routes:
              - match:
                  prefix: "/"
                direct_response:
                  status: 200
                  body:
                    inline_string: "ok\n"
          http_filters:
          - name: envoy.filters.http.router
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
EOF
}

start_chroot_envoy() {
  local rootfs="$1"
  local cert_name="$2"
  local with_policy="${3:-0}"
  local log_file="$WORKDIR/envoy.log"

  stop_envoy
  : >"$log_file"
  mkdir -p "$rootfs/envoy" "$rootfs/tmp"
  chmod 1777 "$rootfs/tmp"
  cp "$WORKDIR/certs/${cert_name}.crt" "$rootfs/envoy/cert.pem"
  cp "$WORKDIR/certs/${cert_name}.key" "$rootfs/envoy/key.pem"
  write_envoy_config "$rootfs/envoy/config.yaml" "127.0.0.1" "/envoy/cert.pem" "/envoy/key.pem" "$with_policy"

  (( BASE_ID++ ))
  chroot "$rootfs" /usr/bin/cilium-envoy -c /envoy/config.yaml --concurrency 1 --base-id "$BASE_ID" >"$log_file" 2>&1 &
  ACTIVE_ENVOY_PID=$!

  local i
  for (( i = 0; i < 80; i++ )); do
    if ! kill -0 "$ACTIVE_ENVOY_PID" 2>/dev/null; then
      wait "$ACTIVE_ENVOY_PID" 2>/dev/null || true
      ACTIVE_ENVOY_PID=""
      return 1
    fi
    if grep -q "starting main dispatch loop" "$log_file" 2>/dev/null; then
      return 0
    fi
    sleep 0.1
  done

  echo "Harness error: cilium-envoy timed out waiting for dispatch loop" >&2
  cat "$log_file" >&2
  stop_envoy
  exit 1
}

extract_envoy_error() {
  local log_file="$WORKDIR/envoy.log"
  local line
  line=$(awk 'NF { last = $0 } END { print last }' "$log_file")
  line=$(sed -E 's/^\[[^]]+\]\[[^]]+\]\[[^]]+\]\[[^]]+\] \[[^]]+\] //' <<<"$line")
  echo "${line:-unknown startup failure}"
}

probe_sclient() {
  local extra_args=("$@")
  local out rc
  set +e
  out=$(printf 'GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n' | \
    timeout 10 openssl s_client -connect "127.0.0.1:${PORT}" -servername localhost -ign_eof "${extra_args[@]}" 2>&1)
  rc=$?
  set -e

  # Distinguish TCP connection failures (harness bug) from TLS handshake refusals.
  if ! grep -q "^CONNECTED(" <<<"$out"; then
    echo "Harness error: s_client did not connect to 127.0.0.1:${PORT} (args: ${extra_args[*]})" >&2
    echo "$out" >&2
    exit 1
  fi

  if (( rc == 0 )) && grep -q "^HTTP/1.1 200 OK" <<<"$out"; then
    local cipher group
    cipher=$(sed -nE '/^New, TLSv/ { s/^New, TLSv[^,]+, Cipher is ([^[:space:]]+).*/\1/p; q; }' <<<"$out")
    group=$(sed -nE '/^(Server|Peer) Temp Key:/ { s/^(Server|Peer) Temp Key: (ECDH, )?([^,]+), [0-9]+ bits.*/\3/p; q; }' <<<"$out")
    echo "ACCEPTED (${cipher:-unknown} / ${group:-none})"
  else
    echo "REFUSED"
  fi
}

check_cert_load() {
  local rootfs="$1"
  local cert_name="$2"
  if start_chroot_envoy "$rootfs" "$cert_name" 0; then
    local probe
    probe=$(probe_sclient)
    stop_envoy
    if [[ "$probe" == ACCEPTED* ]]; then
      echo "LOADED"
    else
      echo "LOADED_HANDSHAKE_${probe}"
    fi
  else
    local err
    err=$(extract_envoy_error)
    echo "REJECTED: $err"
  fi
}

summarize_providers() {
  awk '
    /^  [a-zA-Z0-9_-]+$/ { id = $1 }
    /^    version: / { ver = $2 }
    /^    status: / {
      item = id " " ver " (" $2 ")"
      out = (out ? out ", " item : item)
    }
    END { print (out ? out : "none") }
  '
}

escape_md() {
  local s="$1"
  s="${s//$'\n'/ }"
  s="${s//|/\\|}"
  echo "$s"
}

declare -A RESULTS

record_result() {
  local image_id="$1"
  local mode="$2"
  local case_id="$3"
  local val="$4"
  RESULTS["${image_id}|${mode}|${case_id}"]="$val"
  echo "RESULT|${ARCH}|${image_id}|${mode}|${case_id}|${val}"
}

record_probe() {
  local image_id="$1" mode="$2" case_id="$3" val
  shift 3
  val=$(probe_sclient "$@")
  record_result "$image_id" "$mode" "$case_id" "$val"
}

record_cert_load() {
  local image_id="$1" mode="$2" case_id="$3" rootfs="$4" cert_name="$5" val
  val=$(check_cert_load "$rootfs" "$cert_name")
  record_result "$image_id" "$mode" "$case_id" "$val"
}

run_mode_checks() {
  local image_id="$1"
  local kind="$2"
  local rootfs="$3"
  local mode="$4"

  if ! start_chroot_envoy "$rootfs" "ecdsa-p256" 0; then
    echo "Harness error: ECDSA P-256 listener failed to start for ${image_id} (${mode})" >&2
    cat "$WORKDIR/envoy.log" >&2
    exit 1
  fi

  record_probe "$image_id" "$mode" "tls13-x25519" -tls1_3 -groups X25519
  record_probe "$image_id" "$mode" "tls13-p256" -tls1_3 -groups P-256
  record_probe "$image_id" "$mode" "tls13-chacha20" -tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256
  record_probe "$image_id" "$mode" "tls13-aes128gcm" -tls1_3 -ciphersuites TLS_AES_128_GCM_SHA256
  record_probe "$image_id" "$mode" "tls12-chacha20" -tls1_2 -cipher ECDHE-ECDSA-CHACHA20-POLY1305
  record_probe "$image_id" "$mode" "tls12-aes128gcm" -tls1_2 -cipher ECDHE-ECDSA-AES128-GCM-SHA256
  stop_envoy

  record_cert_load "$image_id" "$mode" "cert-rsa2048" "$rootfs" "rsa-2048"
  record_cert_load "$image_id" "$mode" "cert-rsa2560" "$rootfs" "rsa-2560"
  record_cert_load "$image_id" "$mode" "cert-ed25519" "$rootfs" "ed25519"

  if [[ "$kind" == "opt1" ]]; then
    if ! start_chroot_envoy "$rootfs" "ecdsa-p256" 1; then
      echo "Harness error: FIPS_202205 listener failed to start for ${image_id} (${mode})" >&2
      cat "$WORKDIR/envoy.log" >&2
      exit 1
    fi
    record_probe "$image_id" "$mode" "tls13-x25519-policy" -tls1_3 -groups X25519
    record_probe "$image_id" "$mode" "tls13-chacha20-policy" -tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256
    stop_envoy
  fi

  if [[ "$kind" == "opt2" ]]; then
    local priv_prov sys_prov
    priv_prov=$(chroot "$rootfs" /usr/lib/cilium-envoy/openssl/bin/openssl list -providers)
    echo "--- ${image_id} (${mode}) private openssl providers ---"
    echo "$priv_prov"
    record_result "$image_id" "$mode" "providers-private" "$(summarize_providers <<<"$priv_prov")"

    sys_prov=$(chroot "$rootfs" openssl list -providers)
    echo "--- ${image_id} (${mode}) system openssl providers ---"
    echo "$sys_prov"
    record_result "$image_id" "$mode" "providers-system" "$(summarize_providers <<<"$sys_prov")"
  elif [[ "$kind" == "opt2b" ]]; then
    local sys_prov
    sys_prov=$(chroot "$rootfs" openssl list -providers)
    echo "--- ${image_id} (${mode}) system openssl providers ---"
    echo "$sys_prov"
    record_result "$image_id" "$mode" "providers-system" "$(summarize_providers <<<"$sys_prov")"
  fi

  if [[ "$kind" == "opt2" || "$kind" == "opt2b" ]]; then
    local agent_out agent_rc first_line
    set +e
    agent_out=$(chroot "$rootfs" env GOFIPS=1 /usr/bin/cilium-agent --version 2>&1)
    agent_rc=$?
    set -e
    first_line=$(awk 'NF { print; exit }' <<<"$agent_out")
    if (( agent_rc == 0 )); then
      record_result "$image_id" "$mode" "gofips-agent" "OK: ${first_line}"
    else
      record_result "$image_id" "$mode" "gofips-agent" "EXIT ${agent_rc}: ${first_line}"
    fi
  fi
}

export_image_rootfs() {
  local image_ref="$1"
  local rootfs="$2"
  echo "Pulling ${image_ref}..."
  retry_cmd 3 docker pull -q "$image_ref" >/dev/null
  mkdir -p "$rootfs"
  local cid
  cid=$(docker create "$image_ref" /bin/true)
  docker export "$cid" | tar -xf - -C "$rootfs"
  docker rm -f "$cid" >/dev/null
}

run_opt2b_apt() {
  local cid="$1"
  docker rm -f "$cid" >/dev/null 2>&1 || true
  docker run --name "$cid" ubuntu:26.04 bash -ec \
    'apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openssl libatomic1'
}

build_opt2b_rootfs() {
  local opt2_stage="$1"
  local rootfs="$2"
  echo "Preparing ubuntu:26.04 rootfs for Option 2B..."
  retry_cmd 3 docker pull -q ubuntu:26.04 >/dev/null

  local cid="ku6946-opt2b-$$"
  # Retry package installation across transient archive mirror errors.
  retry_cmd 3 run_opt2b_apt "$cid"
  mkdir -p "$rootfs"
  docker export "$cid" | tar -xf - -C "$rootfs"
  docker rm -f "$cid" >/dev/null

  cp -a "$opt2_stage/cilium-envoy" "$rootfs/usr/bin/cilium-envoy"
  cp -a "$opt2_stage/cilium-agent" "$rootfs/usr/bin/cilium-agent"
  mkdir -p "$rootfs/usr/lib/${TRIPLET}/ossl-modules"
  cp -a "$opt2_stage/fips.so" "$rootfs/usr/lib/${TRIPLET}/ossl-modules/fips.so"
}

mount_base_chroot() {
  local rootfs="$1"
  mkdir -p "$rootfs/proc" "$rootfs/dev"
  mount -t proc proc "$rootfs/proc"
  # Keep /dev slave-mounted so recursive unmount cannot strip host /dev submounts.
  mount --rbind /dev "$rootfs/dev"
  mount --make-rslave "$rootfs/dev"
}

append_image_summary() {
  local image_id="$1"
  local image_desc="$2"
  local kind="$3"
  local envoy_ver="$4"

  {
    echo "### ${image_id} (${ARCH})"
    echo ""
    echo "- Source: \`${image_desc}\`"
    echo "- Envoy: \`${envoy_ver}\`"
    echo ""
    echo "| Check | nofips | fips |"
    echo "| --- | --- | --- |"

    local cases=(
      "tls13-x25519:TLS1.3 groups X25519 only"
      "tls13-p256:TLS1.3 groups P-256 only"
      "tls13-chacha20:TLS1.3 TLS_CHACHA20_POLY1305_SHA256 only"
      "tls13-aes128gcm:TLS1.3 TLS_AES_128_GCM_SHA256 only"
      "tls12-chacha20:TLS1.2 ECDHE-ECDSA-CHACHA20-POLY1305"
      "tls12-aes128gcm:TLS1.2 ECDHE-ECDSA-AES128-GCM-SHA256"
      "cert-rsa2048:Cert load RSA-2048"
      "cert-rsa2560:Cert load RSA-2560"
      "cert-ed25519:Cert load Ed25519"
    )
    if [[ "$kind" == "opt1" ]]; then
      cases+=(
        "tls13-x25519-policy:TLS1.3 X25519 only (FIPS_202205)"
        "tls13-chacha20-policy:TLS1.3 ChaCha20 only (FIPS_202205)"
      )
    elif [[ "$kind" == "opt2" ]]; then
      cases+=(
        "providers-private:Private OpenSSL providers"
        "providers-system:System OpenSSL providers"
        "gofips-agent:GOFIPS=1 cilium-agent --version"
      )
    elif [[ "$kind" == "opt2b" ]]; then
      cases+=(
        "providers-system:System OpenSSL providers"
        "gofips-agent:GOFIPS=1 cilium-agent --version"
      )
    fi

    local entry key label v_nofips v_fips
    for entry in "${cases[@]}"; do
      key="${entry%%:*}"
      label="${entry#*:}"
      v_nofips=$(escape_md "${RESULTS["${image_id}|nofips|${key}"]:-n/a}")
      v_fips=$(escape_md "${RESULTS["${image_id}|fips|${key}"]:-n/a}")
      echo "| ${label} | ${v_nofips} | ${v_fips} |"
    done
    echo ""
  } >>"$SUMMARY_FILE"
}

run_local_smoke() {
  local image_ref="$1"
  generate_certs "$WORKDIR/certs"
  write_envoy_config "$WORKDIR/envoy.yaml" "0.0.0.0" "/work/certs/ecdsa-p256.crt" "/work/certs/ecdsa-p256.key" 0
  chmod 644 "$WORKDIR/envoy.yaml"

  ACTIVE_SMOKE_CID=$(docker run -d --rm -p "127.0.0.1:${PORT}:${PORT}" -v "$WORKDIR:/work:ro" \
    --entrypoint /usr/bin/cilium-envoy "$image_ref" \
    -c /work/envoy.yaml --concurrency 1 --base-id "$BASE_ID")

  local i
  for (( i = 0; i < 50; i++ )); do
    if grep -q "starting main dispatch loop" < <(docker logs "$ACTIVE_SMOKE_CID" 2>&1); then
      break
    fi
    sleep 0.1
  done

  local res
  res=$(probe_sclient -tls1_3 -groups X25519); echo "Smoke X25519: $res"
  res=$(probe_sclient -tls1_3 -groups P-256); echo "Smoke P-256: $res"
  res=$(probe_sclient -tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256); echo "Smoke ChaCha20: $res"
  res=$(probe_sclient -tls1_3 -ciphersuites TLS_AES_128_GCM_SHA256); echo "Smoke AES128: $res"
  res=$(probe_sclient -tls1_2 -cipher ECDHE-ECDSA-CHACHA20-POLY1305); echo "Smoke TLS1.2 ChaCha20: $res"
  res=$(probe_sclient -tls1_2 -cipher ECDHE-ECDSA-AES128-GCM-SHA256); echo "Smoke TLS1.2 AES128: $res"
  stop_envoy
}

if [[ -n "$LOCAL_SMOKE_IMAGE" ]]; then
  run_local_smoke "$LOCAL_SMOKE_IMAGE"
  exit 0
fi

if [[ $EUID -ne 0 ]]; then
  echo "Harness error: chroot mode requires root (run with sudo)" >&2
  exit 1
fi

HOST_FIPS="0"
if [[ -f /proc/sys/crypto/fips_enabled ]]; then
  HOST_FIPS=$(tr -d '[:space:]' </proc/sys/crypto/fips_enabled)
fi
if [[ "$HOST_FIPS" == "1" ]]; then
  echo "Harness error: expected a non-FIPS host kernel for nofips baseline, got fips_enabled=1" >&2
  exit 1
fi

generate_certs "$WORKDIR/certs"
FAKE_PROCSYS="$WORKDIR/fake-procsys"
mkdir -p "$FAKE_PROCSYS/crypto"
printf '1\n' >"$FAKE_PROCSYS/crypto/fips_enabled"

OPT2_STAGE="$WORKDIR/opt2-stage"
mkdir -p "$OPT2_STAGE"

{
  echo "## KU-6946 Envoy TLS/FIPS Checks (${ARCH})"
  echo ""
  echo "- Host kernel: \`$(uname -sr)\` (\`$(uname -m)\`), host \`fips_enabled=${HOST_FIPS}\`"
  echo "- Host OpenSSL: \`$(openssl version)\`"
  echo ""
} >>"$SUMMARY_FILE"

IMAGES=(
  "baseline-1.19.4-ck1|baseline|ghcr.io/canonical/cilium:1.19.4-ck1"
  "opt1-1.17.9|opt1|ghcr.io/canonical/cilium:784cdabf4f64dfb8ce0cc483520ae4ac268f6d8da8ce74ee31e9b5baf722751b-${ARCH}"
  "opt1-1.18.4|opt1|ghcr.io/canonical/cilium:232bc0ac0f52c7b99234b3ae6796cb39a9111eb8233a002d52b89d0a2c4cc351-${ARCH}"
  "opt1-1.19.4|opt1|ghcr.io/canonical/cilium:573485ab7567dfce88f48011ca87e09512c93bdfab9ad954e5a62774b8cfc736-${ARCH}"
  "opt2-1.20.5|opt2|ghcr.io/canonical/cilium:8b2fda05c432e6e0494ae38993ac24560798c1539f74d7511efe9cdc90eb576b-${ARCH}"
  "opt2b-ubuntu26.04|opt2b|ubuntu:26.04 + 1.20.5 cilium-envoy/cilium-agent/fips.so"
)

for spec in "${IMAGES[@]}"; do
  IFS='|' read -r image_id kind image_ref <<<"$spec"
  echo "::group::${ARCH} ${image_id}"
  ACTIVE_ROOTFS="$WORKDIR/rootfs-${image_id}"

  if [[ "$kind" == "opt2b" ]]; then
    build_opt2b_rootfs "$OPT2_STAGE" "$ACTIVE_ROOTFS"
  else
    export_image_rootfs "$image_ref" "$ACTIVE_ROOTFS"
  fi

  if [[ "$kind" == "opt2" ]]; then
    cp -a "$ACTIVE_ROOTFS/usr/bin/cilium-envoy" "$OPT2_STAGE/cilium-envoy"
    cp -a "$ACTIVE_ROOTFS/usr/bin/cilium-agent" "$OPT2_STAGE/cilium-agent"
    cp -a "$ACTIVE_ROOTFS/usr/lib/${TRIPLET}/ossl-modules/fips.so" "$OPT2_STAGE/fips.so"
  fi

  mount_base_chroot "$ACTIVE_ROOTFS"

  envoy_ver=$(chroot "$ACTIVE_ROOTFS" /usr/bin/cilium-envoy --version | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')
  echo "Envoy version: ${envoy_ver}"
  record_result "$image_id" "meta" "envoy-version" "$envoy_ver"

  run_mode_checks "$image_id" "$kind" "$ACTIVE_ROOTFS" "nofips"

  mount --bind "$FAKE_PROCSYS" "$ACTIVE_ROOTFS/proc/sys"
  run_mode_checks "$image_id" "$kind" "$ACTIVE_ROOTFS" "fips"

  unmount_rootfs "$ACTIVE_ROOTFS"
  if mountpoint -q "$ACTIVE_ROOTFS/dev" 2>/dev/null || mountpoint -q "$ACTIVE_ROOTFS/proc" 2>/dev/null; then
    echo "Harness error: mounts still active under ${ACTIVE_ROOTFS}" >&2
    exit 1
  fi
  rm -rf "$ACTIVE_ROOTFS"
  ACTIVE_ROOTFS=""

  if [[ "$kind" != "opt2b" ]]; then
    docker rmi "$image_ref" >/dev/null 2>&1 || true
  fi

  append_image_summary "$image_id" "$image_ref" "$kind" "$envoy_ver"
  echo "::endgroup::"
done

cat "$SUMMARY_FILE"
