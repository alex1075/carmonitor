import time

from homeassistant import config_entries
from homeassistant.setup import async_setup_component

from custom_components.carmonitor import store, influx, payload
from custom_components.carmonitor.const import DOMAIN, MAX_SIGNALS

T0 = 1795595335000

def test_store_dedupe_and_track(tmp_path):
    con = store.openStore(str(tmp_path) + '/x.db')
    rows = [(T0, 'GPS_LAT', 55.9), (T0, 'GPS_LON', -3.1), (T0 - 500, 'VSS', 30.0), (T0 + 2000, 'GPS_LAT', 55.91),
            (T0 + 2000, 'GPS_LON', -3.11), (T0 + 1900, 'VSS', 32.0), (T0, 'DTC', 'P0401')]
    assert store.insertRows(con, 'd1', rows) == 7
    assert store.insertRows(con, 'd1', rows) == 0
    assert store.driveTrack(con, 'd1', 'VSS') == [[T0, 55.9, -3.1, 30.0], [T0 + 2000, 55.91, -3.11, 32.0]]
    assert store.driveSignals(con, 'd1') == ['VSS']
    d = store.listDrives(con)
    assert d[0]['drive'] == 'd1' and d[0]['gps'] == True and d[0]['start'] == T0 - 500

def test_payload_rejects_junk():
    for bad in [[], {'drive': '../x'}, {'drive': 'd', 'rows': [[1, 'RPM', 1]]}, {'drive': 'd', 'rows': [[T0, 'a b', 1]]},
                {'drive': 'd', 'rows': [[T0, 'RPM', True]]}, {'drive': 'd', 'status': 'x'}, {'drive': 'd', 'defs': ['RPM']},
                {'drive': 'd', 'rows': [[T0, 'RPM', float('nan')]]}]:
        try:
            payload.parsePayload(bad, 100)
            assert False, bad
        except ValueError:
            pass

def test_influx_line():
    assert influx.lineProtocol('My car', 'd1', [(T0, 'RPM', 1500), (T0, 'DTC', 'P0"1')]) == \
        'carmonitor,car=My\\ car,drive=d1 RPM=1500.0 ' + str(T0) + '\ncarmonitor,car=My\\ car,drive=d1 DTC="P0\\"1" ' + str(T0)

async def test_webhook_end_to_end(hass, hass_client_no_auth, hass_ws_client):
    assert await async_setup_component(hass, 'http', {})
    r = await hass.config_entries.flow.async_init(DOMAIN, context={'source': config_entries.SOURCE_USER})
    r = await hass.config_entries.flow.async_configure(r['flow_id'], {'name': 'Test car'})
    assert r['type'] == 'create_entry'
    entry = r['result']
    await hass.async_block_till_done()
    client = await hass_client_no_auth()
    url = '/api/webhook/' + entry.data['webhook_id']
    now = int(time.time() * 1000)
    body = {'drive': '20261125-082845', 'defs': {'RPM': {'name': 'Engine RPM', 'unit': 'rpm', 'expire': 60}},
            'rows': [[now - 1000, 'RPM', 1490.0], [now, 'RPM', 1500.0], [now, 'GPS_LAT', 55.9], [now, 'GPS_LON', -3.1], [now, 'dtc_codes', 'P0401'],
                     [now - 3600000, 'VSS', 40.0]]}
    resp = await client.post(url, json=body)
    assert resp.status == 200
    j = await resp.json()
    assert j['stored'] == 6 and j['have']['end'] == now
    j = await (await client.post(url, json={'drive': 'never-seen'})).json()
    assert j['have'] is None
    await hass.async_block_till_done()
    assert hass.states.get('sensor.test_car_engine_rpm').state == '1500.0'
    assert hass.states.get('binary_sensor.test_car_logger').state == 'on'
    assert hass.states.get('sensor.test_car_dtc_codes').state == 'P0401'
    assert hass.states.get('device_tracker.test_car_location').attributes['latitude'] == 55.9
    # an hour-old backlog value is stored but not shown as current
    assert hass.states.get('sensor.test_car_vss').state == 'unavailable'
    resp = await client.post(url, json=body)
    assert (await resp.json())['stored'] == 0
    assert (await client.post(url, json={'drive': 'x', 'rows': [[1, 'RPM', 1]]})).status == 400
    flood = {'drive': 'x', 'rows': [[now, 'S' + str(i), 1.0] for i in range(MAX_SIGNALS + 1)]}
    assert (await client.post(url, json=flood)).status == 400
    assert hass.states.get('sensor.test_car_s1') is None
    ws = await hass_ws_client(hass)
    await ws.send_json({'id': 1, 'type': 'carmonitor/drives'})
    m = await ws.receive_json()
    assert m['result']['drives'][0]['drive'] == '20261125-082845'
    await ws.send_json({'id': 3, 'type': 'carmonitor/drives', 'entry_id': 'TEST CAR'})
    assert (await ws.receive_json())['result']['entry_id'] == entry.entry_id
    await ws.send_json({'id': 4, 'type': 'carmonitor/drives', 'entry_id': 'nope'})
    assert (await ws.receive_json())['success'] == False
    resp = await client.get('/carmonitor_static/carmonitor-map.js')
    assert resp.status == 200 and 'carmonitor-map' in await resp.text()
    await ws.send_json({'id': 5, 'type': 'carmonitor/track', 'drive': '20261125-082845', 'signal': 'RPM'})
    m = await ws.receive_json()
    assert m['result']['points'] == [[now, 55.9, -3.1, 1500.0]]
    # phone goes quiet: offline after the timeout
    entry.runtime_data['last_seen'] = time.time() - 200
    from homeassistant.helpers.dispatcher import async_dispatcher_send
    async_dispatcher_send(hass, 'carmonitor_tick_' + entry.entry_id)
    await hass.async_block_till_done()
    assert hass.states.get('binary_sensor.test_car_logger').state == 'off'
    assert hass.states.get('sensor.test_car_engine_rpm').state == 'unavailable'

