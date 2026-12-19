# TypeType-tvOS – Testergebnisse – v1.24.0

Test on the actual Apple TV with the current main revision and matching Go server.
Enable server admin AI labels and Return YouTube Dislike if applicable. Optional
provider/feature tests with no test data should be marked n/a, not passed.

## 1. Server und Einstellungen
- [ ] 1.1 – Client-Git-Revision und laufenden Go-Server v1.24.0 prüfen.
- [ ] 1.2 – KI-Filter nur bei aktivierter Serverfunktion sichtbar.
- [ ] 1.3 – KI-Filter ändern, Einstellungen neu öffnen, Web-Wert vergleichen.
- [ ] 1.4 – Als KI-markiertes bekanntes Video bei aktivem Filter nicht mehr in gefilterten Listen; nach Deaktivieren erscheint es wieder.
- [ ] 1.5 – Like-Zahl und Dislike-Schätzwert direkt in den jeweiligen Daumen-Buttons; unbekannte Werte nicht anzeigen; Like/Dislike unabhängig toggeln.

## 2. Abonnements
- [ ] 2.1 – Feed bei ausstehendem Serveraufbau zeigt Fortschritt und lädt anschließend.
- [ ] 2.2 – Abonnements beim Scrollen nicht automatisch austauschen.
- [ ] 2.3 – Neue Feedgeneration: nach bis zu 90 s erscheint „Neue Videos“; manuell aktualisieren.
- [ ] 2.4 – Pagination, Gruppen, Datum, Sortierung und Gesehen-Filter unverändert.
- [ ] 2.5 – Vom ersten Filter nach links ins Hauptmenü, nach rechts zurück auf die zuletzt fokussierte Kachel.

## 3. Bibliothek und Links
The server stores `library` and `sidebar` independently. The v1.24 web
interface edits only `sidebar`; it does not display the app Library layout.
- [ ] 3.1 – Kleines Zahnrad neben Bibliothek in der Unternavigation öffnen; kein Layout-Button in den einzelnen Listen.
- [ ] 3.2 – Layout am TV bearbeiten (Pfeile, Auge, Speichern); von beiden unteren Buttons nach oben in die letzte Zeile navigieren.
- [ ] 3.3 – Ausgewählten Bereich ausblenden; Fokus wechselt auf sichtbaren Bereich.
- [ ] 3.4 – App neu starten: Layout bleibt; optional authentifizierten GET /api/settings/layouts/library prüfen, fremde Bereiche bleiben erhalten. Web-Seitenleiste bleibt unverändert.
- [ ] 3.5 – Bestehende Playlist-Mitgliedschaft nach Änderung im Web nicht doppelt hinzufügen.
- [ ] 3.6 – Normale Textsuche und eingefügten YouTube-Videolink prüfen.
- [ ] 3.7 – YouTube-Kanal- und Playlist-Link öffnen.
- [ ] 3.8 – Optional: direkte Bilibili-/Nico-/TypeType-Links prüfen.

## 4. Wiedergabe
- [ ] 4.1 – VOD-Direktstart aus Kachel und Details; Qualität/Codec wie eingestellt.
- [ ] 4.2 – Weitersehen, Neustart bei 0 und schnelle Seeks inklusive Vorschau.
- [ ] 4.3 – Tatsächlichen Pufferaufbau über mehrere Minuten kontrollieren; Einstellungen unverändert.
- [ ] 4.4 – Pause mindestens 30 Minuten, danach ohne Neuladen weiter; anschließend Seek.
- [ ] 4.5 – YouTube-Video mit Endscreen: Karten anzeigen, auswählen; ausgeblendete Einstellung respektieren.
- [ ] 4.6 – Livestream testen (falls verfügbar); nicht spielbare/anmeldepflichtige Videos verständlich melden.
- [ ] 4.7 – OSD-Fade-in/-out, zweimal Back, kleine Daumen mit kompakten Zählerwerten, Playlist-Aktionen und Wischgesten; beim Video-Wechsel keine alten Zähler.
- [ ] 4.8 – Ansehen fortsetzen: als angesehen markieren und sofort OK / Play-Pause.

## 5. An Apple TV senden (optional)
The v1.24 web client does not expose a TypeType remote sender. Use an
authenticated same-account API client or the browser developer console;
a direct browser navigation omits the Authorization bearer token.
- [ ] 5.1 – Geräteeinstellung einschalten; authentifizierter GET /api/remote/devices im selben Konto sieht Apple TV.
- [ ] 5.2 – POST /api/remote/devices/{deviceId}/commands mit kind open und Video-URL: startet; erstes Video zeigt Titel nach Metadaten.
- [ ] 5.3 – Zwei Videos anhängen, eines als Nächstes einfügen; laufendes Video wird nicht neu gestartet.
- [ ] 5.4 – Nächstes/vorheriges Video, Ende und Back in der temporären Queue.
- [ ] 5.5 – Bei laufendem lokalem Video: Sendebefehl wird erst nach Rückkehr übernommen.
- [ ] 5.6 – Konto wechseln, App in Hintergrund, Empfang ausschalten; kein Empfang aus altem Konto.
- [ ] 5.7 – Geräte-API-Status/aktuelle Position und Wiederverbindung nach Serverneustart prüfen.
- [ ] 5.8 – `open` mit eigener Playlist `/playlists/{uuid}`; gesamte Liste und OSD-Zähler prüfen.
- [ ] 5.9 – `open` mit `/watch?v=…&list={uuid}`; am ausgewählten Video starten, nächste/vorherige Reihe prüfen.
- [ ] 5.10 – `open` mit öffentlicher YouTube-Playlist und `watch?v=…&list=…`; Folgeseiten, Reihenfolge und Startposition prüfen.
- [ ] 5.11 – `pause` zweimal, `play` zweimal: absolute Befehle, kein Toggle; auch bei lokal gestarteten Videos.
- [ ] 5.12 – `seek` mit `positionMs` innerhalb/außerhalb des Puffers; pausiert bleiben, danach `play`; mehrere schnelle absolute Seeks.
- [ ] 5.13 – Während eines Playlist-Ladevorgangs ein anderes `open` schicken; nur das neue Ziel darf starten. Gerät bei deaktiviertem Empfang/Kontowechsel nicht fernsteuerbar.
- [ ] 5.14 – GET `/api/remote/devices` zeigt Titel, Laufzeit, Video-URL, Position, playing auch beim direkten Start aus einer URL ohne Metadaten; nach Back wieder home.

Erfolgreich: ___ / ___

Bemerkungen:
