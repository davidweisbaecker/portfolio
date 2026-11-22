# THI-Guthaben anzeigen

Zeigt das Guthaben deines THI-Hochschulausweises an – ohne NFC, über deinen
normalen THI-Login. Genau die Zahl, die auch die offizielle THI-App und
**Neuland Next** anzeigen.

## Warum nicht einfach die Karte ans iPhone halten?

Der THI-Ausweis nutzt einen Chiptyp (MIFARE Classic), dessen Daten
verschlüsselt sind. Das iPhone kann diesen Typ per NFC nicht so auslesen wie
die Mensakarten anderer Hochschulen. Das Guthaben liegt zwar auf dem Chip,
ist aber vom iPhone aus praktisch nicht lesbar.

Der Weg, der funktioniert – und den dein Kommilitone mit hoher
Wahrscheinlichkeit auch genommen hat: Das **Guthaben steht online bereit**.
Der THI-Webservice (`hiplan.thi.de`) gibt es nach dem Login heraus. Diese
beiden Varianten holen es dort ab:

- **A) iPhone-Kurzbefehl** – läuft direkt auf dem iPhone 14 Pro, kein Mac, kein
  Apple-Developer-Account. Empfohlen.
- **B) Skript** (`thi_guthaben.py`) – zum Ausprobieren am Computer oder als
  Fallback.

> **Deine Zugangsdaten bleiben bei dir.** Kennung und Passwort gehen per HTTPS
> ausschließlich an den THI-Server, an sonst niemanden. Es ist dein eigenes
> Konto, deine eigenen Daten – dasselbe, was die THI-App tut.

---

## A) iPhone-Kurzbefehl (empfohlen)

In der App **Kurzbefehle** (ist auf dem iPhone vorinstalliert) einen neuen
Kurzbefehl anlegen und diese Aktionen nacheinander hinzufügen. Über die Suche
unten findest du jede Aktion über den genannten Namen.

**1. „Inhalte von URL abrufen" (Login)**
- URL: `https://hiplan.thi.de/webservice/production2/index.php`
- Auf **Methode** tippen → `POST`
- **Anfragetext** → `Formular`
- Mit „Neues Feld" diese fünf Felder (jeweils Typ *Text*) anlegen:

  | Schlüssel  | Wert |
  |------------|------|
  | `service`  | `session` |
  | `method`   | `open` |
  | `format`   | `json` |
  | `username` | *deine THI-Kennung, z. B. `abc1234`* |
  | `passwd`   | *dein THI-Passwort* |

**2. „Wörterbuchwert abrufen"**
- Wert für `data` erhalten → aus *Inhalte von URL* (Ergebnis von Schritt 1)

**3. „Objekt aus Liste abrufen"**
- *Objekt am Index* → `1`  → das ist der Sitzungs-Token

**4. „Inhalte von URL abrufen" (Guthaben)**
- URL: `https://hiplan.thi.de/webservice/production2/index.php`
- Methode: `POST`, Anfragetext: `Formular`

  | Schlüssel | Wert |
  |-----------|------|
  | `service` | `thiapp` |
  | `method`  | `persdata` |
  | `format`  | `json` |
  | `session` | *das Objekt aus Schritt 3* |

**5. „Wörterbuchwert abrufen"** → Wert für `data` (aus Schritt 4)

**6. „Objekt aus Liste abrufen"** → *Objekt am Index* → `2`

**7. „Wörterbuchwert abrufen"** → Wert für `pcounter` (aus Schritt 6)

**8. „Ergebnis zeigen"** (oder „Mitteilung anzeigen")
- Text: `Guthaben: ` gefolgt vom *Wörterbuchwert* aus Schritt 7

Dem Kurzbefehl einen Namen geben (z. B. „Mensa-Guthaben") und mit ▶︎ testen.
Danach lässt er sich aufs Home-Display legen oder per „Hey Siri, Mensa-Guthaben"
aufrufen.

**Hinweise**
- Wird einer der Werte nicht als Wörterbuch/Liste erkannt, davor die Aktion
  „Wörterbuch aus Eingabe abrufen" einfügen.
- Index 1 = erstes Objekt (Kurzbefehle zählen ab 1): der Token ist `1`, der
  Datenblock mit dem Guthaben ist `2`.
- **Passwort-Sicherheit:** Steht das Passwort fest im Kurzbefehl, kann es jede
  Person sehen, die dein entsperrtes iPhone in die Kurzbefehle lässt. Wer das
  nicht will: beim Feld `passwd` oben „Bei Ausführung fragen" wählen – dann
  tippst du es bei jedem Aufruf ein.

---

## B) Skript am Computer

Nur Python 3.8+ nötig, keine Installation:

```bash
python3 thi_guthaben.py
# fragt Kennung + Passwort ab, zeigt das Guthaben

python3 thi_guthaben.py --watch 60
# aktualisiert alle 60 Sekunden

# oder Zugangsdaten über Umgebungsvariablen (Passwort nicht im Verlauf):
THI_USER=abc1234 python3 thi_guthaben.py
```

Als `curl`-Einzeiler im Terminal (ersetzt `KENNUNG`/`PASSWORT`):

```bash
TOKEN=$(curl -s https://hiplan.thi.de/webservice/production2/index.php \
  --data-urlencode service=session --data-urlencode method=open \
  --data-urlencode format=json --data-urlencode username=KENNUNG \
  --data-urlencode passwd=PASSWORT | python3 -c 'import sys,json;print(json.load(sys.stdin)["data"][0])')
curl -s https://hiplan.thi.de/webservice/production2/index.php \
  --data-urlencode service=thiapp --data-urlencode method=persdata \
  --data-urlencode format=json --data-urlencode session=$TOKEN \
  | python3 -c 'import sys,json;print("Guthaben:",json.load(sys.stdin)["data"][1]["pcounter"])'
```

### Tests

Der komplette Ablauf ist mit einer simulierten THI-Antwort abgedeckt und läuft
ohne echten Login:

```bash
python3 -m unittest test_thi_guthaben -v
```

---

## Gut zu wissen

- **Schon fertig in Neuland Next:** Die App **Neuland Next** (von Neuland
  Ingolstadt, gleicher Login) zeigt dieses Guthaben bereits unter den
  Studi-Infos an. Wenn du nichts selbst betreiben willst, ist das der
  Null-Aufwand-Weg.
- **Das Feld heißt technisch `pcounter`** (im THI-System als „Druckguthaben"
  geführt). Die THI beschreibt den Ausweis aber als *ein* Guthabenkonto für
  Mensa, Kopierer und Entgelte – es ist also dasselbe Geld, das du in der Mensa
  ausgibst. Falls du ganz sichergehen willst: einmal mit dem Betrag an der
  Mensakasse abgleichen.
- Baut die THI den Webservice irgendwann um, müssen eventuell die Feldnamen
  angepasst werden. Quelle der Felder ist die offene Doku von Neuland:
  `neuland.app/docs/thi-rest-api.md`.
