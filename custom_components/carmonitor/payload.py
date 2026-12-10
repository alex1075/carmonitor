import math
import re

SIG_RE = re.compile('^[A-Za-z0-9_]{1,64}$')
DRIVE_RE = re.compile('^[A-Za-z0-9_.-]{1,40}$')

def _text(v, n):
    if v is None:
        return None
    if isinstance(v, str) == False or len(v) > n:
        raise ValueError('bad text field')
    return v

def parsePayload(data, max_rows):
    """Validate one webhook body from the app. Raises ValueError with a reason.

    {"drive": "20261125-082845", "name": "My car", "status": "online",
     "defs": {"RPM": {"name": "Engine RPM", "unit": "rpm", "expire": 60, "text": false}},
     "rows": [[1795595335668, "RPM", 1500.0], ...]}
    """
    if isinstance(data, dict) == False:
        raise ValueError('body must be a JSON object')
    drive = data.get('drive')
    if isinstance(drive, str) == False or DRIVE_RE.match(drive) is None:
        raise ValueError('bad drive id')
    status = data.get('status')
    if status not in (None, 'online', 'offline'):
        raise ValueError('bad status')
    defs = {}
    raw_defs = data.get('defs') or {}
    if isinstance(raw_defs, dict) == False:
        raise ValueError('defs must be an object')
    for sig, d in raw_defs.items():
        if SIG_RE.match(sig) is None or isinstance(d, dict) == False:
            raise ValueError('bad def ' + str(sig)[:64])
        expire = d.get('expire', None)
        if expire is not None and (isinstance(expire, int) == False or expire < 10 or expire > 86400):
            raise ValueError('bad expire for ' + sig)
        defs[sig] = {'name': _text(d.get('name'), 80) or sig, 'unit': _text(d.get('unit'), 16),
                     'expire': expire, 'text': d.get('text', False) == True}
    rows = data.get('rows') or []
    if isinstance(rows, list) == False or len(rows) > max_rows:
        raise ValueError('rows must be a list of at most ' + str(max_rows))
    out = []
    for r in rows:
        if isinstance(r, list) == False or len(r) != 3:
            raise ValueError('row must be [ts_ms, signal, value]')
        ts, sig, v = r
        if isinstance(ts, int) == False or ts < 1000000000000 or ts > 9999999999999:
            raise ValueError('bad timestamp')
        if isinstance(sig, str) == False or SIG_RE.match(sig) is None:
            raise ValueError('bad signal id')
        if isinstance(v, bool) or (v is not None and isinstance(v, (int, float, str)) == False):
            raise ValueError('bad value for ' + sig)
        if isinstance(v, float) and math.isfinite(v) == False:
            raise ValueError('value not finite for ' + sig)
        if isinstance(v, str) and len(v) > 255:
            raise ValueError('value too long for ' + sig)
        out.append((ts, sig, v))
    return {'drive': drive, 'name': _text(data.get('name'), 64), 'status': status, 'defs': defs, 'rows': out}

def latestPerSignal(rows):
    li = {}
    for ts, sig, v in rows:
        if sig not in li or ts >= li[sig][0]:
            li[sig] = (ts, v)
    return li

VIN_RE = re.compile('^[A-HJ-NPR-Z0-9]{11,17}$')
SWEEP_RE = re.compile('^[0-9A-F]{3}:22[0-9A-F]{4}$')
PLAN_KEY_RE = re.compile('^[0-9A-F]{3}:[0-9A-F]{2,}$')
TIERS = ('fast', 'medium', 'slow')
MAX_CAR_KEYS = 2000

def parseCar(data):
    """Validate a car sync body: what the phone knows about one car, to merge with what HA keeps.

    {"car": {"vin": "JMZKFGW2600608992", "sweepHits": ["7E0:22DAAA", ...],
             "pollPlan": {"7E0:22DAAA": "fast", ...}}}   pollPlan omitted or null = the phone has none
    """
    car = data.get('car') if isinstance(data, dict) else None
    if isinstance(car, dict) == False:
        raise ValueError('car must be an object')
    vin = car.get('vin')
    if isinstance(vin, str) == False or VIN_RE.match(vin.upper()) is None:
        raise ValueError('bad VIN')
    hits = car.get('sweepHits') or []
    if isinstance(hits, list) == False or len(hits) > MAX_CAR_KEYS:
        raise ValueError('sweepHits must be a list of at most ' + str(MAX_CAR_KEYS))
    sweep = set()
    for h in hits:
        if isinstance(h, str) == False or SWEEP_RE.match(h.upper()) is None:
            raise ValueError('bad sweep hit ' + str(h)[:20])
        sweep.add(h.upper())
    plan = car.get('pollPlan')
    if plan is not None:
        if isinstance(plan, dict) == False or len(plan) > MAX_CAR_KEYS:
            raise ValueError('pollPlan must be an object of at most ' + str(MAX_CAR_KEYS))
        clean = {}
        for k, t in plan.items():
            if PLAN_KEY_RE.match(str(k).upper()) is None or t not in TIERS:
                raise ValueError('bad poll plan entry ' + str(k)[:20])
            clean[str(k).upper()] = t
        plan = clean
    return {'vin': vin.upper(), 'sweep': sweep, 'plan': plan}
