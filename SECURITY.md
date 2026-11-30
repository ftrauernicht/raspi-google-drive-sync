# Sicherheit

## Eine Lücke melden

Bitte **nicht als öffentliches Issue.** Nutzen Sie bei GitHub die private
Meldung: *Security → Report a vulnerability*. Die Funktion ist für dieses
Repository eingeschaltet; was Sie dort schreiben, sieht nur ich.

Dies ist ein Satz Skripte für einen einzelnen Raspberry Pi, kein Produkt mit
Bereitschaftsdienst. Eine Antwort kann ein paar Tage dauern. Ein Dankeschön
gibt es trotzdem.

## Welche Stände gepflegt werden

Nur `main` und das jeweils neueste Release. Älteres wird nicht nachgepflegt —
wer eine Lücke findet, findet sie bitte gegen `main`.

## Angriffsfläche

Diese Skripte laufen als `systemd`-Dienste auf einem Gerät, das **Zugang zu
einem Google-Konto hat**. Das ist die ganze Angriffsfläche, und sie liegt nicht
im Netz, sondern auf dem Gerät:

- **Zugangsdaten.** `rclone` hält sein Token in seiner eigenen Konfiguration
  außerhalb dieses Projekts. Hier steht keines — und soll auch keines
  stehen. [`config.env.example`](config.env.example) enthält ausschließlich
  Platzhalter: keinen echten Rechnernamen, keine echte Adresse, kein echtes
  Geheimnis.
- **Umfang des Tokens.** Die Zugangsdaten des Geräts sind bewusst so erteilt,
  dass es **nicht nach Drive zurückschreiben** kann. Ein Abfluss kostet dann
  Lesezugriff, nicht die Sicherungen.
- **Rechte der Dienste.** Die Einheiten unter [`systemd/`](systemd/) und die
  Skripte unter [`scripts/`](scripts/) greifen auf fremde Laufwerke,
  `mergerfs`, `apt` und `dpkg` zu. Wer diese Dateien ändern darf, hat das
  Gerät.
- **Kein Dienst lauscht.** Es wird kein Port geöffnet und keine Oberfläche
  bereitgestellt. Von außen ist hier nichts erreichbar.

Was **nicht** zur Angriffsfläche gehört: die Daten in Google Drive selbst. Die
Rechteverwaltung dort ist Googles Sache, nicht die dieses Projekts.

## Was dafür getan ist

| Maßnahme | Wo |
|---|---|
| Keine echten Werte im Repository, nur Platzhalter | `config.env.example` |
| Geheimnis-Suche bei jedem Lauf, auch über die ganze Historie | `.github/workflows/security.yml` |
| Skripte werden geprüft, nicht nur abgelegt | `.github/workflows/validate.yml`, `tests/` |
| Abhängigkeiten der Workflows: Dependabot wöchentlich | `.github/dependabot.yml` |
| Dependabot-Sicherheitswarnungen und private Meldung | Repository-Einstellungen |

Wenn Sie in der Historie dieses Projekts ein Geheimnis finden, das
versehentlich hineingeraten ist: das ist genau der Fall für die private Meldung
oben. Bitte nennen Sie den Commit, nicht den Wert.
