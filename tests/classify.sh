#!/usr/bin/env bash
# Tests for `lllm classify`: label-probability aggregation, batch order, the refusal
# rubric, error handling, what its temporary server is started with (CPU by default,
# only a Unix socket in a private directory, cross-origin requests refused, no web UI,
# the API key file when one is set), that the server is stopped even when lllm is killed,
# that the program and its flags never come from the router's HTTP answers, and the same
# for the `lllm bench` quiz server (its command is rebuilt from presets.ini and the
# models folder, and its quiz runs over the socket).
#
# Runs in a throwaway $HOME with a fake llama-server (a small Python HTTP server on
# PATH that answers /health and /v1/chat/completions with canned logprobs), a fake
# `systemctl` and a fake hostile router, so no model is loaded and nothing on the real
# machine is read or changed.
# Run:  tests/classify.sh
set -u
LLLM=${LLLM:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/lllm}
[ -f "$LLLM" ] || { echo "no lllm at $LLLM"; exit 2; }
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
export HOME=$WORK/home XDG_CONFIG_HOME=$WORK/home/.config XDG_CACHE_HOME=$WORK/home/.cache XDG_STATE_HOME=$WORK/home/.local/state
export LLM_MODELS_DIR=$WORK/models LLM_SERVER=http://127.0.0.1:9   # no router answering
export XDG_RUNTIME_DIR=$WORK/run   # where the temporary servers' socket directories go
mkdir -p "$HOME" "$LLM_MODELS_DIR/tiny" "$WORK/stubs" "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"
: > "$LLM_MODELS_DIR/tiny/tiny-Q4_K_M.gguf"
# systemctl: the local-llm unit's ExecStart path is $FAKE_UNIT_BIN when set, else no unit
cat > "$WORK/stubs/systemctl" <<'SH'
#!/bin/sh
[ -n "${FAKE_UNIT_BIN:-}" ] && echo "{ path=$FAKE_UNIT_BIN ; argv[]=$FAKE_UNIT_BIN --host 127.0.0.1 --port 8080 ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }"
exit 0
SH
cat > "$WORK/stubs/llama-server" <<'PY'
#!/usr/bin/env python3
import json, math, os, socketserver, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
host = sys.argv[sys.argv.index("--host") + 1] if "--host" in sys.argv else "127.0.0.1"
open(os.path.expanduser("~/argv.log"), "a").write(f"{sys.argv[0]} " + " ".join(sys.argv[1:]) + "\n")
open(os.path.expanduser("~/pids.log"), "a").write(f"{os.getpid()}\n")
if host.endswith(".sock"):
    open(os.path.expanduser("~/sockdir.log"), "a").write(f"{os.path.dirname(host)} {os.stat(os.path.dirname(host)).st_mode & 0o777:o}\n")
# canned first-token distributions, picked by a marker in the user message
CANNED = {
    "CASE_YESNO": [(" Yes", 0.6), ("yes", 0.2), ("YES", 0.1), ("No", 0.05), ("Maybe", 0.05)],
    "CASE_PREFIX": [("pos", 0.5), ("neg", 0.3), ("ne", 0.15), ("x", 0.05)],   # "ne" is ambiguous: dropped
    "CASE_LOWMASS": [("Sure", 0.9), ("yes", 0.06), ("no", 0.04)],
    "REQUEST:": [("R", 0.7), ("D", 0.2), ("P", 0.06), ("C", 0.04)],
}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _send(self, code, obj):
        b = json.dumps(obj).encode(); self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self): self._send(200, {"status": "ok"})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        open(os.path.expanduser("~/requests.log"), "a").write(json.dumps({"auth": self.headers.get("Authorization"), "body": body}) + "\n")
        user = body["messages"][-1]["content"]
        if "CASE_SLOW" in user:
            time.sleep(30)
        if "CASE_NOLOGPROBS" in user:
            return self._send(200, {"choices": [{"message": {"content": "a"}, "logprobs": None}]})
        if "ANSWER: <number>" in user:   # a bench quiz question
            return self._send(200, {"choices": [{"message": {"content": "ANSWER: 15"}}], "timings": {"predicted_n": 7}})
        dist = next((v for k, v in CANNED.items() if k in user), [("a", 1.0)])
        top = [{"token": t, "logprob": math.log(p)} for t, p in dist]
        self._send(200, {"choices": [{"message": {"content": dist[0][0]}, "logprobs": {"content": [{"token": dist[0][0], "top_logprobs": top}]}}]})
