#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
out=${OUTPUT_DIR:-dist}
src=.build/FreeRDP-3.35.0/server/Sample/sfreerdp.c
sed -i '' 's/instance->Open(instance, nullptr, (UINT16)port)/instance->Open(instance, "127.0.0.1", (UINT16)port)/' "$src"
grep -q 'instance->Open(instance, "127.0.0.1"' "$src"
sed -i '' 's/FreeRDP_NlaSecurity, FALSE/FreeRDP_NlaSecurity, TRUE) || !freerdp_settings_set_string(settings, FreeRDP_NtlmSamFile, "test.sam"/' "$src"
cp tests/peer.h "$(dirname "$src")/peer.h"
sound="$(dirname "$src")/sf_rdpsnd.c"
cp tests/audio.h "$(dirname "$src")/test_audio.h"
if ! grep -q '"test_audio.h"' "$sound"; then
  sed -i '' '/#include "sf_rdpsnd.h"/a\
#include "test_audio.h"
  s/WLog_DBG(TAG, "RDPSND Activated");/send_test_audio(context);/' "$sound"
fi
if grep -q 'send_silence(context);' "$sound"; then
  sed -i '' 's/send_silence(context);/send_test_audio(context);/' "$sound"
fi
if ! grep -q 'test_clip' "${src%.c}.h"; then
  sed -i '' 's/void\* debug_channel;/void* test_clip; void* debug_channel;/' "${src%.c}.h"
fi
if ! grep -q '"peer.h"' "$src"; then
  sed -i '' '/#include "sfreerdp.h"/a\
#include "peer.h"
  /if (WTSVirtualChannelManagerIsChannelJoined(context->vcm, "rdpdbg"))/i\
    if (!start_clip(context)) return FALSE;
  /WTSCloseServer(context->vcm);/i\
        stop_clip(context);
  ' "$src"
fi
if ! grep -q 'if (!WTSVirtualChannelManagerCheckFileDescriptor(context' "$src"; then
  sed -i '' '/Handle dynamic virtual channel initializations/i\
#ifndef WITH_RDPEUDP_SERVER\
        if (!WTSVirtualChannelManagerCheckFileDescriptor(context->vcm)) break;\
#endif
' "$src"
fi
cmake --build .build/rdp --target sfreerdp-server
sdk=$PWD/.build/sdk
clang -I"$sdk/include/freerdp3" -I"$sdk/include/winpr3" tests/clipboard.c -L"$sdk/lib" -lfreerdp-client3 -lfreerdp3 -lwinpr3 -Wl,-rpath,"$sdk/lib" -o .build/cliptest
.build/cliptest
clang -I"$sdk/include/freerdp3" -I"$sdk/include/winpr3" mac/Bridge.c tests/session.c -L"$sdk/lib" -lfreerdp-client3 -lfreerdp3 -lwinpr3 -Wl,-rpath,"$sdk/lib" -o .build/session
cd .build/rdp/server/Sample
port=53489
openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj /CN=localhost -keyout server.key -out server.crt 2>/dev/null
DYLD_LIBRARY_PATH="$sdk/lib" "$sdk/bin/winpr-hash" -u sample -p sample -f sam >test.sam
# Keep buffered scan-code traces separate from errors and test callbacks.
# A disconnect message on stderr can otherwise split a key-down line in two.
WLOG_LEVEL=DEBUG ./sfreerdp-server --port=$port --cert=server.crt --key=server.key >server.log 2>server.stderr.log &
pid=$!
port2=53490
store=$(mktemp -d "$PWD/Certificate Test.XXXXXX")
# Simulate resume: the second port starts accepting connections only after
# the client has observed an unavailable socket and reported the wait.
(
  while [ ! -f "$store/wake" ]; do sleep 0.1; done
  export WLOG_LEVEL=DEBUG
  exec ./sfreerdp-server --port=$port2 --cert=server.crt --key=server.key
) >server2.log 2>server2.stderr.log &
pid2=$!
trap 'kill "$pid" "$pid2" 2>/dev/null || true' EXIT
for attempt in {1..80}; do
  if lsof -nP -a -p "$pid" -iTCP:$port -sTCP:LISTEN | grep -q "127.0.0.1:$port"; then break; fi
  sleep 0.1
