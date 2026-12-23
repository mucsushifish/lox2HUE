# lox2HUE

LoxBerry-Plugin, das Philips-Hue-Lampen mit Werten aus Loxone steuert. In Loxone können direkt MQTT-Ausgänge mit den Lampenbausteinen (Lichtsteuerung) in Loxone verbunden werden. Die HUE-PicoC-Programme sind nicht mehr nötig. Außerdem wird so die REST-API v2 von HUE angesprochen, die mit Verschlüsselung und Eventstreams zukunftsfähig ist. V1-API ist für alte Bridges noch als Backup auswählbar.

## Funktionen

Die Umrechnung von den Loxone RGB-%-Werten in HUE-Werte. Unterstützt werden der Loxone-RGB-Wert (R + G×1000 + B×1000000, je 0–100 %), Lumitech-Werte (ab 200000000, Helligkeit und Kelvin), Dimmer, Dimmer mit Glühbirnen-Kennlinie und Ein/Aus. Ziele sind einzelne Lampen oder Hue-Gruppen.

Für Lampen, deren Strom Loxone schaltet oder die an einem Zwischenstecker hängen, sendet das Plugin nach dem Einschalten eine Befehls-Salve, bis die Lampe hochgefahren ist. Mit API v2 meldet die Bridge per Event, wann eine Lampe wieder verbunden ist. Dann geht der Befehl sofort raus, gefolgt von zwei Bestätigungen nach 1 und 3 Sekunden, und die restliche Salve entfällt. Die Salve bleibt für den Fall nötig, dass Strom nur kurz aus war: Die Bridge bemerkt eine stromlose Lampe erst nach etwa 20 bis 30 Sekunden (beobachtet an einer echten Bridge, Firmware 1978545030). Zwischenstecker-Lampen werden zusätzlich überwacht und bei abweichendem Zustand nachgeführt, höchstens dreimal bis zum nächsten Befehl aus Loxone. Wiederholte AUS-Befehle werden 30 Sekunden lang unterdrückt.

Zusätzlich gibt es Kanäle für eine Lichtwecker-Funktion. Hiermit wird die HUE-Lampe langsam über einen einstellbaren Zeitraum von Aus auf einen ebenfalls einstellbaren Zielwert hochgefahren. Ein Lichtwecker-Kanal ist mit einem Lampen-Kanal verknüpft und wird in Loxone mit dem Ausgang A des Wecker-Bausteins verbunden. Solange dort 1 anliegt, fährt das Plugin die Lampe innerhalb der eingestellten Hochfahrzeit linear von 0 auf die Zielfarbe hoch (höchstens ein Befehl pro Sekunde, nur wenn sich der Wert ändert) und hält sie dann. Bei 0 geht die Lampe aus, die Leuchtdauer bestimmt also die Buzzer-Dauer im Baustein. Sendet Loxone während der Routine selbst einen Wert an den Lampen-Kanal, endet die Routine ohne Ausschalten, `alloff` beendet alle laufenden Routinen. Ein Neustart des Daemons beendet eine laufende Routine.

Die Bridge wird über eine Treiberschicht angesprochen. Standard ist die Hue API v2 (HTTPS) mit Event-Stream: Zustandsänderungen und die Erreichbarkeit der Lampen kommen sofort von der Bridge, statt dass das Plugin sie abfragt. Für die runde Bridge der ersten Generation gibt es einen Treiber für die API v1. Weitere Treiber, etwa für Zigbee2MQTT, können später ergänzt werden.

Beim Überblenden sendet Loxone oft schneller, als eine Bridge Befehle annimmt. Wartet für einen Kanal schon ein Wert, wird er durch den neueren ersetzt, damit die Lampen nicht nachlaufen. Das betrifft nur Zwischenwerte von Lampen- und Gruppen-Kanälen. Ein AUS vor dem nächsten Einschalten, Szenen, Lichtwecker und `alloff` werden immer ausgeführt.

## Mehrere Bridges

