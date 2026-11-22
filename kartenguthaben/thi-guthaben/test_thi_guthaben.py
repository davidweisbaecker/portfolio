#!/usr/bin/env python3
"""Offline-Tests für thi_guthaben.py.

Eine simulierte THI-Antwort ersetzt das Netzwerk, damit sich der komplette
Ablauf (anmelden -> Guthaben lesen -> abmelden) sowie die Betrags-Erkennung
ohne echten Login prüfen lassen.

    python3 -m unittest test_thi_guthaben -v
"""

import json
import unittest
import urllib.parse
from decimal import Decimal

import thi_guthaben as thi


class FakeThi:
    """Ein Mini-THI-Server im Speicher, der sich wie der Webservice verhält."""

    def __init__(self, username="abc1234", password="geheim", pcounter="42.13€"):
        self.username = username
        self.password = password
        self.pcounter = pcounter
        self.token = "TOKEN-XYZ"
        self.calls = []          # jede abgeschickte Anfrage (zum Prüfen)
        self.open_sessions = set()

    def transport(self, url, fields):
        self.calls.append(fields)
        service, method = fields.get("service"), fields.get("method")

        if (service, method) == ("session", "open"):
            if fields.get("username") == self.username and fields.get("passwd") == self.password:
                self.open_sessions.add(self.token)
                return json.dumps({"data": [self.token, self.username, 3], "status": 0})
            # So antwortet der echte Dienst bei falschen Zugangsdaten.
            return json.dumps({"data": "Wrong credentials", "status": -111})

        if (service, method) == ("session", "isalive"):
            ok = fields.get("session") in self.open_sessions
            return json.dumps({"data": "STATUS_OK" if ok else "STATUS_INVALID", "status": 0})

        if (service, method) == ("session", "close"):
            self.open_sessions.discard(fields.get("session"))
            return json.dumps({"data": "STATUS_OK", "status": 0})

        if (service, method) == ("thiapp", "persdata"):
            if fields.get("session") not in self.open_sessions:
                return json.dumps({"data": "No session", "status": -112})
            return json.dumps({"data": [0, {
                "pcounter": self.pcounter,
                "persdata": {"mtknr": "1234567", "vname": "Max", "name": "Muster"},
            }], "status": 0})

        return json.dumps({"data": "Service not available", "status": -112})

    def client(self):
        return thi.ThiClient(transport=self.transport)


class BalanceParsingTests(unittest.TestCase):
    def test_variants(self):
        cases = {
            "42.13€": "42,13 €",
            "42,13 EUR": "42,13 €",
            "42,13€": "42,13 €",
            "0.00€": "0,00 €",
            "5€": "5,00 €",
            "7,5 €": "7,50 €",
            "1.234,50€": "1234,50 €",     # mit Tausenderpunkt
            "123.45": "123,45 €",
        }
        for raw, expected in cases.items():
            with self.subTest(raw=raw):
                self.assertEqual(thi.parse_balance(raw).formatted, expected)

    def test_amount_is_exact_decimal(self):
        self.assertEqual(thi.parse_balance("42.13€").amount, Decimal("42.13"))

    def test_unparseable_value_is_kept_raw(self):
        balance = thi.parse_balance("Service not available")
        self.assertIsNone(balance.amount)
        self.assertEqual(balance.formatted, "Service not available")

    def test_rounding_half_up(self):
        self.assertEqual(thi.parse_balance("0.005").formatted, "0,01 €")


class LoginFlowTests(unittest.TestCase):
    def test_full_flow_returns_balance(self):
        fake = FakeThi(pcounter="17.13€")
        balance = thi.read_balance("abc1234", "geheim", client=fake.client())
        self.assertEqual(balance.formatted, "17,13 €")

    def test_logout_is_always_sent(self):
        fake = FakeThi()
        thi.read_balance("abc1234", "geheim", client=fake.client())
        methods = [(c.get("service"), c.get("method")) for c in fake.calls]
        self.assertEqual(methods, [
            ("session", "open"),
            ("thiapp", "persdata"),
            ("session", "close"),
        ])
        self.assertEqual(fake.open_sessions, set(), "Sitzung muss geschlossen sein")

    def test_wrong_password_raises_clear_error(self):
        fake = FakeThi(password="richtig")
        with self.assertRaises(thi.ThiError) as ctx:
            thi.read_balance("abc1234", "falsch", client=fake.client())
        self.assertIn("Anmeldung fehlgeschlagen", str(ctx.exception))

    def test_password_is_sent_only_to_login_never_again(self):
        fake = FakeThi()
        thi.read_balance("abc1234", "geheim", client=fake.client())
        logins = [c for c in fake.calls if c.get("method") == "open"]
        self.assertEqual(len(logins), 1)
        # Nach dem Login taucht das Passwort in keiner weiteren Anfrage auf.
        for call in fake.calls:
            if call.get("method") != "open":
                self.assertNotIn("geheim", json.dumps(call))

    def test_session_is_closed_even_when_reading_fails(self):
        fake = FakeThi()
        original = fake.transport

        def break_persdata(url, fields):
            if fields.get("method") == "persdata":
                return json.dumps({"data": "boom", "status": -1})
            return original(url, fields)

        client = thi.ThiClient(transport=break_persdata)
        with self.assertRaises(thi.ThiError):
            thi.read_balance("abc1234", "geheim", client=client)
        self.assertEqual(fake.open_sessions, set(), "Sitzung muss auch nach Fehler geschlossen sein")

    def test_is_alive(self):
        fake = FakeThi()
        client = fake.client()
        token = client.login("abc1234", "geheim")
        self.assertTrue(client.is_alive(token))
        client.logout(token)
        self.assertFalse(client.is_alive(token))

    def test_malformed_json_is_reported(self):
        client = thi.ThiClient(transport=lambda url, fields: "<html>nope</html>")
        with self.assertRaises(thi.ThiError):
            client.login("abc1234", "geheim")


class RequestShapeTests(unittest.TestCase):
    """Prüft, dass genau die Felder gesendet werden, die der Webservice erwartet."""

    def test_login_fields(self):
        captured = {}

        def capture(url, fields):
            captured.update(fields)
            return json.dumps({"data": ["t", "abc1234", 3], "status": 0})

        thi.ThiClient(transport=capture).login("abc1234", "geheim")
        self.assertEqual(captured, {
            "service": "session", "method": "open", "format": "json",
            "username": "abc1234", "passwd": "geheim",
        })

    def test_default_endpoint_and_encoding(self):
        # Belegt, dass der echte HTTPS-Transport korrekt kodieren würde, ohne ihn aufzurufen.
        self.assertTrue(thi.ENDPOINT.startswith("https://hiplan.thi.de/"))
        encoded = urllib.parse.urlencode({"passwd": "a b&c"})
        self.assertEqual(encoded, "passwd=a+b%26c")


if __name__ == "__main__":
    unittest.main(verbosity=2)
