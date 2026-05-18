#!/usr/bin/env bash
# Local validation mirroring HttpArena's validate.sh checks for the
# `baseline` and `json` profiles. Run from the zeemo project root.
#
# OrbStack's default Docker seccomp profile blocks io_uring_setup, so we
# add --security-opt seccomp=unconfined here. The real HttpArena bench
# (Ubuntu, kernel ≥6.5) does not need this; HttpArena's validate.sh runs
# our container with default seccomp on submission.
set -euo pipefail

cd "$(dirname "$0")/.."

IMAGE=httparena-zeemo
NAME=zeemo-local-validate
PORT=8080
DATASET="$(cd ../HttpArena/data && pwd)/dataset.json"

PASS=0
FAIL=0

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "[build] $IMAGE"
docker build -q -t "$IMAGE" . >/dev/null

echo "[run] $NAME"
docker run -d --rm --name "$NAME" \
    --security-opt seccomp=unconfined \
    --ulimit memlock=-1:-1 \
    -p "$PORT:8080" \
    -v "$DATASET:/data/dataset.json:ro" \
    "$IMAGE" >/dev/null
for _ in $(seq 1 50); do
    if curl -s --max-time 1 -o /dev/null "http://localhost:$PORT/baseline11?a=1&b=1"; then break; fi
    sleep 0.1
done

check() {
    local desc="$1" expected="$2"; shift 2
    local actual
    actual=$(curl -s --max-time 5 "$@" || true)
    if [ "$actual" = "$expected" ]; then
        echo "  PASS  $desc"
        PASS=$((PASS + 1))
    else
        echo "  FAIL  $desc — expected '$expected' got '$actual'"
        FAIL=$((FAIL + 1))
    fi
}

check_header() {
    local desc="$1" hdr="$2" expected_substr="$3"; shift 3
    local value
    value=$(curl -s --max-time 5 -D - -o /dev/null "$@" | tr -d '\r' \
        | awk -v h="$hdr" 'tolower($1)==tolower(h":"){$1=""; sub(/^ /,""); print; exit}')
    if [[ "$value" == *"$expected_substr"* ]]; then
        echo "  PASS  $desc — '$value'"
        PASS=$((PASS + 1))
    else
        echo "  FAIL  $desc — expected '$hdr' contains '$expected_substr', got '$value'"
        FAIL=$((FAIL + 1))
    fi
}

