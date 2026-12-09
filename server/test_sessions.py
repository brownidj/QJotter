import hashlib
import sqlite3
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

from notefile_server import Api, ApiError, SESSION_SECONDS
from test_server import change


class PersistentSessionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.api = Api(Path(self.temp.name) / 'server.sqlite3', allow_registration=True)
        self.phone = self.login('alice@example.test', 'iPhone', create=True)
        self.mac = self.login('alice@example.test', 'Mac')
        self.bob = self.login('bob@example.test', 'Other account', create=True)

    def login(self, email, name, create=False):
        return self.api.handle('register' if create else 'login', {
            'email': email, 'password': 'test passphrase only',
            'deviceName': name, 'persistentSession': True})

    def renew(self, account):
        return self.api.handle('renew-session', {'refreshToken': account['refreshToken']})

    def assert_rejected(self, route, data, token=None):
        with self.assertRaises(ApiError) as error:
            self.api.handle(route, data, token)
        self.assertEqual(error.exception.status, 401)

    def test_sign_in_survives_a_year_and_rotates_access_without_changing_notebook(self):
        self.api.handle('sync', {'changes': [change('Saved note')]}, self.phone['token'])
        with self.api.connect() as db:
            stored = db.execute('SELECT refresh_hash FROM trusted_devices WHERE id=?', (self.phone['deviceId'],)).fetchone()[0]
        self.assertEqual(stored, hashlib.sha256(self.phone['refreshToken'].encode()).hexdigest())
        self.assertNotEqual(stored, self.phone['refreshToken'])
        future = time.time() + 365 * 24 * 60 * 60
        with patch('notefile_server.time.time', return_value=future):
            self.assert_rejected('sync', {'changes': []}, self.phone['token'])
            renewed = self.renew(self.phone)
            self.assertEqual(renewed['userId'], self.phone['userId'])
            self.assertEqual(renewed['deviceId'], self.phone['deviceId'])
            self.assertEqual(renewed['refreshToken'], self.phone['refreshToken'])
            self.assertNotEqual(renewed['token'], self.phone['token'])
            self.assertEqual(self.api.handle('sync', {'changes': []}, renewed['token'])['notes'][0]['text'], 'Saved note')

    def test_lost_renewal_reply_can_be_retried_and_old_access_is_invalidated(self):
        lost = self.renew(self.phone)
        saved = self.renew(self.phone)
        self.assert_rejected('sync', {'changes': []}, lost['token'])
        self.assert_rejected('sync', {'changes': []}, self.phone['token'])
        self.api.handle('sync', {'changes': []}, saved['token'])
        with self.api.connect() as db:
            self.assertEqual(db.execute('SELECT COUNT(*) FROM sessions WHERE device_id=?', (self.phone['deviceId'],)).fetchone()[0], 1)

    def test_devices_are_account_scoped_and_revocation_stops_access_and_renewal(self):
        devices = self.api.handle('devices', {}, self.phone['token'])['devices']
        self.assertEqual({d['id'] for d in devices}, {self.phone['deviceId'], self.mac['deviceId']})
        self.assertEqual([d['id'] for d in devices if d['current']], [self.phone['deviceId']])
        self.assertTrue(all('refreshToken' not in d and 'refresh_hash' not in d and 'token' not in d for d in devices))
        with self.assertRaises(ApiError) as error:
            self.api.handle('revoke-device', {'deviceId': self.bob['deviceId']}, self.phone['token'])
        self.assertEqual(error.exception.status, 404)
        self.api.handle('revoke-device', {'deviceId': self.mac['deviceId']}, self.phone['token'])
        self.assert_rejected('sync', {'changes': []}, self.mac['token'])
        self.assert_rejected('renew-session', {'refreshToken': self.mac['refreshToken']})
        self.api.handle('sync', {'changes': []}, self.phone['token'])
        self.renew(self.bob)

    def test_concurrent_renewal_cannot_resurrect_a_revoked_device(self):
        def renew_or_revoke(revoke):
            try:
                return self.api.handle('revoke-device', {'deviceId': self.phone['deviceId']}, self.mac['token']) if revoke else self.renew(self.phone)
            except ApiError as error:
                return {'status': error.status}
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(renew_or_revoke, (False, True)))
        self.assertEqual(results[1], {'ok': True})
        for token in (self.phone['token'], results[0].get('token')):
            self.assert_rejected('sync', {'changes': []}, token)
        self.assert_rejected('renew-session', {'refreshToken': self.phone['refreshToken']})

    def test_logout_revokes_device_even_after_access_expires(self):
        with self.api.connect() as db:
            db.execute('UPDATE sessions SET expires=0 WHERE device_id=?', (self.phone['deviceId'],))
        self.api.handle('logout', {'refreshToken': self.phone['refreshToken']}, self.phone['token'])
        self.assert_rejected('renew-session', {'refreshToken': self.phone['refreshToken']})
        self.api.handle('sync', {'changes': []}, self.mac['token'])

    def test_password_recovery_revokes_all_device_credentials_for_only_that_account(self):
        code = self.api.issue_password_reset(self.phone['email'])
        self.api.handle('reset-password', {'email': self.phone['email'], 'code': code, 'password': 'new test passphrase only'})
        for account in (self.phone, self.mac):
            self.assert_rejected('renew-session', {'refreshToken': account['refreshToken']})
            self.assert_rejected('sync', {'changes': []}, account['token'])
        self.renew(self.bob)

    def test_version_one_database_and_existing_sign_in_upgrade_without_data_loss(self):
        path = Path(self.temp.name) / 'legacy.sqlite3'
        with self.api.connect() as db:
            user = db.execute('SELECT * FROM users WHERE id=?', (self.phone['userId'],)).fetchone()
        legacy_token = 'legacy-test-access'
        with sqlite3.connect(path) as db:
            db.executescript('''CREATE TABLE users (id TEXT PRIMARY KEY,email TEXT UNIQUE NOT NULL,
                salt BLOB NOT NULL,password_hash BLOB NOT NULL,revision INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE sessions (token_hash TEXT PRIMARY KEY,user_id TEXT NOT NULL REFERENCES users(id),expires INTEGER NOT NULL);
                PRAGMA user_version=1;''')
            db.execute('INSERT INTO users VALUES (?,?,?,?,?)', tuple(user))
            db.execute('INSERT INTO sessions VALUES (?,?,?)', (hashlib.sha256(legacy_token.encode()).hexdigest(), user['id'], int(time.time()) + SESSION_SECONDS))
        migrated = Api(path)
        result = migrated.handle('sync', {'changes': [change('Legacy note')], 'persistentSession': True, 'deviceName': 'iPhone'}, legacy_token)
        upgraded = result['session']
        self.assertEqual(upgraded['token'], legacy_token)
        self.assertEqual(upgraded['userId'], user['id'])
        # Lost upgrade responses can also be retried with the saved legacy token.
        upgraded = migrated.handle('sync', {'changes': [], 'persistentSession': True}, legacy_token)['session']
        with migrated.connect() as db:
            db.execute('UPDATE sessions SET expires=0')
        renewed = migrated.handle('renew-session', {'refreshToken': upgraded['refreshToken']})
        self.assertEqual(migrated.handle('sync', {'changes': []}, renewed['token'])['notes'][0]['text'], 'Legacy note')
        self.assertEqual(Api(path).handle('devices', {}, renewed['token'])['devices'][0]['id'], upgraded['deviceId'])

    def test_older_clients_keep_the_original_lifetime_and_invalid_secrets_fail_closed(self):
        legacy = self.api.handle('login', {'email': self.phone['email'], 'password': 'test passphrase only'})
        self.assertNotIn('refreshToken', legacy)
        self.assertAlmostEqual(legacy['expiresAt'] - time.time(), SESSION_SECONDS, delta=2)
        for value in (None, '', 'wrong', 'x' * 257, 42, {}):
            self.assert_rejected('renew-session', {'refreshToken': value})
        self.assert_rejected('devices', {})
        self.assert_rejected('revoke-device', {'deviceId': self.phone['deviceId']})


if __name__ == '__main__':
    unittest.main()
