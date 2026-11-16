import io
import json
import socket
import threading
import unittest
from unittest.mock import Mock
from control import Device, DeviceError, MCP


class ProtocolTests(unittest.TestCase):
    def setUp(self):
        self.device = Mock()
        self.server = MCP(self.device)

    def request(self, method, params=None):
        return self.server.handle({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params or {}})

    def test_requires_initialize(self):
        self.assertEqual(self.request('tools/call')['error']['code'], -32002)
        self.device.call.assert_not_called()

    def test_negotiation_and_notifications(self):
        result = self.request('initialize', {'protocolVersion': '2025-06-18'})['result']
        self.assertEqual(result['protocolVersion'], '2025-06-18')
        self.assertIsNone(self.server.handle({'jsonrpc': '2.0', 'method': 'notifications/initialized'}))

    def test_device_errors_are_tool_errors_without_retry(self):
        self.request('initialize')
        self.device.call.side_effect = DeviceError('unauthorized')
        result = self.request('tools/call', {'name': 'reports_delete', 'arguments': {'ids': ['a']}})['result']
        self.assertTrue(result['isError'])
        self.device.call.assert_called_once()

    def test_invalid_params_never_reach_device(self):
        self.request('initialize')
        self.assertEqual(self.request('tools/call', {'name': 'a', 'arguments': []})['error']['code'], -32602)
        self.device.call.assert_not_called()

    def test_stdio_parse_recovery(self):
        source = io.BytesIO(b'bad json\n{"jsonrpc":"2.0","id":4,"method":"ping"}\n')
        output = io.StringIO()
        self.server.serve(source, output)
        lines = [json.loads(x) for x in output.getvalue().splitlines()]
        self.assertEqual(lines[0]['error']['code'], -32700)
        self.assertEqual(lines[1]['id'], 4)

    def test_fragmented_tcp_response(self):
        listener = socket.socket()
        listener.bind(('127.0.0.1', 0))
        port = listener.getsockname()[1]
        listener.listen()
        def serve():
            with listener:
                conn, _ = listener.accept()
                with conn:
                    with conn.makefile('rb') as reader:
                        request = json.loads(reader.readline())
                    data = json.dumps({'id': request['id'], 'result': {'ok': True}}).encode() + b'\n'
                    for byte in data:
                        conn.sendall(bytes([byte]))
        thread = threading.Thread(target=serve)
        thread.start()
        device = Device({'token': 'x' * 48, 'port': port})
        self.assertEqual(device.call('app_status'), {'ok': True})
        thread.join(2)
        self.assertFalse(thread.is_alive())

    def test_reject_cleartext_remote_endpoint(self):
        with self.assertRaises(ValueError):
            Device({'token': 'x' * 48, 'host': '192.168.1.2'})


if __name__ == '__main__':
    unittest.main()