Im Abschnitt Hue-Bridges lassen sich mehrere Bridges anlegen, jede mit eigener ID, Schnittstelle, Adresse und eigenem API-Benutzer. Jeder Kanal gehört zu genau einer Bridge (Spalte Bridge), die Lampen- und Gruppennummern gelten für diese Bridge. Kanal-IDs sind über alle Bridges eindeutig, Loxone sendet also wie bisher an `<topic>/<kanal>`. `alloff` schaltet die Lampen aller Bridges aus.

Der Dienst betreibt je Bridge einen eigenen Treiber mit eigenem Event-Stream und eigener Salven-/Überwachungslogik. Im Log steht vor jeder Meldung `[Bridge <id> (<name>)]`, sobald mehr als eine Bridge eingerichtet ist.

Ältere Konfigurationen mit nur einer Bridge werden ohne Änderung übernommen: die Bridge bekommt die ID `1`, alle Kanäle gehören zu ihr. Beim Speichern schreibt die Oberfläche die erste Bridge zusätzlich in das alte Feld `bridge`.

Hinweis: Die Treiber sprechen die Bridges nacheinander an. Ist eine Bridge nicht erreichbar, verzögern ihre Zeitüberschreitungen (3 Sekunden je Anfrage) auch die Befehle an die andere Bridge.

## Voraussetzungen

LoxBerry 4.0 oder neuer, weil die Weboberfläche das LoxBerry Design System nutzt. Für die API v2 eine eckige Hue-Bridge mit Firmware ab 1948086000 oder die Bridge Pro.

## Installation

Das Repository als ZIP herunterladen und in LoxBerry unter Plugin-Verwaltung installieren. Danach in der Plugin-Seite die IP-Adresse der Bridge eintragen, den Knopf auf der Bridge drücken, auf Koppeln klicken und speichern.

## Automatische Updates

Ab Version 0.2.3 bietet das Plugin automatische Updates an (in 0.2.3.1 bis 0.2.3.3 waren sie abgeschaltet, ab 0.2.4 wieder an). Die erste Version mit automatischen Updates muss einmal von Hand installiert werden, danach lässt sich in der LoxBerry-Plugin-Verwaltung wählen, ob LoxBerry nur benachrichtigt oder Releases bzw. Pre-Releases selbst installiert. LoxBerry prüft einmal täglich `release.cfg` und `prerelease.cfg` aus dem main-Branch.

Ablauf für ein neues Release:

1. `VERSION` in `plugin.cfg` erhöhen und nach main mergen.
2. Auf GitHub ein Release mit dem Tag `v<Version>` auf main erstellen (bei einer Testversion „Set as a pre-release“ anhaken).
3. Erst danach in `release.cfg` (bzw. `prerelease.cfg`) `VERSION`, `ARCHIVEURL` und `INFOURL` auf die neue Version setzen und nach main bringen.

`ARCHIVEURL` zeigt auf das Quellcode-Archiv des Tags, ein eigenes ZIP muss nicht hochgeladen werden.

Die Einstellungen bleiben bei jedem Update erhalten: `preupgrade.sh` sichert `lox2hue.json`, bevor LoxBerry den alten Plugin-Ordner löscht, `postupgrade.sh` spielt sie danach zurück. Konfigurationen mit nur einer Bridge liest das Plugin weiterhin als Bridge `1`.

Versionsnummern immer dreistellig vergeben (`0.2.4`, Testversionen `0.3.0-beta.1`). LoxBerry vergleicht nach SemVer; vierstellige Nummern wie `0.2.3.3` vergleicht es nur noch ohne Zusatz, gegen `0.3.0-beta.1` liefert der Vergleich kein Ergebnis und das Update unterbleibt.

## Anbindung in Loxone