def test_car_sync_store(tmp_path):
    con = store.openStore(str(tmp_path) + '/c.db')
    store.saveSignals(con, {'SWEEP_7E0_DAAA': {'name': 'Sweep', 'unit': None, 'expire': 900, 'text': False},
                            'RPM': {'name': 'RPM', 'unit': 'rpm', 'expire': 60, 'text': False}})
    vin = 'JMZKFGW2600608992'
    c = store.syncCar(con, vin, {'7E0:22F40D'}, None)
    assert c['sweepHits'] == ['7E0:22DAAA', '7E0:22F40D'] and c['pollPlan'] is None
    c = store.syncCar(con, vin, set(), {'7E0:22DAAA': 'fast'})
    assert c['sweepHits'] == ['7E0:22DAAA', '7E0:22F40D'] and c['pollPlan'] == {'7E0:22DAAA': 'fast'}
    assert store.syncCar(con, vin, set(), None)['pollPlan'] == {'7E0:22DAAA': 'fast'}, 'a phone with no plan gets the stored one'
    assert store.syncCar(con, 'OTHERVIN1234567', set(), None)['pollPlan'] is None, 'plans are per VIN'

def test_car_sync_rejects_junk():
    for bad in [{'car': []}, {'car': {'vin': 'x'}}, {'car': {'vin': 'JMZKFGW2600608992', 'sweepHits': ['7E0:1902']}},
                {'car': {'vin': 'JMZKFGW2600608992', 'pollPlan': {'7E0:22DAAA': 'turbo'}}},
                {'car': {'vin': 'JMZKFGW2600608992', 'sweepHits': ['7E0:22DAAA'] * 2001}}]:
        try:
            payload.parseCar(bad)
            assert False, bad
        except ValueError:
            pass

async def test_car_sync_webhook(hass, hass_client_no_auth):
    assert await async_setup_component(hass, 'http', {})
    r = await hass.config_entries.flow.async_init(DOMAIN, context={'source': config_entries.SOURCE_USER})
    r = await hass.config_entries.flow.async_configure(r['flow_id'], {'name': 'Sync car'})
    entry = r['result']
    await hass.async_block_till_done()
    client = await hass_client_no_auth()
    url = '/api/webhook/' + entry.data['webhook_id']
    resp = await client.post(url, json={'car': {'vin': 'JMZKFGW2600608992', 'sweepHits': ['7e0:22daaa'], 'pollPlan': {'7E0:22DAAA': 'fast'}}})
    assert resp.status == 200
    j = await resp.json()
    assert j['ok'] and j['car']['sweepHits'] == ['7E0:22DAAA'] and j['car']['pollPlan'] == {'7E0:22DAAA': 'fast'}
    resp = await client.post(url, json={'car': {'vin': 'JMZKFGW2600608992'}})
    j = await resp.json()
    assert j['car']['pollPlan'] == {'7E0:22DAAA': 'fast'}, 'second phone gets the plan'
    resp = await client.post(url, json={'car': {'vin': 'bad'}})
    assert resp.status == 400
