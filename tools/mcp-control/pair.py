#!/usr/bin/env python3
"""Verify phone pairing JSON and create a LAN MCP configuration (Python 3.13+).

Export the pairing JSON from Settings > MCP on the phone, then run:
python3.13 pair.py --pairing-file /private/phone.json --private-dir /private/mcp
Keep the phone foreground with MCP Open enabled. No USB, Xcode or WDA is used.
"""
import argparse
import json
from pathlib import Path
import sys
from control import Device, DeviceError
from provision import private_write


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--pairing-file', type=Path, required=True)
    parser.add_argument('--private-dir', type=Path, required=True)
    args = parser.parse_args()
    config = json.loads(args.pairing_file.read_text())
    if config.get('transport') != 'lan':
        parser.error('Expected LAN pairing configuration exported by the phone')
    device = Device(config)
    status = device.call('app_status')
    if status.get('control', {}).get('transport') != 'lan-tls-psk':
        parser.error('The endpoint did not report LAN TLS control')
    args.private_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    host = args.private_dir.resolve() / 'host.private.json'
    private_write(host, {key: config[key] for key in ('transport', 'host', 'port', 'token')})
    mcp = args.private_dir.resolve() / 'mcp.private.json'
    private_write(mcp, {'mcpServers': {'sing-box-ios': {
        'command': sys.executable,
        'args': [str(Path(__file__).with_name('control.py').resolve()), '--config', str(host), 'mcp']}}})
    print('LAN pairing verified. MCP config:', mcp)


if __name__ == '__main__':
    try:
        main()
    except (DeviceError, ValueError, OSError) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)