Je Lampe ein virtueller Ausgang, der den Wert an den LoxBerry schickt (MQTT-Bridge 

Empfohlen ist UDP an das MQTT-Gateway des LoxBerry (Standardport 11884). Befehl je Kanal:

    lox2hue/<Kanal> <v>

Also "virtueller Ausgang Befehl", als Analogausgang (Digitalausgang abwählen), bei "Befehl bei ein" eintragen: lox2hue/1 <v>  (für den ersten Kanal etc.), bei "Befehl bei aus" kann man eintragen: lox2hue/1 0 (muss aber nicht, da ja Loxone dann RGB=0 sendet)

Alternativ HTTP, Adresse `http://<loxberry>` und Befehl:

    /plugins/lox2hue/set.cgi?ch=<Kanal>&v=<v>

Alle Lampen schaltet der Kanal `alloff` mit einem Wert ungleich 0 aus.

## Lichtwecker

Anbindung an den Wecker-Baustein in Loxone (Ausgang A). Buzzertime auf gewünschte Leuchtdauer einstellen (Achtung: in Sekunden umrechnen), mit Befehlsausgang für MQTT verbinden (z. B. erster Wecker-Kanal w1: Befehl bei ein: lox2hue/w1 <v>).


## Szenen

Szenen-Kanäle rufen Hue-Szenen eines Raums oder einer Zone auf. Ein Szenen-Kanal gehört zu einem Raum bzw. einer Zone, in seiner Tabellenzeile bekommt jede Szene dieses Raums eine Nummer von 1 bis 99. Loxone schickt die Nummer an `lox2hue/<Kanal>`, das Plugin ruft die zugehörige Szene auf (API v2: `recall` mit `active`, API v1: `scene` in der Gruppen-Aktion). 0 schaltet den Raum bzw. die Zone aus, negative Werte werden ignoriert, Nummern ohne Szene landen als Warnung im Log.

Passend dazu ist der Ausgang M (aktuelle Stimmung) der Lichtsteuerung in Loxone: Er liefert die Nummer der aktiven Stimmung, 0 bei Aus und negative Werte für benutzerdefinierte oder gemischte Stimmungen. Vergibt man in lox2HUE die Nummern der Loxone-Stimmungen, folgt der Hue-Raum der Lichtsteuerung. Virtueller Ausgang wie bei den Lampen, z. B. `lox2hue/s1 <v>`.

Mit „Lampen einlesen“ lädt die Seite auch die Szenen, „Kanäle für alle Räume mit Szenen“ legt je Raum bzw. Zone mit Szenen einen Kanal an und nummeriert die Szenen alphabetisch. Nach einem Szenenaufruf vergisst das Plugin den letzten Loxone-Befehl der Lampen dieses Raums, damit Salve und Überwachung die Szene nicht mit alten Werten überschreiben.

## Rückmeldungen nach MQTT

Mit API v2 veröffentlicht der Dienst, was die Bridge meldet, je Wert ein Topic unter `<topic>/state/<bridge>/` (abschaltbar unter Loxone-Anbindung, Standard ist an). In der Tabelle fehlt dieses Präfix:

| Topic | Bedeutung | Werte |
|---|---|---|
| `light/<name>/on` | Lampe an | 0 / 1 |
| `light/<name>/bri` | Helligkeit | 0–100 % |
| `light/<name>/kelvin` | Farbtemperatur | ca. 2000–6500 K, 0 = Farbe statt Weiß |
| `light/<name>/x`, `light/<name>/y` | Farbort (CIE xy) | 0–1 |
| `light/<name>/online` | Lampe für die Bridge erreichbar | 0 / 1 |
| `group/<name>/on` | Raum/Zone an, wie die Bridge es meldet | 0 / 1 |
| `group/<name>/bri` | Helligkeit des Raums, wie die Bridge sie meldet | 0–100 % |
| `sensor/<name>/motion` | Bewegung | 0 / 1 |
| `sensor/<name>/temperature` | Temperatur | °C, eine Nachkommastelle |
| `sensor/<name>/lux` | Helligkeit | Lux |
| `sensor/<name>/contact` | Kontakt (Tür/Fenster) | 1 geschlossen, 0 offen |
| `sensor/<name>/tamper` | Sabotage | 1 manipuliert, 0 normal |
| `sensor/<name>/battery` | Batteriestand | 0–100 % |
| `sensor/<name>/battery_state` | Batteriezustand | 0 normal, 1 schwach, 2 kritisch |
| `sensor/<name>/online` | Gerät für die Bridge erreichbar | 0 / 1 |
| `sensor/<name>/button<n>` | Taste n des Geräts (Impuls, nach 0,3 s wieder 0) | 1 gedrückt, 2 gehalten, 3 kurz losgelassen, 4 lang losgelassen, 5 Doppelklick, 6 lang gedrückt |
| `sensor/<name>/rotary` | Drehregler (Impuls, nach 0,3 s wieder 0) | Schritte, + im Uhrzeigersinn, − dagegen |

`<name>` ist bei `light` der Lampenname, bei `group` der Raum oder die Zone (`all` = alle Lampen der Bridge), bei `sensor` der Gerätename aus der Hue-App. Beispiel: `lox2hue/state/1/sensor/flur/motion`.

Die Namen stammen aus der Hue-App, klein geschrieben, Umlaute ausgeschrieben, andere Zeichen als `_`; gleiche Namen bekommen `_2`, `_3`. Zustände werden retained und nur bei Änderung gesendet, beim Start und nach jeder Unterbrechung des Event-Streams liest der Dienst alles neu. Taster und Drehregler senden einen Impuls: Ereigniscode (1 gedrückt, 2 gehalten, 3 kurz losgelassen, 4 lang losgelassen, 5 Doppelklick, 6 lang gedrückt) bzw. Schritte mit Vorzeichen, nach 0,3 Sekunden 0. `battery_state`: 0 normal, 1 schwach, 2 kritisch.

Der Dienst schreibt `mqtt_subscriptions.cfg` mit `<topic>/state/#` in seinen Konfigurationsordner. Das MQTT-Gateway von LoxBerry liest diese Datei und schickt geänderte Werte an den Miniserver, dort heißt der virtuelle Eingang wie das Topic mit `_` statt `/` (z. B. `lox2hue_state_1_sensor_flur_motion`). Die Seite zeigt unter „Rückmeldungen (MQTT)“ alle zuletzt veröffentlichten Werte mit diesem Namen.

Hinweis: Die Lichtsteuerung von Loxone hat keinen Eingang für einen Ist-Zustand. Änderungen aus der Hue-App erscheinen deshalb nicht im Baustein, sondern nur in diesen eigenen Eingängen. Benennt man ein Gerät in der Hue-App um, kommen die Werte unter dem neuen Namen; die alten retained Topics bleiben im Broker stehen.

## Aufbau

    bin/lox2hued.pl                    Daemon: MQTT-Eingang, Hauptschleife
    bin/lib/Lox2Hue/Convert.pm         Umrechnung Loxone -> Lampenbefehl
    bin/lib/Lox2Hue/Controller.pm      Salve, Überwachung, Zustand je Lampe
    bin/lib/Lox2Hue/MultiController.pm ein Controller je Bridge, Verteilung der Kanäle
    bin/lib/Lox2Hue/Bridges.pm         Bridge-Liste aus der Konfiguration (auch altes Format)
    bin/lib/Lox2Hue/Queue.pm           Warteschlange, überspringt veraltete Werte
    bin/lib/Lox2Hue/Wakeup.pm          Lichtwecker
    bin/lib/Lox2Hue/Scenes.pm          Szenen-Kanäle
    bin/lib/Lox2Hue/State.pm           Rückmeldungen nach MQTT
    bin/lib/Lox2Hue/Driver/HueV2.pm    Treiber Hue API v2 (+ EventStream.pm)
    bin/lib/Lox2Hue/Driver/HueV1.pm    Treiber Hue API v1
    webfrontend/htmlauth/index.cgi     Weboberfläche und AJAX
    webfrontend/html/set.cgi           HTTP-Eingang für Loxone
    t/                                 Tests (prove t/)

Die Konfiguration liegt in `config/lox2hue.json`. Der Daemon liest sie nach dem Speichern automatisch neu ein.