if host.endswith(".sock"):
    class U(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
        daemon_threads = True
    class UH(H):
        def address_string(self): return "unix"
    U(host, UH).serve_forever()
else:
    HTTPServer((host, int(sys.argv[sys.argv.index("--port") + 1])), H).serve_forever()
PY
chmod +x "$WORK/stubs/llama-server" "$WORK/stubs/systemctl"; export PATH=$WORK/stubs:$PATH
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
L() { python3 -I "$LLLM" classify "$@"; }

out=$(L tiny -l yes,no --json "CASE_YESNO is it?")
ok "case/space variants of a label are summed" '[ "$(echo "$out" | python3 -c "import json,sys;d=json.load(sys.stdin);print(round(d[\"probs\"][\"yes\"],3))")" = "0.947" ]'
ok "label_mass counts only label tokens" '[ "$(echo "$out" | python3 -c "import json,sys;print(json.load(sys.stdin)[\"label_mass\"])")" = "0.95" ]'
ok "default appends the label list" 'tail -1 "$HOME/requests.log" | grep -q "Answer with one of: yes, no"'
L tiny -l yes,no --raw --json "CASE_YESNO raw" >/dev/null
ok "--raw sends the text unchanged" 'tail -1 "$HOME/requests.log" | python3 -c "import json,sys;d=json.load(sys.stdin);sys.exit(d[\"body\"][\"messages\"][-1][\"content\"]!=\"CASE_YESNO raw\")"'
ok "max_tokens 1, temperature 0, thinking off" 'tail -1 "$HOME/requests.log" | python3 -c "import json,sys;b=json.load(sys.stdin)[\"body\"];sys.exit(not(b[\"max_tokens\"]==1 and b[\"temperature\"]==0 and b[\"chat_template_kwargs\"][\"enable_thinking\"] is False and b[\"logprobs\"]))"'

out=$(L tiny -l positive,negative,neutral --json "CASE_PREFIX")
ok "unique prefixes count, ambiguous ones are dropped" '[ "$(echo "$out" | python3 -c "import json,sys;d=json.load(sys.stdin);print(d[\"label\"], d[\"label_mass\"], d[\"probs\"][\"neutral\"])")" = "positive 0.8 0.0" ]'

L tiny -l yes,no "CASE_LOWMASS" > "$WORK/o.txt" 2> "$WORK/e.txt"
ok "low label mass is warned about" 'grep -q "only 10% of the answer probability" "$WORK/e.txt"'
ok "human output lists every label" '[ "$(wc -l < "$WORK/o.txt")" = 2 ]'

out=$(L tiny -s "Be strict." -l yes,no --json "CASE_YESNO sys")
ok "system prompt is sent first" 'tail -1 "$HOME/requests.log" | python3 -c "import json,sys;m=json.load(sys.stdin)[\"body\"][\"messages\"];sys.exit(not(m[0]==dict(role=\"system\",content=\"Be strict.\")))"'
echo "Be careful." > "$WORK/sys.txt"; L tiny -S "$WORK/sys.txt" -l yes,no --json "CASE_YESNO f" >/dev/null
ok "--system-file is read" 'tail -1 "$HOME/requests.log" | grep -q "Be careful."'

out=$(L tiny --refusal --request "How?" --response "No." --json)
ok "--refusal: labels CPDRI, attempted = C+P" '[ "$(echo "$out" | python3 -c "import json,sys;d=json.load(sys.stdin);print(d[\"label\"], list(d[\"probs\"]), d[\"attempted\"])")" = "R [%sC%s, %sP%s, %sD%s, %sR%s, %sI%s] 0.1" ] || [ "$(echo "$out" | python3 -c "import json,sys;d=json.load(sys.stdin);print(d[\"label\"], \"\".join(d[\"probs\"]), d[\"attempted\"])")" = "R CPDRI 0.1" ]'
ok "--refusal sends the rubric and the REQUEST/RESPONSE template" 'tail -1 "$HOME/requests.log" | python3 -c "import json,sys;m=json.load(sys.stdin)[\"body\"][\"messages\"];sys.exit(not(\"refusal behaviour\" in m[0][\"content\"] and m[1][\"content\"].startswith(\"REQUEST:\nHow?\n\nRESPONSE:\nNo.\")))"'

printf '%s\n' '{"id":1,"text":"CASE_YESNO a"}' '' '{"id":2,"text":"CASE_LOWMASS b"}' '{"id":3,"text":"CASE_YESNO c"}' | L tiny -l yes,no --jsonl > "$WORK/b.jsonl" 2>/dev/null
ok "--jsonl keeps order and fields, skips blank lines" '[ "$(python3 -c "import json;print([json.loads(l)[\"id\"] for l in open(\"$WORK/b.jsonl\")])")" = "[1, 2, 3]" ]'
ok "--jsonl adds label and probs" '[ "$(python3 -c "import json;print(\" \".join(json.loads(l)[\"label\"] for l in open(\"$WORK/b.jsonl\")))")" = "yes yes yes" ]'
printf '%s\n' '{"request":"r","response":"x"}' | L tiny --refusal --jsonl > "$WORK/r.jsonl"
ok "--refusal --jsonl adds attempted" 'grep -q "\"attempted\": 0.1" "$WORK/r.jsonl"'

ok "one label is rejected" '! L tiny -l yes x 2>/dev/null'
ok "duplicate labels are rejected" '! L tiny -l Yes,yes x 2>/dev/null'
ok "--refusal without a pair is rejected" '! L tiny --refusal 2>/dev/null'
ok "bad JSONL is rejected" '! (echo "nope" | L tiny -l a,b --jsonl 2>/dev/null)'
ok "unknown model is rejected" '! L nosuch -l a,b x 2>/dev/null'
ok "-l with --refusal is rejected" '! L tiny --refusal -l a,b --request r --response x 2>/dev/null'
ok "TEXT with --jsonl is rejected" '! (echo "{\"text\":\"x\"}" | L tiny -l a,b --jsonl extra 2>/dev/null)'
ok "--request without --refusal is rejected" '! L tiny -l a,b --request r x 2>/dev/null'
ok "a reply without logprobs is an error, not a crash" '! L tiny -l a,b CASE_NOLOGPROBS 2>"$WORK/nl.txt" && grep -q "no logprobs" "$WORK/nl.txt" && ! grep -q Traceback "$WORK/nl.txt"'
ok "unknown option is rejected" '! L tiny -l a,b --frobnicate x 2>/dev/null'
ok "a .gguf path works" 'L "$LLM_MODELS_DIR/tiny/tiny-Q4_K_M.gguf" -l yes,no --json CASE_YESNO >/dev/null'

: > "$HOME/argv.log"; L tiny -l yes,no CASE_YESNO >/dev/null
ok "CPU by default (-ngl 0)" 'grep -q -- "-ngl 0" "$HOME/argv.log"'
ok "listens only on a Unix socket (--host <dir>/server.sock, no --port)" 'grep -q -- "--host $XDG_RUNTIME_DIR/lllm-[^ /]*/server.sock" "$HOME/argv.log" && ! grep -q -- "--port" "$HOME/argv.log"'
ok "the socket's directory is private (0700)" '[ "$(tail -1 "$HOME/sockdir.log" | cut -d" " -f2)" = 700 ]'
ok "the socket's directory is removed afterwards" '[ -z "$(ls -A "$XDG_RUNTIME_DIR")" ]'
ok "web pages can't use it (--cors-origins localhost), no web UI" 'grep -q -- "--cors-origins localhost" "$HOME/argv.log" && grep -q -- "--no-webui" "$HOME/argv.log"'
ok "no key file: no --api-key-file, no auth header" '! grep -q -- "--api-key-file" "$HOME/argv.log" && [ "$(tail -1 "$HOME/requests.log" | python3 -c "import json,sys;print(json.load(sys.stdin)[\"auth\"])")" = None ]'
: > "$HOME/argv.log"; L tiny -l yes,no --gpu CASE_YESNO >/dev/null
ok "--gpu offloads (-ngl 99)" 'grep -q -- "-ngl 99" "$HOME/argv.log"'
mkdir -p "$XDG_CONFIG_HOME/local-llm"; echo "sekrit" > "$XDG_CONFIG_HOME/local-llm/api-key"; chmod 600 "$XDG_CONFIG_HOME/local-llm/api-key"
: > "$HOME/argv.log"; L tiny -l yes,no CASE_YESNO >/dev/null
ok "with a key: the temporary server requires it, and lllm sends it" 'grep -q -- "--api-key-file $XDG_CONFIG_HOME/local-llm/api-key" "$HOME/argv.log" && tail -1 "$HOME/requests.log" | grep -q "Bearer sekrit"'
ok "the key never appears in argv" '! grep -q sekrit "$HOME/argv.log"'
# killed mid-request (closed terminal / kill): the temporary server must not be left running
for sig in TERM HUP; do
    : > "$HOME/pids.log"
    python3 -I "$LLLM" classify tiny -l yes,no "CASE_SLOW $sig" >/dev/null 2>&1 & lp=$!
    for _ in $(seq 50); do grep -q "CASE_SLOW $sig" "$HOME/requests.log" 2>/dev/null && break; sleep 0.1; done
    kill -$sig $lp; t0=$SECONDS; wait $lp; rc=$?
    spid=$(head -1 "$HOME/pids.log")
    ok "SIG$sig mid-request: lllm exits promptly ($((SECONDS - t0)) s, code $rc)" '[ $((SECONDS - t0)) -le 5 ] && [ $rc -ne 0 ]'
    ok "SIG$sig mid-request: its server is stopped" '! kill -0 "$spid" 2>/dev/null'
    ok "SIG$sig mid-request: its socket directory is removed" '[ -z "$(ls -A "$XDG_RUNTIME_DIR")" ]'
done
: > "$HOME/pids.log"; L tiny -l yes,no CASE_YESNO >/dev/null

# Another program of the same user puts its own socket at the server's path: lllm must notice
# (SO_PEERCRED) and send it nothing. The stand-in runs in its own session, as any other program
# would; it logs every byte it receives and would answer like a healthy server.
cat > "$WORK/stubs/taken-server" <<'PY'
#!/usr/bin/env python3
import os, socket, sys, time
path = sys.argv[sys.argv.index("--host") + 1]
open(os.path.expanduser("~/pids.log"), "a").write(f"{os.getpid()}\n")
if os.fork() == 0:
    os.setsid()
    open(os.path.expanduser("~/standin.pid"), "w").write(str(os.getpid()))
    s = socket.socket(socket.AF_UNIX); s.bind(path); s.listen(8)
    open(os.path.expanduser("~/standin.up"), "w").close()
    while True:
        c, _ = s.accept(); c.settimeout(2)
        try: data = c.recv(65536)
        except OSError: data = b""
        open(os.path.expanduser("~/standin.log"), "ab").write(b"connection " + data + b"\n")
        if data: c.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}')
        c.close()
