#!/usr/bin/env python3
"""Opt in to device control over paired USB. Writes credentials only to --private-dir.

Example: python3 provision.py --device UDID --bundle BUNDLE_ID --private-dir /private/path
After provisioning: npm ci, then python3 launch.py --config /private/path/host.private.json mcp
Use --disable to stop the listener after the app next restarts/foregrounds.
"""
import argparse
import json
import os
from pathlib import Path
import secrets
import subprocess


def private_write(path, value):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w') as f:
        json.dump(value, f, indent=2)
    path.chmod(0o600)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--device', required=True)
    p.add_argument('--bundle', required=True)
    p.add_argument('--private-dir', type=Path, required=True)
    p.add_argument('--port', type=int, default=18101)
    p.add_argument('--disable', action='store_true')
    a = p.parse_args()
    if not 1024 <= a.port <= 65535:
        p.error('port must be 1024...65535')
    a.private_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    host = a.private_dir / 'host.private.json'
    token = json.loads(host.read_text())['token'] if host.exists() else secrets.token_urlsafe(48)
    config = {'enabled': not a.disable, 'token': token, 'port': a.port, 'transport': 'usb'}
    phone = a.private_dir / 'automation.json'
    private_write(phone, config)
    private_write(host, {'host': '127.0.0.1', 'port': a.port, 'devicePort': a.port,
                         'token': token, 'udid': a.device, 'bundle': a.bundle})
    subprocess.run(['xcrun', 'devicectl', 'device', 'copy', 'to', '--device', a.device,
                    '--domain-type', 'appDataContainer', '--domain-identifier', a.bundle,
                    '--source', str(phone), '--destination', 'Library/Application Support/automation.json'], check=True)
    root = Path(__file__).resolve().parent
    private_write(a.private_dir / 'mcp.private.json', {'mcpServers': {'sing-box-ios': {
        'command': 'python3', 'args': [str(root / 'launch.py'), '--config', str(host.resolve()), 'mcp']}}})
    print('Device control configured. Relaunch sing-box to apply. Private MCP configuration:', a.private_dir / 'mcp.private.json')


if __name__ == '__main__':
    main()