# Sends a request in chunks over a raw TCP socket via Python, then reads
# until EOF (we use Connection: close).
fragmented() {
    local desc="$1" expected="$2"; shift 2
    local response
    response=$(python3 -c "
import socket, sys, time
s = socket.socket()
s.connect(('localhost', $PORT))
parts = $1
for p in parts:
    s.sendall(p.encode())
    time.sleep(0.03)
buf = b''
while True:
    chunk = s.recv(4096)
    if not chunk: break
    buf += chunk
print(buf.decode().split('\r\n\r\n', 1)[1])
" "$@")
    if [ "$response" = "$expected" ]; then
        echo "  PASS  $desc"
        PASS=$((PASS + 1))
    else
        echo "  FAIL  $desc — expected '$expected' got '$response'"
        FAIL=$((FAIL + 1))
    fi
}

echo
echo "===== baseline ====="
check "GET /baseline11?a=13&b=42"  "55" "http://localhost:$PORT/baseline11?a=13&b=42"
check "POST /baseline11 body=20"   "75" -X POST -H "Content-Type: text/plain" -d "20" "http://localhost:$PORT/baseline11?a=13&b=42"
check "POST /baseline11 chunked"   "75" -X POST -H "Content-Type: text/plain" -H "Transfer-Encoding: chunked" -d "20" "http://localhost:$PORT/baseline11?a=13&b=42"
check_header "Content-Type GET"    "Content-Type" "text/plain" "http://localhost:$PORT/baseline11?a=13&b=42"
check_header "Content-Type POST"   "Content-Type" "text/plain" -X POST -H "Content-Type: text/plain" -d "20" "http://localhost:$PORT/baseline11?a=13&b=42"

echo
echo "===== anti-cheat ====="
A=$((RANDOM % 900 + 100)); B=$((RANDOM % 900 + 100))
check "GET random a=$A b=$B"       "$((A + B))" "http://localhost:$PORT/baseline11?a=$A&b=$B"
B1=$((RANDOM % 900 + 100)); B2=$((RANDOM % 900 + 100))
while [ "$B1" = "$B2" ]; do B2=$((RANDOM % 900 + 100)); done
check "POST random body=$B1"       "$((13 + 42 + B1))" -X POST -H "Content-Type: text/plain" -d "$B1" "http://localhost:$PORT/baseline11?a=13&b=42"
check "POST random body=$B2"       "$((13 + 42 + B2))" -X POST -H "Content-Type: text/plain" -d "$B2" "http://localhost:$PORT/baseline11?a=13&b=42"

echo
echo "===== TCP fragmentation ====="
fragmented "split request line" "55" "['GET /baseli', 'ne11?a=13&b=42 HTTP/1.1\r\n', 'Host: localhost\r\nConnection: close\r\n\r\n']"
fragmented "split before headers" "55" "['GET /baseline11?a=13&b=42 HTTP/1.1\r\n', 'Host: localhost\r\n', 'User-Agent: x\r\n', 'Connection: close\r\n\r\n']"
fragmented "POST split headers/body" "75" "['POST /baseline11?a=13&b=42 HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\n', '20']"
fragmented "POST split body bytes" "75" "['POST /baseline11?a=13&b=42 HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\n', '2', '0']"

echo
echo "===== pipelined ====="
check "GET /pipeline" "ok" "http://localhost:$PORT/pipeline"
check_header "pipeline Content-Type" "Content-Type" "text/plain" "http://localhost:$PORT/pipeline"

# 8 GET /pipeline requests sent without inter-request reads — server must
# parse all from one recv and emit 8 responses (we check the response stream
# contains "ok" 8 times).
pipe_resp=$(python3 -c "
import socket
s = socket.socket()
s.connect(('localhost', $PORT))
req = b'GET /pipeline HTTP/1.1\r\nHost: x\r\n\r\n'
s.sendall(req * 8)
import time; time.sleep(0.3)
s.settimeout(2)
buf = b''
try:
    while True:
        chunk = s.recv(8192)
        if not chunk: break
        buf += chunk
        if buf.count(b'\r\n\r\nok') >= 8: break
except socket.timeout: pass
print(buf.count(b'\r\n\r\nok'))
")
if [ "$pipe_resp" = "8" ]; then
    echo "  PASS  8x pipelined /pipeline served from one recv"
    PASS=$((PASS + 1))
else
    echo "  FAIL  8x pipelined /pipeline — got $pipe_resp responses, expected 8"
    FAIL=$((FAIL + 1))
fi

echo
echo "===== json ====="
JSON_OK=true
for jp in "12:3" "22:7" "31:2" "50:5"; do
    jc="${jp%%:*}"; jm="${jp##*:}"
    resp=$(curl -s --max-time 5 "http://localhost:$PORT/json/$jc?m=$jm" || echo "")
    result=$(python3 -c "
import sys, json
m = $jm; expected_count = $jc
try:
    d = json.loads(sys.argv[1])
except Exception as e:
    print('invalid'); sys.exit()
c = d.get('count', 0)
items = d.get('items', [])
if c != expected_count or len(items) != expected_count:
    print(f'wrong count {c}/{len(items)}'); sys.exit()
for it in items:
    if 'total' not in it or it['total'] != it['price'] * it['quantity'] * m:
        print('wrong total'); sys.exit()
print('ok')
" "$resp")
    if [ "$result" = "ok" ]; then
        echo "  PASS  /json/$jc?m=$jm"
        PASS=$((PASS + 1))
    else
        echo "  FAIL  /json/$jc?m=$jm — $result"
        FAIL=$((FAIL + 1)); JSON_OK=false
    fi
done
check_header "json Content-Type" "Content-Type" "application/json" "http://localhost:$PORT/json/50?m=1"

echo
echo "===== summary ====="
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
