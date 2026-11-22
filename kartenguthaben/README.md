# Kartenguthaben

Zwei Werkzeuge rund ums Guthaben von Hochschul-/Mensakarten.

## → `thi-guthaben/` — für deine THI-Karte (das, was du brauchst)

Zeigt das Guthaben des **THI-Hochschulausweises** über den THI-Login an –
als iPhone-Kurzbefehl oder als kleines Skript. Der THI-Ausweis lässt sich am
iPhone **nicht** per NFC auslesen (Chiptyp MIFARE Classic, verschlüsselt); das
Guthaben kommt stattdessen aus dem THI-Webservice, bei dem sich auch die
offizielle THI-App und Neuland Next anmelden.

**Anleitung: [`thi-guthaben/README.md`](thi-guthaben/README.md)**

## → `CardCore/` — NFC-Leser für *andere* Hochschulen (Zugabe, nicht für die THI)

Ein sauber getesteter Swift-Kern, der das Guthaben von Mensakarten per NFC
liest, die auf **MIFARE DESFire** basieren (Systeme InterCard und Magna Carta –
verbreitet an vielen deutschen Hochschulen, u. a. TU Dresden, Uni Leipzig,
HAW Hamburg …). Dazu gehört ein Karten-Scanner und eine Guthaben-Suche für
unbekannte Kartenlayouts.

**Wichtig:** Für die **THI-Karte funktioniert das nicht** – die ist vom falschen
Chiptyp. CardCore ist hier als wiederverwendbarer, getesteter Baustein abgelegt,
falls mal eine DESFire-Karte einer anderen Hochschule gelesen werden soll. Auf
ein iPhone aufgespielt bräuchte es außerdem einen Mac und einen bezahlten
Apple-Developer-Account (nur der schaltet die NFC-Berechtigung frei).

Tests laufen ohne iPhone, mit einer simulierten Karte:

```bash
cd CardCore
swift test        # 44 Tests
```

(Ist kein Swift installiert, aber Docker vorhanden:
`docker run --rm -v "$PWD":/src -w /src swift:6.1-noble swift test`.)

---

Keines der Werkzeuge verändert jemals etwas auf einer Karte oder einem Konto –
sie lesen nur. Zugangsdaten bleiben auf deinem Gerät.
