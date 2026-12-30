"""Verify a foreground-started capture on an unlocked paired device with WDA.
No VPN changes, UI screenshots or connection details are exported.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import time
import urllib.request

from control import Device, DeviceError


def verify(call, wda, bundle):
    session = wda('POST', '/session', {'capabilities': {'alwaysMatch': {}}})['sessionId']
    base = '/session/' + session
    def activate():
        wda('POST', base + '/wda/apps/activate', {'bundleId': bundle})

    def active():
        return wda('GET', base + '/wda/activeAppInfo')['bundleId']

    try:
        activate()
        if active() != bundle:
            raise RuntimeError('sing-box is not foreground')
        status = call('app_status')
        if status['vpnStatus'] != 3:
            raise RuntimeError('Connect the local VPN before testing')
        if 'diagnostics_capture' not in {t['name'] for t in call('tools/list')['tools']}:
            raise RuntimeError('Install the build with diagnostics_capture first')
        print('Build', status['build'], 'foreground MCP OK')
        with ThreadPoolExecutor(max_workers=1) as pool:
            running = pool.submit(call, 'diagnostics_capture', {'seconds': 10, 'limit': 1})
            time.sleep(2)
            if running.done():
                running.result()
                raise RuntimeError('Capture finished before switching apps')
            wda('POST', '/wda/homescreen', {})
            if active() == bundle or running.done():
                raise RuntimeError('Could not verify background transition during capture')
            try:
                result = running.result(timeout=25)
                if len(result['samples']) != 11 or active() == bundle:
                    raise RuntimeError('Incomplete background capture')
                print('Background capture OK, samples:', len(result['samples']))
                try:
                    call('app_status')
                except DeviceError:
                    print('New background request refused')
                else:
                    raise RuntimeError('Unexpected background command accepted')
            finally:
                activate()
                time.sleep(1)
                recent = call('diagnostics_capture', {'seconds': 0, 'lookback': 60, 'limit': 1})
                if len(recent['samples']) != 1:
                    raise RuntimeError('History query failed')
                print('Foreground history query OK')
    finally:
        try:
            if active() != bundle:
                activate()
        finally:
            wda('DELETE', base)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('--wda-port', type=int, default=18121)
    parser.add_argument('--bundle', default='dev.ladder.singbox.ipv6test')
    args = parser.parse_args()
    if args.config.stat().st_mode & 0o077:
        parser.error('Use chmod 600 on the pairing file')
    device = Device(json.loads(args.config.read_text()))
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def wda(method, path, data=None):
        req = urllib.request.Request('http://127.0.0.1:%d%s' % (args.wda_port, path),
                                     data=json.dumps(data).encode() if data is not None else None,
                                     headers={'Content-Type': 'application/json'}, method=method)
        with opener.open(req, timeout=20) as response:
            reply = json.load(response)
            value = reply['value']
            if isinstance(value, dict) and value.get('error'):
                raise RuntimeError('WDA command failed: ' + str(value['error']))
            if path == '/session' and reply.get('sessionId'):
                return reply
            return value

    verify(device.call, wda, args.bundle)


if __name__ == '__main__':
    main()
