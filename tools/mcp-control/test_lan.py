"""Production Apple TLS helper interoperability tests. Run with Python 3.13+ on macOS."""
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import unittest
from control import Device


@unittest.skipUnless(sys.platform == 'darwin' and hasattr(ssl.SSLContext, 'set_psk_client_callback'),
                     'Requires macOS and Python 3.13+ with TLS-PSK')
class LANTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        root = Path(__file__).resolve().parent
        executable = Path(cls.folder.name) / 'tls-server'
        subprocess.run(['swiftc', str(root.parents[1] / 'ApplicationLibrary/Automation/ControlLAN.swift'),
                        str(root.parents[1] / 'ApplicationLibrary/Automation/ControlPeer.swift'),
                        str(root / 'tests/main.swift'), '-o', str(executable)], check=True, capture_output=True)
        cls.token = secrets.token_hex(32)
        cls.server = subprocess.Popen([str(executable)], env=dict(os.environ, MCP_TEST_TOKEN=cls.token),
                                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        cls.port = int(cls.server.stdout.readline())

    @classmethod
    def tearDownClass(cls):
        cls.server.terminate()
        cls.server.wait(timeout=5)
        cls.server.stdout.close()
        cls.folder.cleanup()

    def device(self, token=None):
        return Device({'transport': 'lan', 'host': '127.0.0.1', 'port': self.port,
                       'token': token or self.token})

    def test_paired_client_and_aead_cipher(self):
        device = self.device()
        with device.connect() as connection:
            self.assertEqual(connection.cipher()[0], 'ECDHE-PSK-CHACHA20-POLY1305')
        self.assertTrue(device.call('app_status')['authenticated'])

    def test_lan_launcher_mcp_without_usb(self):
        root = Path(__file__).resolve().parent
        with tempfile.TemporaryDirectory() as folder:
            config = Path(folder) / 'host.private.json'
            config.write_text(json.dumps({'transport': 'lan', 'host': '127.0.0.1',
                                          'port': self.port, 'token': self.token}))
            config.chmod(0o600)
            messages = [
                {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {}},
                {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call',
                 'params': {'name': 'app_status', 'arguments': {}}}]
            result = subprocess.run([sys.executable, str(root / 'launch.py'), '--config', str(config), 'mcp'],
                                    input=''.join(json.dumps(m) + '\n' for m in messages),
                                    capture_output=True, text=True, timeout=10, check=True)
            replies = [json.loads(line) for line in result.stdout.splitlines()]
            self.assertEqual([reply['id'] for reply in replies], [1, 2])
            self.assertTrue(replies[1]['result']['structuredContent']['authenticated'])

    def test_pairing_exports_private_usable_configuration(self):
        root = Path(__file__).resolve().parent
        with tempfile.TemporaryDirectory() as folder:
            config = Path(folder) / 'phone.json'
            config.write_text(json.dumps({'transport': 'lan', 'host': '127.0.0.1',
                                          'port': self.port, 'token': self.token}))
            out = Path(folder) / 'private'
            subprocess.run([sys.executable, str(root / 'pair.py'), '--pairing-file', str(config),
                            '--private-dir', str(out)], check=True, capture_output=True, timeout=10)
            for name in ('host.private.json', 'mcp.private.json'):
                self.assertEqual((out / name).stat().st_mode & 0o777, 0o600)
            self.assertTrue(Device(json.loads((out / 'host.private.json').read_text())).call('app_status')['authenticated'])
            self.assertEqual(json.loads((out / 'mcp.private.json').read_text())['mcpServers']['sing-box-ios']['command'], sys.executable)

    def test_large_response_is_delivered_before_close(self):
        for _ in range(3):
            result = self.device().call('large_response')
            self.assertEqual(result['payload'], 'x' * 2_000_000)

    def test_wrong_pairing_key_is_rejected_during_tls(self):
        with self.assertRaises(ssl.SSLError):
            self.device(secrets.token_hex(32)).connect()

    def test_plaintext_never_executes_command(self):
        with socket.create_connection(('127.0.0.1', self.port), timeout=3) as connection:
            connection.sendall(json.dumps({'id': 1, 'token': self.token, 'method': 'app_status'}).encode() + b'\n')
            try:
                response = connection.recv(1024)
            except (ConnectionResetError, TimeoutError):
                response = b''
            self.assertNotIn(b'authenticated', response)

    def test_no_certificate_or_anonymous_fallback(self):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        with socket.create_connection(('127.0.0.1', self.port), timeout=3) as connection:
            with self.assertRaises(ssl.SSLError):
                context.wrap_socket(connection)


if __name__ == '__main__':
    unittest.main()
