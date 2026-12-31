#!/usr/bin/env python3
"""Opt-in physical-device integration checks; restores settings/profile selection/VPN state.

python3 test_device.py --config /private/host.private.json
Requires foreground app and running USB forward. Never prints subscription contents.
"""
import argparse
import base64
import json
from pathlib import Path
import time
import uuid
from control import Device, DeviceError, MCP


def run(config):
    device = Device(config)
    call = device.call
    def denied(method, params, expected):
        try:
            call(method, params)
        except DeviceError as exc:
            assert expected in str(exc), str(exc)
        else:
            raise AssertionError('Expected rejection: ' + method)

    tools = call('tools/list')['tools']
    names = {tool['name'] for tool in tools}
    assert len(names) == len(tools)
    print('Tool schemas:', len(tools))
    for tool in tools:
        assert tool['inputSchema']['additionalProperties'] is False
    bad = Device(dict(config, token='x' * 48))
    try:
        bad.call('app_status')
        raise AssertionError('Authentication bypass')
    except DeviceError as exc:
        assert 'unauthorized' in str(exc)
    denied('profiles_read', {'id': True}, 'invalid_params')
    denied('working_read', {'path': '../secret'}, 'invalid_params')
    before = call('profiles_list')
    selected = before['selectedID']
    denied('profiles_write', {'id': selected, 'content': '{}', 'expectedContent': 'stale'}, 'conflict')
    profile_id = None
    try:
        profile_id = call('profiles_create', {'name': 'MCP-test-' + uuid.uuid4().hex[:8], 'type': 'local', 'content': '{}'})['id']
        old = call('profiles_read', {'id': profile_id})['content']
        call('profiles_write', {'id': profile_id, 'expectedContent': old, 'content': '{"log":{"level":"warn"}}'})
        assert json.loads(call('profiles_read', {'id': profile_id})['content'])['log']['level'] == 'warn'
        call('profiles_edit', {'id': profile_id, 'name': 'MCP temporary integration test'})
        call('profiles_share', {'id': profile_id})
        exported = call('profiles_export_bpf', {'id': profile_id})
        handle = call('files_upload', {'name': 'profile.bpf', 'base64': exported['base64'], 'offset': 0})['handle']
        imported = None
        try:
            imported = call('profiles_import_bpf', {'handle': handle})['id']
            assert json.loads(call('profiles_read', {'id': imported})['content'])['log']['level'] == 'warn'
        finally:
            if imported is not None:
                call('profiles_delete', {'id': imported})
            call('files_delete', {'handle': handle})
    finally:
        if profile_id is not None:
            call('profiles_delete', {'id': profile_id})
    after = call('profiles_list')
    assert after['selectedID'] == selected
    assert [p['id'] for p in before['profiles']] == [p['id'] for p in after['profiles']]
    print('Profile CRUD, CAS and unchanged selection: PASS')
    key = 'disableDeprecatedWarnings'
    original = call('settings_get')['values'][key]
    try:
        call('settings_write', {'values': {key: not original}})
        assert call('settings_get')['values'][key] == (not original)
    finally:
        call('settings_write', {'values': {key: original}})
    payload = b'MCP file transport test'
    handle = call('files_upload', {'name': 'test.txt', 'base64': base64.b64encode(payload[:5]).decode(), 'offset': 0})['handle']
    try:
        denied('files_upload', {'handle': handle, 'base64': 'YQ==', 'offset': 0}, 'conflict')
        call('files_upload', {'handle': handle, 'base64': base64.b64encode(payload[5:]).decode(), 'offset': 5})
        assert base64.b64decode(call('files_read', {'handle': handle})['base64']) == payload
    finally:
        call('files_delete', {'handle': handle})
    print('Settings restore and chunked files: PASS')
    for kind in ('crash', 'oom', 'power'):
        reports = call('reports_list', {'kind': kind})
        if reports['reports']:
            report = reports['reports'][0]
            for file in report['files'][:1]:
                data = call('reports_read', {'kind': kind, 'id': report['id'], 'file': file['name']})
                assert data['totalBytes'] == file['bytes']
                assert len(base64.b64decode(data['base64'])) == data['nextOffset']
        print('Reports enumerate/download:', kind, reports['count'])
    mcp = MCP(device)
    assert mcp.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-11-25'}})['result']['protocolVersion'] == '2025-11-25'
    response = mcp.handle({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call', 'params': {'name': 'app_status'}})
    assert not response['result']['isError']
    initial = call('app_status')['vpnStatus']
    assert initial in (1, 3), 'Wait for VPN to finish transitioning'
    try:
        if initial == 1:
            call('vpn_control', {'action': 'start'})
        for _ in range(30):
            if call('app_status')['vpnStatus'] == 3:
                break
            time.sleep(1)
        else:
            raise AssertionError('VPN did not connect')
        for _ in range(10):
            dashboard = call('dashboard_get')
            if dashboard['ready']:
                break
            time.sleep(1)
        assert dashboard['ready']
        proxy = call('system_proxy_get')
        if proxy['available']:
            call('system_proxy_set', {'enabled': proxy['enabled']})
        call('connections_list')
        call('logs_read')
        print('VPN start + live dashboard/connections/logs: PASS')
    finally:
        if initial == 1:
            call('vpn_control', {'action': 'stop'})
            for _ in range(30):
                if call('app_status')['vpnStatus'] == 1:
                    break
                time.sleep(1)
            assert call('app_status')['vpnStatus'] == 1
    print('Device integration checks passed; original VPN state restored')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True)
    args = parser.parse_args()
    run(json.loads(args.config.read_text()))
