#!/usr/bin/env python3
"""sing-box iOS control CLI and MCP stdio bridge. Never logs tokens or retries writes."""
import argparse
import json
import os
from pathlib import Path
import socket
import ssl
import hashlib
import sys
import uuid

MAX_MESSAGE = 8 * 1024 * 1024
PROTOCOLS = ('2025-11-25', '2025-06-18', '2024-11-05')


class DeviceError(Exception):
    pass


class Device:
    def __init__(self, config):
        self.host = config.get('host', '127.0.0.1')
        self.transport = config.get('transport', 'usb')
        if self.transport not in ('usb', 'lan'):
            raise ValueError('Unknown transport')
        if self.transport != 'lan' and self.host not in ('127.0.0.1', '::1', 'localhost'):
            raise ValueError('Use a local USB/SSH forward; cleartext LAN endpoints are not supported')
        self.port = int(config.get('port', 18101))
        if not 1024 <= self.port <= 65535:
            raise ValueError('Invalid control port')
        self.token = config['token']
        if len(self.token.encode()) < 32:
            raise ValueError('Control token must have at least 32 bytes')
        self.tls = None
        if self.transport == 'lan':
            if not hasattr(ssl.SSLContext, 'set_psk_client_callback'):
                raise ValueError('LAN TLS pairing requires Python 3.13+ with OpenSSL PSK support')
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            # Authentication is TLS-PSK, not certificates. No unauthenticated cipher is enabled.
            context.check_hostname = False
            context.verify_mode = ssl.CERT_NONE
            context.minimum_version = ssl.TLSVersion.TLSv1_2
            context.maximum_version = ssl.TLSVersion.TLSv1_2
            context.set_ciphers('ECDHE-PSK-CHACHA20-POLY1305')
            identity = 'sing-box-mcp-v1'
            key = hashlib.sha256((identity + ':' + self.token).encode()).digest()
            context.set_psk_client_callback(lambda hint: (identity, key))
            self.tls = context

    def connect(self):
        connection = socket.create_connection((self.host, self.port), timeout=10)
        if self.tls is not None:
            try:
                return self.tls.wrap_socket(connection, server_hostname=None)
            except Exception:
                connection.close()
                raise
        return connection

    def call(self, method, params=None):
        request_id = str(uuid.uuid4())
        wire = json.dumps({'jsonrpc': '2.0', 'id': request_id, 'method': method,
                           'params': params or {}, 'token': self.token}, ensure_ascii=False).encode() + b'\n'
        if len(wire) > MAX_MESSAGE:
            raise ValueError('Request is too large; use chunked file operations')
        try:
            with self.connect() as connection:
                connection.settimeout(125)
                connection.sendall(wire)
                with connection.makefile('rb') as reader:
                    line = reader.readline(MAX_MESSAGE + 1)
            if not line.endswith(b'\n') or len(line) > MAX_MESSAGE:
                raise DeviceError('Incomplete or oversized response; operation outcome is unknown. Read state before retrying.')
            response = json.loads(line)
            if response.get('id') != request_id:
                raise DeviceError('Response id mismatch')
            if 'error' in response:
                error = response['error']
                raise DeviceError(error.get('data', {}).get('kind', 'error') + ': ' + error['message'])
            return response['result']
        except (OSError, ValueError, KeyError) as exc:
            # Never include the wire request or token in errors.
            raise DeviceError('Device transport unavailable or invalid response. Keep sing-box foreground, MCP Open enabled, and the configured LAN/USB transport available. '
                              'Outcome may be unknown; no automatic retry was performed.') from exc


def tool_result(value, is_error=False):
    result = {'content': [{'type': 'text', 'text': json.dumps(value, ensure_ascii=False)}], 'isError': is_error}
    if not is_error:
        result['structuredContent'] = value if isinstance(value, dict) else {'result': value}
    return result


class MCP:
    def __init__(self, device):
        self.device = device
        self.initialized = False

    def handle(self, request):
        if not isinstance(request, dict) or request.get('jsonrpc') != '2.0':
            return {'jsonrpc': '2.0', 'id': None, 'error': {'code': -32600, 'message': 'Invalid request'}}
        method = request.get('method')
        # Notifications have no response (including initialized and cancelled).
        if 'id' not in request:
            return None
        response = {'jsonrpc': '2.0', 'id': request['id']}
        params = request.get('params', {})
        try:
            if not isinstance(params, dict):
                raise ValueError('params must be an object')
            if method == 'initialize':
                version = params.get('protocolVersion')
                self.initialized = True
                response['result'] = {
                    'protocolVersion': version if version in PROTOCOLS else PROTOCOLS[0],
                    'capabilities': {'tools': {'listChanged': False}},
                    'serverInfo': {'name': 'sing-box-ios-control', 'version': '0.1.0'},
                    'instructions': 'Controls local sing-box app business operations directly, not UI automation. '
                                    'Start commands in foreground. diagnostics_capture can finish after switching apps if iOS allows. Never automatically retry a mutating tool after a transport error. '
                                    'Export reports before deletion. Subscription/configuration results contain secrets.'}
            elif method == 'ping':
                response['result'] = {}
            elif not self.initialized:
                response['error'] = {'code': -32002, 'message': 'Initialize first'}
            elif method == 'tools/list':
                response['result'] = self.device.call('tools/list')
            elif method == 'tools/call':
                name = params.get('name')
                args = params.get('arguments', {})
                if not isinstance(name, str) or not isinstance(args, dict):
                    raise ValueError('name must be a string and arguments an object')
                try:
                    response['result'] = tool_result(self.device.call(name, args))
                except DeviceError as exc:
                    response['result'] = tool_result({'error': str(exc)}, True)
            else:
                response['error'] = {'code': -32601, 'message': 'Method not found'}
        except DeviceError as exc:
            response['error'] = {'code': -32000, 'message': str(exc)}
        except (ValueError, TypeError) as exc:
            response['error'] = {'code': -32602, 'message': str(exc)}
        return response

    def serve(self, source=sys.stdin.buffer, output=sys.stdout):
        while True:
            line = source.readline(MAX_MESSAGE + 1)
            if not line:
                break
            try:
                if len(line) > MAX_MESSAGE:
                    # Do not parse or execute a truncated request.
                    raise ValueError('Oversized request')
                response = self.handle(json.loads(line))
            except (ValueError, UnicodeError):
                response = {'jsonrpc': '2.0', 'id': None, 'error': {'code': -32700, 'message': 'Invalid JSON'}}
            if response is not None:
                print(json.dumps(response, ensure_ascii=False), file=output, flush=True)
            if len(line) > MAX_MESSAGE:
                break


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True, help='Private pairing JSON exported by the app, or USB host JSON')
    parser.add_argument('mode', choices=['call', 'mcp'])
    parser.add_argument('method', nargs='?')
    parser.add_argument('--params', default='{}', help='JSON or @file; prefer @file for secrets')
    args = parser.parse_args()
    if args.config.stat().st_mode & 0o077:
        parser.error('Config must be private: chmod 600 <config>')
    device = Device(json.loads(args.config.read_text()))
    if args.mode == 'mcp':
        MCP(device).serve()
    else:
        if not args.method:
            parser.error('call requires a method')
        params = json.loads(Path(args.params[1:]).read_text() if args.params.startswith('@') else args.params)
        try:
            print(json.dumps(device.call(args.method, params), ensure_ascii=False, indent=2))
        except DeviceError as exc:
            print(str(exc), file=sys.stderr)
            sys.exit(1)


if __name__ == '__main__':
    main()
