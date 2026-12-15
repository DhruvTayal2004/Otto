#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("canary", Path(__file__).with_name("provider-protocol-canary.py"))
canary = importlib.util.module_from_spec(spec)
spec.loader.exec_module(canary)


class ProtocolCanaryTests(unittest.TestCase):
    def cli(self, root, body):
        path = Path(root) / "provider"
        path.write_text("#!/usr/bin/env python3\nimport json,sys,time,signal\n" + body)
        path.chmod(0o755)
        return str(path)

    def test_codex_initializes_without_prompt(self):
        with tempfile.TemporaryDirectory() as root:
            cli = self.cli(root, """
request=json.loads(input())
assert request['method']=='initialize'
print(json.dumps({'id':1,'result':{}}),flush=True)
assert json.loads(input())['method']=='initialized'
assert json.loads(input())['method']=='account/read'
print(json.dumps({'id':2,'result':{'account':None}}),flush=True)
assert json.loads(input())['method']=='model/list'
print(json.dumps({'id':3,'result':{'data':[]}}),flush=True)
time.sleep(10)
""")
            canary.probe("codex", cli, timeout=1)

    def test_claude_initializes_without_user_turn(self):
        with tempfile.TemporaryDirectory() as root:
            cli = self.cli(root, """
assert '--no-session-persistence' in sys.argv
assert '--strict-mcp-config' in sys.argv
request=json.loads(input())
assert request['type']=='control_request'
assert request['request']=={'subtype':'initialize'}
print(json.dumps({'type':'control_response','response':{'request_id':request['request_id'],'subtype':'success','response':{'models':[]}}}),flush=True)
time.sleep(10)
""")
            canary.probe("claude", cli, timeout=1)

    def test_protocol_drift_fails(self):
        with tempfile.TemporaryDirectory() as root:
            cli = self.cli(root, "input(); print('{\"id\":1,\"result\":[]}',flush=True); time.sleep(10)")
            with self.assertRaisesRegex(canary.ProbeFailure, "contract"):
                canary.probe("codex", cli, timeout=1)

    def test_uncooperative_cli_is_bounded(self):
        with tempfile.TemporaryDirectory() as root:
            cli = self.cli(root, "signal.signal(signal.SIGTERM,signal.SIG_IGN); input(); time.sleep(30)")
            with self.assertRaisesRegex(canary.ProbeFailure, "timed out"):
                canary.probe("codex", cli, timeout=0.1)

    def test_excessive_output_is_bounded(self):
        with tempfile.TemporaryDirectory() as root:
            cli = self.cli(root, "input(); print('x'*2000000,flush=True); time.sleep(30)")
            with self.assertRaisesRegex(canary.ProbeFailure, "output budget"):
                canary.probe("codex", cli, timeout=2)


if __name__ == "__main__":
    unittest.main()