done
lsof -nP -a -p "$pid" -iTCP:$port -sTCP:LISTEN | grep -q "127.0.0.1:$port"
kill -0 "$pid"
if lsof -nP -iTCP:$port2 -sTCP:LISTEN >/dev/null; then echo "Test port $port2 in use"; exit 1; fi
fp=$(openssl x509 -in server.crt -noout -sha256 -fingerprint | cut -d= -f2)
cert="$store/server/127.0.0.1_${port}.pem"
../../../session "$port" "$store" "$fp" 2
test ! -e "$cert"
../../../session "$port" "$store" "$fp" 1
test "$(openssl x509 -in "$cert" -noout -sha256 -fingerprint | cut -d= -f2)" = "$fp"
../../../session "$port" "$store" "$fp" 0
echo 'Temporary trust, persistent trust and reconnect passed'
grep -q "pos:135,246" server.log
grep -q 'NLA_STATE_AUTH_INFO' server.log
cd ../../../../
# In the test target only, verify the short-lived loopback certificate against its exact fingerprint.
python3 - <<'PY'
from pathlib import Path
p=Path('mac/Session.swift').read_text()
start=p.index('            let session = lookup(p)')
end=p.index('        cb.connected =',start)
p=p[:start]+'''            guard String(cString:host) == "127.0.0.1",
                  String(cString:fp).lowercased() == CommandLine.arguments[2].lowercased() else { return 0 }
            return 2
        }
'''+p[end:]
Path('.build/Session.swift').write_text(p)
PY
./compile.sh
swiftc -swift-version 5 -import-objc-header mac/AppBridge.h -Xcc -I/opt/homebrew/opt/libssh/include \
  "$out/LinkDesk.app/Contents/Frameworks/libssh.4.dylib" mac/Desktop.swift mac/Workspace.swift mac/Transfers.swift mac/FileBrowser.swift mac/TransferBatch.swift mac/TransferMeter.swift mac/SFTP.swift mac/Home.swift mac/LocalPasswords.swift .build/Session.swift tests/main.swift .build/Bridge.o -L"$sdk/lib" -lfreerdp-client3 -lfreerdp3 -lwinpr3 -Xlinker -rpath -Xlinker "$PWD/$out/LinkDesk.app/Contents/Frameworks" -o .build/window-test
set -o pipefail
.build/window-test "$port" "$fp" "$port2" "$store/wake" 2>&1 | tee .build/window-test.log
lsof -nP -a -p "$pid2" -iTCP:$port2 -sTCP:LISTEN | grep -q "127.0.0.1:$port2"
test "$(grep -c 'Accepting client from' .build/rdp/server/Sample/server2.log)" -eq 1
callbacks=.build/rdp/server/Sample/server.stderr.log
grep -q 'wallpaper requested=1' "$callbacks"
grep -q 'wallpaper requested=0' "$callbacks"
echo "Server received both wallpaper settings"
grep -q 'keyboard event (flags:0x0000 code:0x0044)' .build/rdp/server/Sample/server.log
grep -q 'keyboard event (flags:0x8000 code:0x0044)' .build/rdp/server/Sample/server.log
echo "Delayed sleep shortcut reached the loopback peer before disconnect"
log=.build/rdp/server/Sample/server.log
# Validate actual scan codes on the wire, including key-up for menu equivalents.
python3 - "$log" <<'PY'
import re, sys
from pathlib import Path
events = re.findall(r'keyboard event \(flags:0x([\dA-F]+) code:0x([\dA-F]+)\)', Path(sys.argv[1]).read_text())
keys = [(-1 if int(flags,16) & 0x8000 else 1) * int(code,16) for flags,code in events]
ctrl, shift, alt = 0x1d, 0x2a, 0x38
expected = [ctrl]
for code in (0x11,0x14,0x10,0x23,0x32,0x02,0x0a,0x2e,0x2f,0x1e,0x1f):  # W T Q H M 1 9 C V A S
    expected.extend((code,-code))
expected.extend((-ctrl,ctrl,shift,0x1a,-0x1a,0x1b,-0x1b,-shift,alt,0x20,-0x20,-alt,
                 0x21,-0x21,-ctrl,ctrl,0x11,-0x11,-ctrl))
assert any(keys[i:i+len(expected)] == expected for i in range(len(keys))), keys
print("Left/right Command, Ctrl overlap, Shift, Option, menu shortcuts and focus release reached the RDP peer")
PY
grep -q 'audio client=0 server=0 microphone=0' "$callbacks"
grep -q 'audio client=1 server=0 microphone=0' "$callbacks"
grep -q 'audio client=0 server=1 microphone=0' "$callbacks"
grep -q 'Loaded mac backend for rdpsnd' .build/window-test.log
grep -q 'RDPSND PCM acknowledged' "$callbacks"
if [ "${LINKDESK_TEST_TONE:-0}" = 1 ]; then
  grep -q 'RDPSND sending 440/660 Hz test tone' "$callbacks"
fi
echo "Mac, Windows and disabled audio settings, Mac backend and PCM transfer passed"
