#!/usr/bin/env python3
"""Changes the staged rollout of the local test server (release/local_server.py).

The release itself is published by release/local.sh; this script only
changes who is offered it.

  local_rollout.py show                       print the rollout and the fleet
  local_rollout.py percent <0-100>            offer to the first N percent of the cohort
  local_rollout.py cohort <name>              offer to another cohort ("default" = every device)
  local_rollout.py pause | resume             stop or restart the rollout
  local_rollout.py set-cohort <name> <serial>...   define a cohort's devices
  local_rollout.py bucket <serial> <version>  a device's rollout bucket (0-99)

Called by: make rollout ..., make cohort ..., make fleet
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from local_server import COHORTS, FLEET, ROLLOUT, ROOT, read_json, rollout_bucket, write_json  # noqa: E402


def fail(msg):
    sys.exit(f'FAIL: {msg}')


def change_rollout(**fields):
    rollout = read_json(ROLLOUT, None)
    if rollout is None:
        fail('nothing released yet; publish with make release PLATFORM=local VERSION=...')
    rollout.update(fields)
    write_json(ROLLOUT, rollout)
    print(f'rollout: {json.dumps(rollout, sort_keys=True)}')


def show():
    print(f'rollout: {json.dumps(read_json(ROLLOUT, None), sort_keys=True)}')
    print(f'cohorts: {json.dumps(read_json(COHORTS, {}), sort_keys=True)}')
    fleet = read_json(FLEET, {})
    print(f'{"serial":<16} {"version":<9} {"last update event":<36} offer')
    for serial in sorted(fleet):
        d = fleet[serial]
        ev = (d.get('events') or [None])[-1]
        last = f"{ev['last_event']} {ev['event_from']}->{ev['event_to']}" if ev else 'none'
        print(f'{serial:<16} {d.get("version", ""):<9} {last:<36} {d.get("offer", "")}')


def main(argv):
    if not argv:
        fail(__doc__)
    cmd, args = argv[0], argv[1:]
    os.makedirs(ROOT, exist_ok=True)
    if cmd == 'show':
        show()
    elif cmd == 'percent' and len(args) == 1 and args[0].isdigit() and 0 <= int(args[0]) <= 100:
        change_rollout(percent=int(args[0]))
    elif cmd == 'cohort' and len(args) == 1:
        if args[0] != 'default' and args[0] not in read_json(COHORTS, {}):
            fail(f'no cohort {args[0]}; define it with set-cohort first')
        change_rollout(cohort=args[0])
    elif cmd in ('pause', 'resume') and not args:
        change_rollout(paused=(cmd == 'pause'))
    elif cmd == 'set-cohort' and len(args) >= 2:
        if args[0] == 'default':
            fail('"default" is every device and cannot be redefined')
        cohorts = read_json(COHORTS, {})
        cohorts[args[0]] = args[1:]
        write_json(COHORTS, cohorts)
        print(f'cohort {args[0]}: {" ".join(args[1:])}')
    elif cmd == 'bucket' and len(args) == 2:
        print(rollout_bucket(args[0], args[1]))
    else:
        fail(__doc__)


if __name__ == '__main__':
    main(sys.argv[1:])
