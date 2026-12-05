#!/usr/bin/env bash
# verify.sh -- end-to-end check of the consolidated kit.
#
# What this CANNOT check: the Docker build (no docker in this sandbox) and the
# real GPU boot. Everything else -- Caddy routing, auth, the panel API, the
# prefix injection, the SDL structure and credential rendering -- is exercised
# for real against the actual files in this directory.
set -uo pipefail
cd "$(dirname "$0")"

PASS=0; FAIL=0; SKIP=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }
skip(){ printf '  \033[33mSKIP\033[0m %s\n' "$1"; SKIP=$((SKIP+1)); }
check(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
# A check that needs an optional tool. If the tool is missing, that is NOT a
# failure of the code under test -- it is an absent test runner. Report SKIP
# so the summary stays honest instead of crying wolf.
checkopt(){ if [ -x "$3" ] || command -v "$3" >/dev/null 2>&1; then
               if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi
             else skip "$1 (needs $3)"; fi; }
section(){ printf '\n\033[1m%s\033[0m\n' "$1"; }

# Test-runner tooling lives outside pi's config dir. It used to sit in
# ~/.pi/agent/tools/, but pi treats any unrecognised file there as a legacy
# "custom tool" and warns on every boot. The directory is dead in pi >=1.x
# (getToolsDir() has no readers; managed binaries moved to ~/.pi/agent/bin),
# so the binaries were relocated and nothing in pi is involved.
CADDY="${CADDY:-$HOME/.local/opt/toolchain/caddy}"
PY="${PY:-$HOME/.local/opt/toolchain/venv/bin/python}"
HADOLINT="${HADOLINT:-$HOME/.local/opt/toolchain/hadolint}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# A random high port, not a fixed one: a hardcoded port makes two concurrent
# verify.sh runs collide, and the loser fails on a bind error that has
# nothing to do with the code under test.
PORT="${PORT:-$(( 20000 + RANDOM % 20000 ))}"
# The upstream servers need their own dynamic ports for the same reason, and
# the Caddyfile below is rewritten to point at them.
UP_NEO_PORT="${UP_NEO_PORT:-$(( PORT + 1 ))}"
UP_FB_PORT="${UP_FB_PORT:-$(( PORT + 2 ))}"
UP_PANEL_PORT="${UP_PANEL_PORT:-$(( PORT + 3 ))}"

# The Python used for the SDL checks needs PyYAML. If it is not there, fall
# back to the system python; if that has no yaml either, those checks SKIP
# rather than FAIL.
if ! $PY -c "import yaml" >/dev/null 2>&1; then
  if command -v python3 >/dev/null 2>&1 && python3 -c "import yaml" >/dev/null 2>&1; then
    PY="$(command -v python3)"
  else
    PY=""
  fi
fi

section "1. static checks"
check "entrypoint.sh is valid bash"    "bash -n entrypoint.sh"
check "build.sh is valid bash"         "bash -n build.sh"
check "deploy-test.sh is valid bash"   "bash -n deploy-test.sh"
check "download_panel.py parses"       "${PY:-python3} -c \"import ast;ast.parse(open('download_panel.py').read())\""
checkopt "Dockerfile lints clean"      "$HADOLINT Dockerfile" "$HADOLINT"
check "no leftover /opt/akash/imageGenAkash.sh refs" "! grep -q '/opt/akash/imageGenAkash.sh' entrypoint.sh sdl/*.yaml"

section "2. Dockerfile integrity"
check "pinned Forge-Neo repo"          "grep -q 'Haoming02/sd-webui-forge-classic' Dockerfile"
check "pinned to branch neo"           "grep -q 'branch \${FORGE_REF}' Dockerfile"
check "FORGE_REF defaults to neo"      "grep -q 'ARG FORGE_REF=neo' Dockerfile"
check "torch is version-pinned"        "grep -q 'torch==2.9.1+cu128' Dockerfile"
check "torchvision is version-pinned"  "grep -q 'torchvision==0.24.1+cu128' Dockerfile"
check "cuda base is 12.8"              "grep -q 'ARG CUDA_VERSION=12.8.1' Dockerfile"
check "arch list covers 3060 (8.6)"    "grep -q '8.6' Dockerfile"
check "pipefail set before curl|tar"   "grep -q 'pipefail' Dockerfile"
check "no insecure extension flag"     "! grep -qE '^\s*--enable-insecure-extension-access' entrypoint.sh"
check "insecure flag is opt-in only"   "grep -q 'ENABLE_EXT_TAB' entrypoint.sh"
check "uvicorn pinned (panel needs it)" "grep -q 'uvicorn' Dockerfile"
check "gradio pinned"                  "grep -q 'gradio==4.40.0' Dockerfile"
check "xformers deliberately absent"   "! grep -qE '^\s*(RUN|pip install).*xformers' Dockerfile"

section "2b. base image / python version (the Pillow>=3.11 trap)"
check "base is ubuntu24.04"            "grep -q 'runtime-ubuntu24.04' Dockerfile"
check "not ubuntu22.04"                "! grep -q 'ubuntu22.04' Dockerfile"
check "no ComfyUI ARG"                 "! grep -qE '^\s*(ARG|RUN).*WITH_COMFYUI' Dockerfile"
check "no llama ARG"                   "! grep -qE '^\s*(ARG|RUN).*WITH_LLAMA' Dockerfile"
check "no comfy clone"                 "! grep -qE '^\s*RUN.*comfyanonymous' Dockerfile"
check "no llama clone"                 "! grep -qE '^\s*RUN.*ggml-org' Dockerfile"
check "no cmake/build-essential"       "! grep -qE '^\s*RUN.*(cmake|build-essential)' Dockerfile"
check "gradio installed BEFORE reqs"   "test \$(grep -n 'pip install \"gradio==' Dockerfile | head -1 | cut -d: -f1) -lt \$(grep -n 'install -r /opt/forge/requirements.txt' Dockerfile | head -1 | cut -d: -f1)"
check "entrypoint asserts py>=3.11"    "grep -q 'sys.version_info >= (3,11)' entrypoint.sh"
check "skip python version warning"    "grep -q 'skip-python-version-check' entrypoint.sh"

section "3. entrypoint wiring"
check "panel started"                  "grep -q 'download_panel.py' entrypoint.sh"
check "panel on loopback"              "grep -q 'host 127.0.0.1' entrypoint.sh"
check "panel has a quota"              "grep -q 'PANEL_QUOTA_GB' entrypoint.sh"
check "api-auth passed to Neo"         "grep -q 'api-auth' entrypoint.sh"
check "gradio-auth passed to Neo"      "grep -q 'gradio-auth' entrypoint.sh"
check "refuses boot without creds"     "grep -q 'Refusing to start an unauthenticated UI' entrypoint.sh"
check "rejects ':' in credentials"     "grep -q 'contain' entrypoint.sh"
check "filebrowser started"            "grep -qi 'filebrowser' entrypoint.sh"
check "caddy started"                  "grep -q 'CADDY_BIN\" run --config' entrypoint.sh"

section "3b. SSH (key-only)"
check "openssh-server in the image"    "grep -q 'openssh-server' Dockerfile"
check "ssh-keygen available"           "grep -q 'openssh-client' Dockerfile"
check "MODE=ssh is a real mode"        "grep -q 'ssh)' entrypoint.sh"
check "unknown MODE is fatal"          "grep -q 'MODE must be tunnel, direct or ssh' entrypoint.sh"
check "sshd started"                   "grep -q 'SSHD_BIN\" -D -e' entrypoint.sh"
check "authorized_keys written"        "grep -q '/root/.ssh/authorized_keys' entrypoint.sh"
check "key validated before start"     "grep -q 'SSHKEYGEN\" -l -f /root/.ssh/authorized_keys' entrypoint.sh"
check "host keys made at boot"         "grep -q 'SSHKEYGEN\" -A' entrypoint.sh"
check "password auth disabled"         "grep -q 'PasswordAuthentication no' entrypoint.sh"
check "root limited to key login"      "grep -q 'PermitRootLogin prohibit-password' entrypoint.sh"
check "publickey is the only method"   "grep -q 'AuthenticationMethods publickey' entrypoint.sh"
check "no SSH password anywhere"       "! grep -qiE 'SSH_PASS' entrypoint.sh sdl/forge-t4-ssh.yaml"
check "privsep dir created"            "grep -q '/run/sshd' entrypoint.sh"
check "effective config asserted"      "grep -q 'SSHD_BIN\" -T' entrypoint.sh"
check "sshd invoked by absolute path"  "! grep -qE '^[[:space:]]*sshd -' entrypoint.sh"
check "ssh-keygen by absolute path"    "! grep -qE '^[[:space:]]*ssh-keygen ' entrypoint.sh"
check "sshd readiness is polled"       "grep -q '/dev/tcp/127.0.0.1' entrypoint.sh"
check "sshd restarted if it dies"      "grep -q 'sshd died' entrypoint.sh"
check "caddy bind is configurable"      "grep -q 'CADDY_BIND' Caddyfile"
check "ssh mode binds caddy to loopback" "grep -q 'CADDY_BIND=\"127.0.0.1\"' entrypoint.sh"
check "ssh sdl publishes no 8080"      "! grep -qE '^\s+- port: 8080' sdl/forge-t4-ssh.yaml"

# The drop-in is the one thing that cannot be checked by grepping: a typo in
# it makes sshd refuse to start, and the lease bills without a way in. sshd
# is used here as a real parser -- `sshd -t` validates, `sshd -T` prints the
# effective config, which is the only way to prove the drop-in was actually
# included and that password auth really is off.
if ! command -v sshd >/dev/null 2>&1; then
  skip "sshd drop-in validity + effective config (needs sshd)"
else
  SSHD_W="$WORK/sshd"; mkdir -p "$SSHD_W"
  # Pull the heredoc body out of the entrypoint: the drop-in is generated at
  # boot, so this is the only copy of it that can be tested.
  awk "/<<.SSHD_CONF./,/^SSHD_CONF\$/" entrypoint.sh | sed '1d;$d' > "$SSHD_W/99-akash-sshd.conf"
  # The entrypoint echoes "Port $SSH_PORT" ahead of the heredoc; reproduce it.
  { echo "Port 22"; cat "$SSHD_W/99-akash-sshd.conf"; } > "$SSHD_W/tmp" \
    && mv "$SSHD_W/tmp" "$SSHD_W/99-akash-sshd.conf"
  ssh-keygen -q -t ed25519 -f "$SSHD_W/hostkey" -N '' 2>/dev/null
  printf 'HostKey %s\nInclude %s\n' "$SSHD_W/hostkey" "$SSHD_W/99-akash-sshd.conf" > "$SSHD_W/main"
  if sshd -t -f "$SSHD_W/main" 2>"$SSHD_W/err"; then
    ok "generated sshd drop-in is a valid sshd config"
  else
    bad "generated sshd drop-in is invalid: $(head -2 "$SSHD_W/err" | tr '\n' ' ')"
  fi
  EFF="$(sshd -T -f "$SSHD_W/main" 2>/dev/null || true)"
  echo "$EFF" | grep -qi '^passwordauthentication no$' \
    && ok "effective config: password authentication is off" || bad "password auth not disabled"
  echo "$EFF" | grep -qiE '^permitrootlogin (without-password|prohibit-password)$' \
    && ok "effective config: root login is key-only" || bad "root login not key-only"
  echo "$EFF" | grep -qi '^authenticationmethods publickey$' \
    && ok "effective config: publickey is the only auth method" || bad "auth methods not key-only"
  echo "$EFF" | grep -qi '^allowtcpforwarding yes$' \
    && ok "effective config: TCP forwarding allowed (ssh -L)" || bad "port forwarding disabled"
  echo "$EFF" | grep -qi '^kbdinteractiveauthentication no$' \
    && ok "effective config: keyboard-interactive auth is off" || bad "kbd-interactive not disabled"

  # Now run the ENTRYPOINT's own assertions against the real effective
  # config. Extracting them from entrypoint.sh rather than retyping them is
  # the whole point: a test of a copy proves nothing about the shipped logic.
  #
  # This is the check that caught `case` matching lowercase patterns against
  # sshd's capitalised output ("PasswordAuthentication no") -- a mismatch
  # that never fires, so every SSH-mode container would have refused to
  # start sshd and crash-looped on its very first boot.
  ENTRYPOINT_DIED=""
  die() { ENTRYPOINT_DIED="$1"; }
  EFFECTIVE="$EFF"
  ASSERT_BLOCK="$(awk '/EFFECTIVE_LC=/{f=1} f{print} f&&/^[[:space:]]*esac$/{c++; if(c==2) exit}' entrypoint.sh)"
  unset -f die
  if [ -z "$ASSERT_BLOCK" ]; then
    bad "could not extract the entrypoint's sshd assertions -- the test cannot vouch for them"
  else
    eval "$ASSERT_BLOCK"
    if [ -z "$ENTRYPOINT_DIED" ]; then
      ok "entrypoint's own sshd assertions accept the real effective config"
    else
      bad "entrypoint would refuse to start sshd: $ENTRYPOINT_DIED"
    fi
  fi
fi

# The key the SDL ships is the key you have to log in with. If it drifts from
# ~/.ssh/id_ed25519.pub, the lease boots, the port opens, and every login is
# refused -- which looks exactly like a broken sshd.
SSHKEY="$(sed -n 's/^[[:space:]]*- SSH_PUBKEY=//p' sdl/forge-t4-ssh.yaml | head -1)"
if [ -z "$SSHKEY" ]; then
  bad "the ssh sdl has no SSH_PUBKEY"
elif printf '%s\n' "$SSHKEY" | ssh-keygen -l -f /dev/stdin >/dev/null 2>&1; then
  ok "the shipped SSH_PUBKEY passes ssh-keygen -l"
else
  bad "the shipped SSH_PUBKEY is rejected by ssh-keygen"
fi
if [ -f "$HOME/.ssh/id_ed25519.pub" ]; then
  LOCALKEY="$(cat "$HOME/.ssh/id_ed25519.pub")"
  if [ "$SSHKEY" = "$LOCALKEY" ]; then
    ok "the shipped pubkey matches ~/.ssh/id_ed25519.pub"
  else
    bad "the shipped pubkey does NOT match ~/.ssh/id_ed25519.pub -- you will not be able to log in"
  fi
else
  skip "shipped pubkey vs local key (no ~/.ssh/id_ed25519.pub)"
fi

section "4. SDL structure"
if [ -z "$PY" ]; then
  skip "SDL structure checks (needs PyYAML)"
else
for sdl in sdl/forge-3060.yaml sdl/forge-3060-tunnel.yaml sdl/forge-t4-ssh.yaml; do
  $PY - "$sdl" <<'PY' && ok "$sdl parses + has global endpoint + tagged image" || bad "$sdl structure"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
s = d['services']['ui']
assert ':' in s['image'] and not s['image'].endswith(':latest'), 'image not pinned'
assert any(e['to'][0].get('global') for e in s['expose']), 'no global service'
assert d['profiles']['placement']['akash']['pricing']['ui']['denom'] == 'uact'
assert s['args'][0].strip() == 'exec /usr/local/bin/entrypoint.sh', 'wrong entrypoint'
PY
done

# The SSH SDL gets its own checks: every one of them is a way the deployment
# can be accepted on-chain and then still be unusable (no way in, or a way in
# that the world can use).
$PY - sdl/forge-t4-ssh.yaml <<'PY' && ok "ssh sdl: ssh-only, key-only, trial-pinned" || bad "ssh sdl structure"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
s = d['services']['ui']
env = dict(e.split('=', 1) for e in s['env'])
assert env.get('MODE') == 'ssh', 'MODE must be ssh'
ex = s['expose']
assert len(ex) == 1, 'expected exactly one expose, got %d' % len(ex)
e = ex[0]
assert e['port'] == 22, 'port must be 22'
assert e.get('proto') == 'tcp', 'proto must be tcp'
assert e['to'][0].get('global') is True, 'must be a global endpoint'
assert 'http_options' not in e, 'http_options is HTTP-only and invalid on a tcp expose'
assert env.get('SSH_PORT') == '22', 'SSH_PORT must match the exposed port'
pub = env.get('SSH_PUBKEY', '')
assert pub.startswith(('ssh-ed25519', 'ssh-rsa')), 'SSH_PUBKEY must be a public key'
assert 'PRIVATE KEY' not in pub, 'a private key in a public manifest would be world-readable'
g = d['profiles']['compute']['ui']['resources']['gpu']['attributes']['vendor']['nvidia']
assert [x['model'] for x in g] == ['t4'], 'the trial card is a t4'
assert d['profiles']['placement']['akash']['attributes'].get('console/trials') == 'true', 'trial attribute missing'
assert d['profiles']['placement']['akash']['pricing']['ui']['amount'] == 500, 'ceiling changed'
PY
fi

section "5. credential rendering"
set -a; . ./secrets.env; set +a
if [ -z "$PY" ]; then
  skip "credential rendering checks (needs PyYAML)"
else
for sdl in sdl/forge-3060.yaml sdl/forge-3060-tunnel.yaml sdl/forge-t4-ssh.yaml; do
  RENDERED="$WORK/r.yaml"
  SDL="$sdl" NEO_USER="$NEO_USER" NEO_PASS="$NEO_PASS" FB_USER="$FB_USER" FB_PASS="$FB_PASS" \
  PROXY_USER="$PROXY_USER" PROXY_PASS="$PROXY_PASS" $PY - "$RENDERED" <<'PY'
import os, re, sys, yaml
src, out = os.environ['SDL'], sys.argv[1]
keys = ['NEO_USER','NEO_PASS','FB_USER','FB_PASS','PROXY_USER','PROXY_PASS']
text = open(src).read()
for k in keys:
    text = re.sub(rf"^(\s*-\s*{k}=).*$", lambda m: m.group(1)+os.environ[k], text, flags=re.M)
assert 'CHANGEME' not in text, 'placeholder left'
open(out,'w').write(text)
d = yaml.safe_load(open(out))
env = d['services']['ui']['env']
for k in keys:
    assert any(e.startswith(k+'=') and e.split('=',1)[1]==os.environ[k] for e in env), k
PY
  [ $? -eq 0 ] && ok "$sdl renders credentials, no CHANGEME left, still valid YAML" \
               || bad "$sdl credential rendering"
done
fi

section "6. live stack (caddy + panel + fake neo + fake filebrowser)"
if [ ! -x "$CADDY" ]; then
  skip "live stack test (needs caddy at $CADDY)"
elif [ -z "$PY" ]; then
  skip "live stack test (needs PyYAML for the fake servers)"
else
  # fake neo + filebrowser
  NEO_PORT="$UP_NEO_PORT" FB_PORT="$UP_FB_PORT" $PY - <<'PY' &
import http.server, os, socketserver, threading, time
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        s.send_response(200); s.end_headers()
        s.wfile.write(('NEO:'+s.path).encode())
    def log_message(*a): pass
class F(H):
    def do_GET(s):
        s.send_response(200); s.end_headers()
        s.wfile.write(('FB:'+s.path).encode())
socketserver.TCPServer.allow_reuse_address = True
for port, cls in ((int(os.environ['NEO_PORT']),H),(int(os.environ['FB_PORT']),F)):
    srv = socketserver.TCPServer(('127.0.0.1',port), cls)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
time.sleep(120)
PY
  FAKE=$!
  # real panel
  $PY download_panel.py --models /dev/stdin --dest "$WORK/models" --port "$UP_PANEL_PORT" \
      --quota-gb 28 > "$WORK/panel.log" 2>&1 <<'JSON' &
{"TEST":[{"name":"TestLora","url":"https://example.invalid/x.safetensors","path":"Lora/TestLora.safetensors","size":1024}]}
JSON
  PANEL=$!

  # Wait for each upstream to actually answer instead of sleeping a fixed
  # amount. A fixed sleep is a coin flip when two verify.sh runs overlap: the
  # loser sees Caddy proxying to a socket that is not up yet and reports it as
  # a broken panel.
  wait_http() {  # $1 = port
    for _ in $(seq 1 60); do
      # The colon matters: "http://127.0.0.1/$1/" is host 127.0.0.1 on port
      # 80 with /21365/ as the PATH, not a request to port 21365.
      #
      # No -f: Caddy answers 401 without credentials, and that 401 is exactly
      # the proof we want -- the socket is live and serving. -f would turn it
      # into a failure and we would wait forever for a 200 we cannot get.
      # --noproxy '*' so an http_proxy in the environment cannot hijack it.
      curl -sS -o /dev/null --max-time 3 --noproxy '*' "http://127.0.0.1:$1/" 2>/dev/null && return 0
      sleep 0.5
    done
    return 1
  }
  wait_http "$UP_NEO_PORT"   || bad "fake neo never came up on $UP_NEO_PORT"
  wait_http "$UP_FB_PORT"    || bad "fake filebrowser never came up on $UP_FB_PORT"
  wait_http "$UP_PANEL_PORT" || bad "panel never came up on $UP_PANEL_PORT"

  HASH=$($CADDY hash-password --plaintext 'verify-pw-1')
  # Rewrite the listen port AND every upstream to the dynamic ones, so two
  # concurrent verify.sh runs never fight over the same sockets.
  sed -e "s/:8080/:$PORT/" \
      -e "s/127\.0\.0\.1:8188/127.0.0.1:$UP_NEO_PORT/g" \
      -e "s/127\.0\.0\.1:7860/127.0.0.1:$UP_FB_PORT/g" \
      -e "s/127\.0\.0\.1:7861/127.0.0.1:$UP_PANEL_PORT/g" \
      Caddyfile > "$WORK/Caddyfile"
  PROXY_USER=verifier PROXY_PASS_HASH="$HASH" $CADDY run --config "$WORK/Caddyfile" --adapter caddyfile > "$WORK/caddy.log" 2>&1 &
  CADDY_PID=$!
  # Caddy answers 401 without credentials, which is still a live socket --
  # exactly what we want to wait for.
  wait_http "$PORT" || bad "caddy never came up on $PORT"
  A="-u verifier:verify-pw-1"

  # `curl ... | grep -q pattern` is a trap: grep -q exits at the first match
  # and closes the pipe, curl takes SIGPIPE and dies with 141, and with
  # `set -o pipefail` the whole pipeline is then a failure even though the
  # pattern WAS found. Whether curl gets to finish writing first is a pure
  # race -- which is exactly how this suite used to fail at random. Fetch
  # into a variable, then match on it.
  body() { curl -s --max-time 20 $A "http://127.0.0.1:$PORT$1"; }

  printf '  no auth returns 401      : %s\n' "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/)"
  [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/)" = "401" ] \
    && ok "unauthenticated request is rejected" || bad "auth not enforced"

  [ "$(curl -s -o /dev/null -w '%{http_code}' $A http://127.0.0.1:$PORT/)" = "200" ] \
    && ok "authenticated request accepted" || bad "auth rejects valid creds"

  case "$(body /dl)" in
    *'data-base="/dl"'*) ok "panel page served at /dl with correct prefix" ;;
    *) bad "panel prefix injection" ;;
  esac

  case "$(body /dl/api/categories)" in
    *categories*) ok "panel API reachable via /dl" ;;
    *) bad "panel API via /dl" ;;
  esac

  case "$(body /dl/api/state)" in
    *quota*) ok "panel reports quota" ;;
    *) bad "panel quota missing" ;;
  esac

  case "$(body /)" in
    NEO:*) ok "root routes to Neo" ;;
    *) bad "root routing" ;;
  esac

  case "$(body /files/x)" in
    FB:*) ok "/files routes to FileBrowser" ;;
    *) bad "/files routing" ;;
  esac

  case "$(body /sdapi/v1/x)" in
    NEO:*) ok "/sdapi routes to Neo" ;;
    *) bad "/sdapi routing" ;;
  esac

  kill $CADDY_PID $PANEL $FAKE 2>/dev/null
fi

section "RESULT"
printf '  %d passed, %d failed' "$PASS" "$FAIL"
[ "$SKIP" -gt 0 ] && printf ', %d skipped' "$SKIP"
printf '\n'
[ "$FAIL" -eq 0 ] || exit 1
