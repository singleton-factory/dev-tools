# Development State

## Current objective

- None. Globale Config wird im Install-Script jetzt immer überschrieben — implementiert, getestet, reviewed (PASS),
  uncommitted.

## Current state

- `Linux/opencode/setup.sh`: `deploy_file()` hat ein optionales drittes Argument `mode`; `"overwrite"` umgeht die
  Existenz-Prüfung. Abschnitt 4b (globale Config `global-*.json` -> `~/.config/opencode/opencode.json`) nutzt den
  Modus, wird also bei jedem Lauf ersetzt; Download erfolgt zuerst, ein fehlgeschlagener Download verliert die
  vorhandene Datei nie. 4a/Agent-Deployments behalten "nie überschreiben". Kommentare (Header, deploy_file,
  Abschnitte 4/4b) aktualisiert.
- `Linux/opencode/tests/test_setup.sh`: Test 6 legt die globale Config vorher mit Marker `ALT` an und prüft den
  Ersatz; Test 7 Phase 2 prüft, dass ein fehlgeschlagener Download die vorhandene Datei erhält. Regression gegen
  die HEAD-Version schlägt genau auf diesen zwei Prüfungen fehl.
- Uncommitted, nicht ohne explizite User-Freigabe committen: `setup.sh` + `test_setup.sh` (diese Aufgabe) sowie
  User-Änderungen in `opencode.json`, `Linux/opencode/global-config.json`, `.opencode/agents/*.md`.

## Next actions / TODO

- [ ] Commit + Push nur auf explizite User-Anweisung — der Installer liest `origin/main`, das neue Verhalten ist
      erst nach dem Push in Devcontainern live.
- [ ] Die zwei offenen Fragen aus `PROJECT.md` "To confirm" beantworten (`.opencode/agents/` im Repo behalten?
      unterstützte Distributionen?).

## Blockers and decisions

- Entscheidung: Nur die globale Config wird immer überschrieben (explizite User-Anforderung); alle anderen
  Deployments unverändert.

## Verification status

- Completed: `bash -n` auf setup.sh + Tests; volle Testsuite exit 0 (alle 12 Gruppen, jq real); Regression
  `SETUP_SH=/tmp/opencode/old_setup.sh` exit 1 mit genau den 2 neuen Überschreib-Prüfungen; Reviewer PASS (statisch,
  keine Shell in dessen Umgebung — die Testläufe sind die des Primary-Agenten); Testlauf als `vscode`
  (non-root-`install_as`-Pfad; Root-Pfad `install -o/-g` nicht testbar, GNU-Default überschreibt).
- Unavailable: `shellcheck` (nicht im Container installiert).