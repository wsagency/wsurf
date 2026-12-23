#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 WSurf Agency
# SPDX-License-Identifier: BUSL-1.1

"""Two local checkpoints and an in-memory pair of CloudKit endpoints."""

import base64
import copy
import hashlib
import json
from pathlib import Path
import plistlib
import runpy
import sqlite3
import tempfile
import unittest
from unittest.mock import patch
import uuid

M = runpy.run_path(str(Path(__file__).with_name('migration.py')))
Local, transfer, Pause = M['Local'], M['transfer'], M['Pause']
PROFILE, VAULT, TAB, PIN, ITEM = [str(uuid.uuid4()).upper() for _ in range(5)]
ZONE = 'v-' + PROFILE + '-' + VAULT
OWNER = 'synthetic-owner'
NONCE = str(uuid.uuid4())


def fields(value):
    return plistlib.dumps({'$objects': [value], '$top': {'ETag': plistlib.UID(0)}}, fmt=plistlib.FMT_BINARY)


def encode(data):
    return base64.b64encode(data).decode()


def package(values, tag='old'):
    return {z: dict(values=copy.deepcopy(rows), fields={k: encode(fields(tag)) for k in rows}) for z, rows in values.items()}


def entry(name, data, kind='SharedSpaceItem'):
    return dict(name=name, type=kind, payload=encode(json.dumps(data).encode()), schema=1)


class TransferTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.db = self.root / 'Profiles' / PROFILE / 'Credentials.sync'
        self.db.parent.mkdir(parents=True)
        self.item = dict(id=TAB, profileID=PROFILE, title='Fixture', removed=False)
        self.pin = dict(id=PIN, removed=True)
        self.setting = dict(key='model', value='YQ==')
        name = hashlib.sha256(b'model').hexdigest()
        self.dev = package({
            'shared-profiles': {}, 'shared-pins': {PIN: entry(PIN, self.pin, 'SharedPin')},
            'shared-spaces': {TAB: entry(TAB, dict(self.item, receipt={'submission': 'old'}))},
            'mac-prefs-providers': {name: entry(name, self.setting, 'MacSetting')},
            ZONE: {'vault': entry('vault', {}, 'Vault'), ITEM: entry(ITEM, 'sealed', 'Item')},
        })
        self.prod = None
        self.save('profiles.json', {'cloud': {'outgoing': []}})
        self.save(M['ROUTER'], dict(engineState='YWJj', vaults=dict(accountUser=OWNER, remote={ZONE: {'payload': {}}})))
        self.save(M['CATALOG'], dict(catalog=dict(user=OWNER, remote=[
            dict(zone='shared-spaces', name=TAB), dict(item=self.item, fields=encode(fields('old'))),
            dict(zone='shared-pins', name=PIN), dict(item=self.pin, fields=encode(fields('old')))],
            pending=[], conflicts=[dict(zone='shared-spaces', name=TAB), dict(profile=PROFILE, item=dict(self.item, title='variant'))]), links=[PROFILE, {'spaces': []}]))
        channel = dict(category='providers', fetched=True, awaitingAccountConfirmation=False,
                       records={'model': dict(server=self.setting, fields='b2xk', modified=5)})
        self.save(M['SETTINGS'], dict(account=OWNER, channels={'mac-prefs-providers': channel}))
        db = sqlite3.connect(self.db)
        db.executescript('''
            create table vault(vaultID,enabled,status,consentUser,dirty,needsFetch,rereadOwed,instanceID,
                               uploadedMark,pendingVaultPayload,serverVault);
            create table record(vaultID,name,systemFields);
            create table inbox(vaultID,accountID,envelope);
            create table conflict(vaultID,accountID,envelope);
            create table base(vaultID,accountID,pendingAssetCheck,assetCheckEnvelope);
            create table outbox(item);
            create table assetReceipt(item);
        ''')
        db.execute("insert into vault values(?,1,'active',?,0,0,0,null,'mark',null,'header')", (VAULT, OWNER))
        for name in ('vault', ITEM):
            db.execute('insert into record values(?,?,?)', (VAULT, name, fields('old')))
        for table in ('conflict', 'inbox'):
            db.execute('insert into ' + table + ' values(?,?,?)', (VAULT, ITEM.lower(), 'sealed-' + table))
        db.commit()
        db.close()

    def save(self, name, data):
        (self.root / name).write_text(json.dumps(data))

    def load(self, name):
        return json.loads((self.root / name).read_bytes())

    def call(self, action, owner, zones):
        self.assertEqual(owner, OWNER)
        if action == 'read':
            return self.dev
        if action == 'copy':
            self.prod = package(zones, 'fresh')
        return self.prod or package({k: {} for k in zones})

    def run_step(self, action, approved=None):
        return transfer(Local(self.root), self.call, action, NONCE, approved)

    def test_round_trip_and_retry(self):
        self.assertEqual(Local(self.root).protected, {'shared-' + PROFILE, 'vaults-' + PROFILE})
        initial = self.load(M['CATALOG'])
        approval = self.run_step('plan')['snapshot']
        self.assertFalse(self.prod)
        self.run_step('copy', approval)
        self.assertEqual(self.run_step('plan')['existing'], 4)
        self.run_step('verify', approval)
        self.assertEqual(self.load(M['CATALOG']), initial)
        self.run_step('bind', approval)
        result = self.load(M['CATALOG'])
        self.assertEqual(result['catalog']['conflicts'], initial['catalog']['conflicts'])
        self.assertEqual(result['links'], initial['links'])
        self.assertNotIn('engineState', self.load(M['ROUTER']))
        self.assertEqual(result['catalog']['remote'][1]['fields'], encode(fields('fresh')))
        self.assertNotIn('fields', result['catalog']['remote'][3])
        self.assertEqual(self.prod['shared-pins']['values'], {})
        self.assertEqual((self.root / M['MARKER']).read_bytes(), b'Production')
        db = sqlite3.connect(self.db)
        for table in ('conflict', 'inbox'):
            self.assertEqual(db.execute('select envelope from ' + table).fetchone(), ('sealed-' + table,))
        self.assertEqual(db.execute('select distinct systemFields from record').fetchall(), [(fields('fresh'),)])
        db.close()
        with self.assertRaises(Pause):
            self.run_step('bind', approval)

    def test_unapplied_remote_close_is_reviewable_only(self):
        closed = dict(self.item, kind='tab', profileID=PROFILE, removed=True)
        local = dict(closed, removed=False, url='https://alternate.example/')
        saved = self.load(M['CATALOG'])
        saved['links'][1].update(profile=PROFILE, slots=[TAB, dict(cloudID=TAB, last=local)])
        saved['catalog']['remote'][1]['item'] = closed
        saved['catalog']['conflicts'] = []
        self.save(M['CATALOG'], saved)
        self.dev['shared-spaces'] = package({'shared-spaces': {TAB: entry(TAB, closed)}})['shared-spaces']
        plan = self.run_step('plan')
        self.assertEqual(plan['recovered'], 1)
        self.assertEqual(self.load(M['CATALOG']), saved)
        self.run_step('copy', plan['snapshot'])
        self.run_step('bind', plan['snapshot'])
        catalog = self.load(M['CATALOG'])['catalog']
        self.assertEqual(self.prod['shared-spaces']['values'], {})
        self.assertEqual(catalog['pending'], [])
        self.assertEqual(catalog['conflicts'][1], dict(profile=PROFILE, item=local, base=closed))
        self.assertTrue(catalog['remote'][1]['item']['removed'])

    def test_mixed_account(self):
        self.save(M['SETTINGS'], dict(account='different'))
        with self.assertRaises(Pause):
            self.run_step('plan')

    def test_conflicting_destination(self):
        self.prod = copy.deepcopy(self.dev)
        self.prod['shared-spaces']['values'][TAB]['payload'] = 'ZGlmZmVyZW50'
        with self.assertRaises(Pause):
            self.run_step('plan')

    def test_pending_upload(self):
        db = sqlite3.connect(self.db)
        db.execute('insert into outbox values(1)')
        db.commit()
        db.close()
        with self.assertRaises(Pause):
            self.run_step('plan')

    def test_other_mac_changed(self):
        approval = self.run_step('plan')['snapshot']
        self.dev['shared-spaces']['values'].clear()
        with self.assertRaises(Pause):
            self.run_step('copy', approval)
        self.assertIsNone(self.prod)

    def test_wrong_approval(self):
        with self.assertRaises(Pause):
            self.run_step('copy', 'different')
        self.assertIsNone(self.prod)

    def test_different_vault_tag(self):
        self.dev[ZONE]['fields'][ITEM] = encode(fields('newer'))
        with self.assertRaises(Pause):
            self.run_step('plan')

    def test_interruption_never_arms_sync(self):
        approval = self.run_step('plan')['snapshot']
        self.run_step('copy', approval)
        with patch.dict(Local.rebind.__globals__, {'atomic': lambda *args: self.fail_write()}):
            with self.assertRaises(OSError):
                self.run_step('bind', approval)
        self.assertFalse((self.root / M['MARKER']).exists())
        self.run_step('bind', approval)

    def fail_write(self):
        raise OSError('fixture write interrupted')


if __name__ == '__main__':
    unittest.main()