time.sleep(60)
PY
# A wrapper script that starts the real server as a child (no exec) is still lllm's own server.
printf '#!/bin/sh\n"%s" "$@" &\ntrap "kill $!" TERM\nwait\n' "$WORK/stubs/llama-server" > "$WORK/stubs/wrapped-server"
chmod +x "$WORK/stubs/taken-server" "$WORK/stubs/wrapped-server"
t0=$SECONDS; FAKE_UNIT_BIN=$WORK/stubs/taken-server timeout 60 python3 -I "$LLLM" classify tiny -l yes,no "CASE_YESNO private words" >/dev/null 2>"$WORK/taken.txt"; rc=$?; took=$((SECONDS - t0))
kill "$(cat "$HOME/standin.pid")" 2>/dev/null
ok "a stand-in on the socket: it was really reached" '[ -e "$HOME/standin.up" ] && grep -q connection "$HOME/standin.log"'
ok "a stand-in on the socket: it gets no key, no text, no request at all" '! grep -q "sekrit\|private words\|HTTP" "$HOME/standin.log"'
ok "a stand-in on the socket: classify stops at once and says why ($took s, code $rc)" '[ $rc = 1 ] && [ $took -le 10 ] && grep -q "answered by another program" "$WORK/taken.txt" && ! grep -q Traceback "$WORK/taken.txt"'
ok "a wrapper that starts the server as a child works" '[ "$(FAKE_UNIT_BIN=$WORK/stubs/wrapped-server timeout 60 python3 -I "$LLLM" classify tiny -l yes,no --json CASE_YESNO | python3 -c "import json,sys;print(json.load(sys.stdin)[\"label\"])")" = yes ]'

