"""Create an inactive iPhone WDA test profile without printing subscription data."""
import argparse
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from control import Device, DeviceError


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', required=True, type=Path)
    parser.add_argument('--name', default='MCP + WDA (local)')
    args = parser.parse_args()
    if args.config.stat().st_mode & 0o077:
        parser.error('Use chmod 600 on the private configuration')
    cfg = json.loads(args.config.read_text())
    device = Device(cfg)
    status = device.call('app_status')
    if status['control']['coreTarget'] != 'local' or cfg.get('transport') != 'lan':
        parser.error('Select the local core and a paired LAN/Tailscale configuration')
    peers = json.loads(subprocess.check_output(['tailscale', 'status', '--json']))
    if peers['BackendState'] != 'Running':
        parser.error('Start Tailscale on this Mac')
    peer = next(ip for ip in peers['Self']['TailscaleIPs'] if ':' not in ip)
    profiles = device.call('profiles_list')
    if any(item['name'] == args.name for item in profiles['profiles']):
        parser.error('Profile already exists. Inspect the previous installation first.')
    source = profiles['selectedID']
    content = device.call('profiles_read', {'id': source})['content']
    root = Path(__file__).resolve().parent
    with TemporaryDirectory() as folder:
        exe = Path(folder) / 'wda-profile'
        subprocess.run(['swiftc', root.parents[1] / 'Library/Network/MCPTailnet.swift',
                        root / 'WDAProfile.swift', '-o', exe], check=True)
        result = subprocess.run([exe, str(cfg['port']), peer], input=content, text=True,
                                capture_output=True)
        if result.returncode:
            parser.error('Cannot generate profile. Check the peer, port and reserved tags.')
    saved = device.call('profiles_create', {'type': 'local', 'name': args.name, 'content': result.stdout})
    readback = device.call('profiles_read', {'id': saved['id']})
    if json.loads(readback['content']) != json.loads(result.stdout):
        raise SystemExit('Profile readback mismatch. Do not select it.')
    print('Verified local profile', saved['id'], 'from', source, 'for', peer + '/32')
    print('Turn off automatic built-in Tailscale injection before selecting this profile.')


if __name__ == '__main__':
    try:
        main()
    except DeviceError:
        raise SystemExit('MCP request failed. Inspect phone state before retrying.')
