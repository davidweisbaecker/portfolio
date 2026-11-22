#!/usr/bin/env python3
"""Zeigt das Guthaben deines THI-Hochschulausweises.

Das Guthaben liegt auf dem Chip verschlüsselt und ist vom iPhone per NFC nicht
lesbar. Dieselbe Zahl liefert aber der THI-Webservice, bei dem sich auch die
offizielle THI-App und die Neuland-App anmelden. Dieses Skript meldet sich mit
DEINEM THI-Login an, liest dein Guthaben und meldet sich wieder ab.

Deine Zugangsdaten bleiben auf deinem Gerät. Sie gehen per HTTPS nur an den
THI-Server (hiplan.thi.de) – an sonst niemanden.

Aufruf:
    python3 thi_guthaben.py              # fragt Kennung + Passwort ab
    python3 thi_guthaben.py --watch 60   # alle 60 s neu abfragen
    THI_USER=abc1234 python3 thi_guthaben.py   # Kennung aus Umgebungsvariable

Nur Python-Standardbibliothek, keine Installation nötig (Python 3.8+).
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
from typing import Callable, Optional

# Der dokumentierte Produktions-Endpunkt des THI-Webservice.
ENDPOINT = "https://hiplan.thi.de/webservice/production2/index.php"
# Ein nativer (Nicht-Browser-)User-Agent; der Webservice erwartet einen solchen.
USER_AGENT = "thi-guthaben/1.0"
TIMEOUT_SECONDS = 20

# Eine Funktion, die ein Formular abschickt und die Antwort als Text zurückgibt.
# Standardmäßig echtes HTTPS; die Tests setzen hier eine simulierte Karte ein.
Transport = Callable[[str, dict], str]


class ThiError(Exception):
    """Der Webservice hat die Anfrage inhaltlich abgelehnt (z. B. falsches Passwort)."""


class NetworkError(Exception):
    """Die Verbindung zum Webservice ist gescheitert."""


def _https_post(url: str, fields: dict) -> str:
    body = urllib.parse.urlencode(fields).encode("utf-8")
    request = urllib.request.Request(
        url,
        data=body,
        headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "Accept": "application/json",
            "User-Agent": USER_AGENT,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
            return response.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", errors="replace")[:200]
        raise NetworkError(f"Server antwortete mit HTTP {error.code}: {detail}") from error
    except urllib.error.URLError as error:
        raise NetworkError(f"Keine Verbindung zu {urllib.parse.urlparse(url).hostname}: {error.reason}") from error


@dataclass
class ThiClient:
    """Dünne Hülle um den THI-Webservice: anmelden, abfragen, abmelden."""

    transport: Transport = _https_post
    endpoint: str = ENDPOINT

    def _call(self, params: dict) -> dict:
        raw = self.transport(self.endpoint, params)
        try:
            payload = json.loads(raw)
        except json.JSONDecodeError as error:
            raise ThiError(f"Antwort war kein JSON: {raw[:200]!r}") from error
        if not isinstance(payload, dict) or "status" not in payload:
            raise ThiError(f"Unerwartete Antwort: {raw[:200]!r}")
        return payload

    def login(self, username: str, password: str) -> str:
        """Öffnet eine Sitzung und gibt den Sitzungs-Token zurück."""
        payload = self._call({
            "service": "session",
            "method": "open",
            "format": "json",
            "username": username,
            "passwd": password,
        })
        # status 0 und ein Token im ersten Datenfeld bedeuten Erfolg.
        data = payload.get("data")
        if payload.get("status") != 0 or not isinstance(data, list) or not data or not data[0]:
            raise ThiError("Anmeldung fehlgeschlagen – stimmen Kennung und Passwort? "
                           "(Dieselben wie im THI-Portal / in der THI-App.)")
        return str(data[0])

    def is_alive(self, session: str) -> bool:
        try:
            payload = self._call({"service": "session", "method": "isalive",
                                  "format": "json", "session": session})
        except (ThiError, NetworkError):
            return False
        return payload.get("data") == "STATUS_OK"

    def personal_data(self, session: str) -> dict:
        """Liefert den persdata-Block inkl. pcounter (Guthaben)."""
        payload = self._call({"service": "thiapp", "method": "persdata",
                              "format": "json", "session": session})
        data = payload.get("data")
        if payload.get("status") != 0 or not isinstance(data, list) or len(data) < 2 \
                or not isinstance(data[1], dict):
            raise ThiError("Konnte die persönlichen Daten nicht lesen "
                           "(Sitzung abgelaufen oder Dienst nicht verfügbar).")
        return data[1]

    def logout(self, session: str) -> None:
        try:
            self._call({"service": "session", "method": "close",
                        "format": "json", "session": session})
        except (ThiError, NetworkError):
            pass  # Abmelden ist best effort; die Sitzung verfällt ohnehin von selbst.


@dataclass
class Balance:
    """Das ausgelesene Guthaben."""
    amount: Optional[Decimal]  # None, wenn der Rohwert nicht als Zahl lesbar war
    raw: str

    @property
    def formatted(self) -> str:
        if self.amount is None:
            return self.raw.strip() or "(unbekannt)"
        cents = int((self.amount * 100).to_integral_value(rounding="ROUND_HALF_UP"))
        sign = "−" if cents < 0 else ""
        cents = abs(cents)
        return f"{sign}{cents // 100},{cents % 100:02d} €"


def parse_balance(pcounter: str) -> Balance:
    """Wandelt den pcounter-Rohwert (z. B. '42.13€' oder '42,13 EUR') in einen Betrag."""
    text = str(pcounter)
    cleaned = (text.replace("€", "").replace("EUR", "").replace("eur", "")
               .replace("\xa0", " ").strip())
    # Dezimaltrenner vereinheitlichen: Komma -> Punkt, Tausenderpunkte raus.
    if "," in cleaned and "." in cleaned:
        cleaned = cleaned.replace(".", "").replace(",", ".")
    else:
        cleaned = cleaned.replace(",", ".")
    cleaned = cleaned.replace(" ", "")
    try:
        return Balance(amount=Decimal(cleaned), raw=text)
    except (InvalidOperation, ValueError):
        return Balance(amount=None, raw=text)


def read_balance(username: str, password: str, client: Optional[ThiClient] = None) -> Balance:
    """Kompletter Ablauf: anmelden, Guthaben lesen, abmelden."""
    client = client or ThiClient()
    session = client.login(username, password)
    try:
        person = client.personal_data(session)
    finally:
        client.logout(session)
    if "pcounter" not in person:
        raise ThiError("Im Datensatz ist kein Guthaben-Feld (pcounter) enthalten.")
    return parse_balance(person["pcounter"])


def _credentials(args: argparse.Namespace) -> tuple[str, str]:
    username = args.user or os.environ.get("THI_USER")
    password = os.environ.get("THI_PASSWORD")
    if not username:
        username = input("THI-Kennung (z. B. abc1234): ").strip()
    if not password:
        import getpass
        password = getpass.getpass("THI-Passwort (bleibt verborgen): ")
    if not username or not password:
        print("Kennung und Passwort werden benötigt.", file=sys.stderr)
        raise SystemExit(2)
    return username, password


def main(argv: Optional[list] = None) -> int:
    parser = argparse.ArgumentParser(description="Zeigt dein THI-Hochschulausweis-Guthaben.")
    parser.add_argument("-u", "--user", help="THI-Kennung (sonst Abfrage oder $THI_USER)")
    parser.add_argument("--watch", type=int, metavar="SEKUNDEN",
                        help="wiederholt die Abfrage alle N Sekunden")
    args = parser.parse_args(argv)

    username, password = _credentials(args)

    def show() -> int:
        try:
            balance = read_balance(username, password)
        except ThiError as error:
            print(f"✗ {error}", file=sys.stderr)
            return 1
        except NetworkError as error:
            print(f"✗ Netzwerkfehler: {error}", file=sys.stderr)
            return 1
        stamp = time.strftime("%H:%M:%S")
        print(f"[{stamp}]  Guthaben: {balance.formatted}")
        return 0

    if args.watch:
        print(f"Aktualisiere alle {args.watch} s – mit Strg+C beenden.")
        try:
            while True:
                show()
                time.sleep(args.watch)
        except KeyboardInterrupt:
            print("\nBeendet.")
            return 0
    return show()


if __name__ == "__main__":
    raise SystemExit(main())