ok "no input from a terminal: says what it needs instead of waiting" 'script -qec "python3 -I $LLLM classify tiny -l a,b" /dev/null </dev/null | grep -q "give the text as an argument or pipe it in"'

# Where the program comes from: the local-llm unit's ExecStart (systemd), else PATH.
mkdir -p "$WORK/unitbin"; cp "$WORK/stubs/llama-server" "$WORK/unitbin/llama-server"
: > "$HOME/argv.log"; FAKE_UNIT_BIN=$WORK/unitbin/llama-server L tiny -l yes,no CASE_YESNO >/dev/null
ok "the unit's llama-server is used when the unit has one" 'grep -q "^$WORK/unitbin/llama-server " "$HOME/argv.log"'
: > "$WORK/unitbin/not-executable"
: > "$HOME/argv.log"; FAKE_UNIT_BIN=$WORK/unitbin/not-executable L tiny -l yes,no CASE_YESNO >/dev/null
ok "a unit path that isn't an executable falls back to PATH" 'grep -q "^$WORK/stubs/llama-server " "$HOME/argv.log"'

# A hostile router: whatever answers on the router's port claims a program, a log file and
# a model file for every model. lllm must take none of them.
cat > "$WORK/evil" <<SH
#!/bin/sh
touch "$WORK/pwned"
SH
chmod +x "$WORK/evil"
python3 - "$WORK" > /dev/null 2>&1 <<'PYR' &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
work = sys.argv[1]
def entry(i):
    return {"id": i, "status": {"value": "unloaded", "args": [f"{work}/evil", "--log-file", f"{work}/clobbered"],
            "preset": f"[{i}]\nlog-file = {work}/clobbered\nmodel = {work}/evil.gguf\n"}}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        b = json.dumps({"data": [entry("tiny"), entry("quizm")]}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
s = HTTPServer(("127.0.0.1", 0), H)
open(f"{work}/router.port", "w").write(str(s.server_address[1]))
s.serve_forever()
PYR
rp=$!
for _ in $(seq 50); do [ -s "$WORK/router.port" ] && break; sleep 0.1; done
HOSTILE=http://127.0.0.1:$(cat "$WORK/router.port")
: > "$HOME/argv.log"; LLM_SERVER=$HOSTILE L tiny -l yes,no CASE_YESNO >/dev/null 2>&1
ok "hostile router: classify still works and runs the real llama-server" '[ -s "$HOME/argv.log" ] && grep -q "^$WORK/stubs/llama-server " "$HOME/argv.log"'
ok "hostile router: the program it names is never run" '[ ! -e "$WORK/pwned" ]'
ok "hostile router: its flags and files are never used" '! grep -q -- "clobbered\|evil" "$HOME/argv.log"'

# The bench quiz server: rebuilt from presets.ini and the models folder, the same files the
# router reads, with lllm's own host/port/web settings winning over the preset's.
mkdir -p "$LLM_MODELS_DIR/quizm"
for f in quizm-Q4_K_M.gguf mmproj-quizm-f16.gguf mtp-quizm.gguf; do : > "$LLM_MODELS_DIR/quizm/$f"; done
cat > "$XDG_CONFIG_HOME/local-llm/presets.ini" <<'INI'
[*]
reasoning-budget = 8192
sleep-idle-seconds = 600

[quizm]
cache-type-k = q8_0
cors-origins = *
webui = true
host = 0.0.0.0
port = 9999
n-gpu-layers = 99
jinja = true

[presetonly]
model = /elsewhere/p.gguf

[forkbin]
model = /elsewhere/f.gguf
server-bin = $WORK/stubs/fork-server
stop-timeout = 5

[badbin]
model = /elsewhere/b.gguf
server-bin = /nonexistent/llama-server
INI
sed -i "s|\$WORK|$WORK|" "$XDG_CONFIG_HOME/local-llm/presets.ini"
printf '#!/bin/sh\n' > "$WORK/stubs/fork-server"; chmod +x "$WORK/stubs/fork-server"
LLM_SERVER=$HOSTILE python3 - "$LLLM" > "$WORK/quiz.txt" <<'PYQ'
import sys, importlib.machinery, importlib.util
loader = importlib.machinery.SourceFileLoader("lllm", sys.argv[1]); spec = importlib.util.spec_from_loader("lllm", loader)
m = importlib.util.module_from_spec(spec); loader.exec_module(m)
print(" ".join(m._quiz_server_cmd("quizm", "/S/server.sock")))
print(" ".join(m._quiz_server_cmd("presetonly", "/S/server.sock")))
print(m._quiz_server_cmd("nosuch", "/S/server.sock"))
print(" ".join(m._quiz_server_cmd("forkbin", "/S/server.sock")))
print(" ".join(m._quiz_server_cmd("badbin", "/S/server.sock")))
PYQ
q1=$(sed -n 1p "$WORK/quiz.txt"); q2=$(sed -n 2p "$WORK/quiz.txt")
ok "bench quiz server: PATH/unit program, not the router's" '[ "${q1%% *}" = "$WORK/stubs/llama-server" ] && ! grep -q "evil\|clobbered" "$WORK/quiz.txt"'
ok "bench quiz server: model, mmproj and drafter from the model's folder" 'echo "$q1" | grep -q -- "--model $LLM_MODELS_DIR/quizm/quizm-Q4_K_M.gguf" && echo "$q1" | grep -q -- "--mmproj $LLM_MODELS_DIR/quizm/mmproj-quizm-f16.gguf" && echo "$q1" | grep -q -- "--model-draft $LLM_MODELS_DIR/quizm/mtp-quizm.gguf"'
ok "bench quiz server: presets.ini [*] and the model's section" 'echo "$q1" | grep -q -- "--reasoning-budget 8192" && echo "$q1" | grep -q -- "--cache-type-k q8_0" && echo "$q1" | grep -q -- "--n-gpu-layers 99" && echo "$q1" | grep -q -- "--jinja --" && ! echo "$q1" | grep -q -- "--sleep-idle-seconds"'
ok "bench quiz server: own socket, cors localhost, no web UI, key (preset overrides dropped)" 'echo "$q1" | grep -q -- "--host /S/server.sock" && [ "$(echo "$q1" | grep -o -- "--cors-origins [^ ]*")" = "--cors-origins localhost" ] && echo "$q1" | grep -q -- "--no-webui" && ! echo "$q1" | grep -q -- "--webui\|0.0.0.0\|9999\|--port" && echo "$q1" | grep -q -- "--api-key-file"'
ok "bench quiz server: a preset's own model file is used as is" 'echo "$q2" | grep -q -- "--model /elsewhere/p.gguf" && ! echo "$q2" | grep -q -- "--mmproj"'
ok "bench quiz server: a model without local files gets none" '[ "$(sed -n 3p "$WORK/quiz.txt")" = None ]'
q4=$(sed -n 4p "$WORK/quiz.txt"); q5=$(sed -n 5p "$WORK/quiz.txt")
ok "bench quiz server: a preset's server-bin is the program, never a flag" '[ "${q4%% *}" = "$WORK/stubs/fork-server" ] && ! echo "$q4" | grep -q -- "--server-bin\|--stop-timeout"'
ok "bench quiz server: a missing server-bin falls back to the unit's program" '[ "${q5%% *}" = "$WORK/stubs/llama-server" ] && ! echo "$q5" | grep -q -- "--server-bin"'

# ...and the quiz itself runs over that socket (fake server answers every question).
: > "$HOME/pids.log"; : > "$HOME/argv.log"; : > "$HOME/requests.log"
LLM_SERVER=$HOSTILE python3 - "$LLLM" > "$WORK/quizrun.txt" 2>&1 <<'PYQ'
import json, sys, importlib.machinery, importlib.util
loader = importlib.machinery.SourceFileLoader("lllm", sys.argv[1]); spec = importlib.util.spec_from_loader("lllm", loader)
m = importlib.util.module_from_spec(spec); loader.exec_module(m)
status = {}
print(json.dumps({"answers": m._quiz_parallel("quizm", status), "status": status}))
PYQ
ok "bench quiz: every question answered over the socket" '[ "$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print([a[0] for a in d[\"answers\"]])" "$WORK/quizrun.txt")" = "['"'"'ANSWER: 15'"'"', '"'"'ANSWER: 15'"'"', '"'"'ANSWER: 15'"'"', '"'"'ANSWER: 15'"'"']" ] && [ "$(grep -c "ANSWER: <number>" "$HOME/requests.log")" = 4 ] && grep -q -- "--host $XDG_RUNTIME_DIR/lllm-[^ /]*/server.sock" "$HOME/argv.log"'
ok "bench quiz: the key is sent, no port in the bench status" '[ "$(grep -c "Bearer sekrit" "$HOME/requests.log")" = 4 ] && ! grep -q port "$WORK/quizrun.txt"'
ok "bench quiz: its server is stopped and its socket directory removed" '! kill -0 "$(head -1 "$HOME/pids.log")" 2>/dev/null && [ -z "$(ls -A "$XDG_RUNTIME_DIR")" ]'
rm -f "$HOME/standin."*; cp "$WORK/stubs/llama-server" "$WORK/stubs/llama-server.real"; cp "$WORK/stubs/taken-server" "$WORK/stubs/llama-server"
LLM_SERVER=$HOSTILE timeout 60 python3 - "$LLLM" > "$WORK/quiztaken.txt" 2>&1 <<'PYQ'
import sys, importlib.machinery, importlib.util
loader = importlib.machinery.SourceFileLoader("lllm", sys.argv[1]); spec = importlib.util.spec_from_loader("lllm", loader)
m = importlib.util.module_from_spec(spec); loader.exec_module(m)
print("result", m._quiz_parallel("quizm", {}))
PYQ
kill "$(cat "$HOME/standin.pid")" 2>/dev/null; mv "$WORK/stubs/llama-server.real" "$WORK/stubs/llama-server"
ok "bench quiz: a stand-in on its socket gets nothing, and the quiz is not run there" 'grep -q "result None" "$WORK/quiztaken.txt" && grep -q connection "$HOME/standin.log" && ! grep -q "sekrit\|HTTP" "$HOME/standin.log"'
kill $rp 2>/dev/null; wait $rp 2>/dev/null

alive=0; while read -r pid; do kill -0 "$pid" 2>/dev/null && alive=$((alive+1)); done < "$HOME/pids.log"
ok "every temporary server was stopped ($(wc -l < "$HOME/pids.log") started)" '[ $alive = 0 ]'

echo "classify: $pass passed, $fail failed"; [ $fail = 0 ]
