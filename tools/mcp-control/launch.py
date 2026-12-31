#!/usr/bin/env python3
"""Launch sing-box over USB, start its loopback forward, then run CLI or MCP (no WDA).

Usage: python3 launch.py --config /private/host.private.json mcp
       python3 launch.py --config /private/host.private.json call app_status
Requires npm ci in this directory, Xcode devicectl, and an unlocked paired iPhone.
"""
import argparse
import json
from pathlib import Path
import socket
import subprocess
import sys
import time
import os
from control import Device, DeviceError


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('arguments', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.config.stat().st_mode & 0o077:
        parser.error('Private config permissions must be 0600')
    config = json.loads(args.config.read_text())
    device = Device(config)
    if config.get('transport') == 'lan':
        # LAN needs no Xcode, USB, Node.js or device identifier. The user opens the app.
        return subprocess.call([sys.executable, str(Path(__file__).with_name('control.py')),
                                '--config', str(args.config)] + (args.arguments or ['mcp']))
    udid = config['udid']
    bundle = config['bundle']
    root = Path(__file__).resolve().parent
    forward = None
    child = None
    # Reuse an existing forward, but authenticate the device response before use.
    try:
        with socket.create_connection((device.host, device.port), timeout=1):
            listening = True
    except OSError:
        listening = False
    try:
        if not listening:
            env = dict(os.environ, SINGBOX_DEVICE_UDID=udid, SINGBOX_LOCAL_PORT=str(device.port),
                       SINGBOX_DEVICE_PORT=str(config.get('devicePort', 18101)))
            forward = subprocess.Popen(['node', str(root / 'usb-forward.cjs')], env=env, stdout=sys.stderr)
        subprocess.run(['xcrun', 'devicectl', 'device', 'process', 'launch', '--device', udid, bundle],
                       check=True, stdout=sys.stderr, stderr=sys.stderr, timeout=30)
        for attempt in range(20):
            try:
                device.call('app_status')  # Only read-only readiness probes may retry.
                break
            except DeviceError as exc:
                if 'unauthorized' in str(exc):
                    raise
                if attempt == 19:
                    raise
                time.sleep(0.25)
        child = subprocess.Popen([sys.executable, str(root / 'control.py'), '--config', str(args.config)] + (args.arguments or ['mcp']))
        return child.wait()
    finally:
        if child and child.poll() is None:
            child.terminate()
            child.wait(timeout=5)
        if forward:
            forward.terminate()
            forward.wait(timeout=5)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (DeviceError, OSError, subprocess.SubprocessError, KeyboardInterrupt) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)
