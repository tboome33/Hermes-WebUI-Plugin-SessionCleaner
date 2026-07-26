# 🧹 Session Cleaner — a Hermes WebUI extension

**Delete stored Hermes conversations for real — from a button in the WebUI.**

*[English](#english) · [Français](#français)*

> ⚠️ This tool **permanently destroys** conversation history. There is no undo.
> Read [Before you use it](#before-you-use-it).

---

## English

### What it does

Adds a broom icon to the WebUI's left rail, just above the Settings gear. It
opens a panel that can:

- list every stored conversation, grouped and counted **by source**
  (`telegram`, `cli`, `tui`, `subagent`, …);
- delete **one selection**, **every conversation of one source**, or
  **absolutely everything**;
- **compact the database** afterwards (`VACUUM`), which is what actually
  reclaims the disk space and physically overwrites the deleted content;
- show live progress, because a bulk purge takes longer than a single request.

On a real install, purging 44 conversations took `state.db` from **54 MB to
192 KB**.

### Why it exists

The WebUI already has a per-session delete. It is not enough, and the gaps are
not obvious:

| Gap | What actually happens |
|---|---|
| **The trash icon does not purge messaging conversations.** | For sessions imported from an external channel (Telegram, Discord, …), deleting in the WebUI writes a *tombstone*: the row disappears from the sidebar but **the transcript stays in `state.db`**. This is intended upstream behavior, not a bug — but it means "deleted" conversations are still on disk. |
| **`hermes sessions prune --source X` can match a subset.** | On a real install, `hermes sessions stats` reported 26 `cli` sessions while `prune --source cli --dry-run` matched only 4 — including with `--include-archived`. Session Cleaner therefore **enumerates ids and deletes them one by one**, which is reliable. |
| **Deleting does not free the space.** | SQLite deletes logically; freed pages stay in the file and the content remains recoverable until a `VACUUM`. Session Cleaner offers to run `hermes sessions optimize` right after a purge. |

There is also no equivalent in the official extension gallery (checked
2026-07-26): the closest entry, `session-export-pdf`, only exports.

### How it works

```
Browser  ──▶  WebUI  ──▶  consented sidecar proxy  ──▶  sidecar (127.0.0.1)  ──▶  hermes CLI
             auth +      /api/extensions/session-        systemd user           sessions delete
             CSRF        cleaner/sidecar/*                service, stdlib        sessions optimize
                         X-Hermes-Sidecar-Token           Python, no deps
```

Two pieces:

1. **The extension** — plain JS/CSS injected into the app shell through the
   official manifest mechanism. It only calls documented WebUI endpoints.
2. **The sidecar** — a tiny loopback HTTP service that performs the actual
   deletions by shelling out to the official `hermes sessions` CLI. It uses the
   canonical upstream scaffold, so the deny-by-default token guard is inherited
   rather than re-implemented.

**Nothing in either of the two Hermes source trees is modified**, which is the
whole point: upgrading Hermes Agent or Hermes WebUI does not require
re-applying anything.

### Requirements

- **Linux with a systemd user session** (`systemctl --user`).
- **Hermes Agent** whose CLI exposes `hermes sessions` (`list`, `delete`,
  `optimize`).
- **Hermes WebUI** recent enough to support extension manifests and the
  `token-v1` sidecar proxy — i.e. it serves `/api/extensions/status` and shows
  **Settings → Extensions**.
- **WebUI authentication must be enabled.** With authentication off, `token-v1`
  deliberately fails closed and consent/proxy calls return `403`, because
  otherwise anyone able to reach the WebUI could use it as a token oracle.
- **`python3`** able to run with `-S` (3.8+; only the standard library is used,
  nothing is installed).
- `git` or `curl`, to fetch the upstream sidecar scaffold at install time.

### Install

Run this **on the machine that runs Hermes**, as the user that owns `~/.hermes`:

```bash
git clone https://github.com/tboome33/Hermes-WebUI-Plugin-SessionCleaner.git
cd Hermes-WebUI-Plugin-SessionCleaner
./install.sh --dry-run     # inspect the plan first
./install.sh
```

Then, in the browser:

1. Reload the WebUI (`Ctrl+F5`).
2. Open **Settings → Extensions** and **approve the sidecar proxy** for
   *Session Cleaner*. Until you do, the sidecar is unreachable — that consent is
   what makes the WebUI mint the auth token. (The panel also offers a one-click
   *Authorize sidecar proxy* button.)
3. Click the broom icon in the left rail.

The installer is idempotent: re-running it upgrades the assets in place, keeps a
timestamped backup of anything it edits, and refuses to clobber an
`HERMES_WEBUI_EXTENSION_DIR` you had set by hand.

#### Options

Every path/value flag also has an environment-variable equivalent (the two
switches, `--dry-run` and `--no-restart`, do not); `./install.sh --help` lists
them all.

| Flag | Default | Purpose |
|---|---|---|
| `--port N` | `17801` | Loopback port for the sidecar |
| `--ext-root DIR` | `~/hermes-webui-extensions-local` | Where the extension is installed |
| `--hermes-home DIR` | `~/.hermes` | Hermes home (multi-profile installs) |
| `--state-dir DIR` | `<hermes-home>/webui` | WebUI state dir where the token is minted |
| `--env-file PATH` | `~/.config/hermes-webui.env` | Env file to wire the WebUI |
| `--webui-service NAME` | `hermes-webui` | systemd user unit to restart |
| `--python PATH` | `/usr/bin/python3` | Pinned interpreter for the sidecar |
| `--hermes-bin PATH` | autodetected | Path to the `hermes` CLI |
| `--scaffold-dir DIR` | — | Install offline from a local upstream checkout |
| `--no-restart` | — | Do not restart the WebUI |
| `--dry-run` | — | Print the plan, change nothing |

### Before you use it

Deletion is **permanent and immediate**. Take a backup first if the transcripts
matter:

```bash
hermes sessions export --format md          # writes to ~/.hermes/session-exports/
```

Two more things worth knowing:

- Deleting the session you are currently chatting in wipes its history too; the
  platform transparently starts a fresh one on your next message.
- With `VACUUM` enabled (the default), freed pages are rewritten, so the purged
  content is no longer recoverable from the database file. Any *external*
  backups you made are of course untouched.

### Security model

- **Loopback only.** The sidecar binds `127.0.0.1`; it is never exposed to the
  network.
- **Consent-gated.** The WebUI refuses to proxy anything to it until you
  explicitly approve the sidecar proxy.
- **Token-authenticated.** Each proxied request carries an
  `X-Hermes-Sidecar-Token` that the WebUI mints in its state directory
  (mode `0600`). The scaffold validates it deny-by-default at a single
  chokepoint — `/health` is the only route reachable without it.
- **Honest about its limits.** The token protects against *other* local users
  and sandboxed processes. It does **not** protect against arbitrary code
  already running as your own user, which can simply read the token file — or
  run `hermes sessions delete` directly.
- **Input is validated.** Session ids must match
  `^\d{8}_\d{6}_[0-9a-f]{4,16}$` and source names `^[a-z0-9_-]{1,32}$`, so
  nothing user-supplied reaches a shell (the CLI is invoked without a shell in
  any case).
- **No secrets, no telemetry, no network calls** at runtime.

### Optional: the agent skill

`skill/session-cleaner/SKILL.md` teaches the agent itself to run the same
procedure, so you can just ask — in Telegram or in the WebUI — *"delete all my
Telegram conversations"*, and it will list, ask for confirmation, purge, then
compact. Install it with:

```bash
cp -r skill/session-cleaner ~/.hermes/skills/
systemctl --user restart hermes-gateway
```

### Update

```bash
git pull && ./install.sh
```

Assets are served with a content-hash query string, so browsers pick up the new
version without a hard reload.

### Uninstall

```bash
./uninstall.sh
```

Removes the service, the installed files, and the managed block from your env
file. It never touches `state.db` — your conversations are safe from the
uninstaller.

### Troubleshooting

| Symptom | Cause and fix |
|---|---|
| No broom icon after reload | Assets not injected. Check `curl -b <cookie> http://127.0.0.1:8787/api/extensions/status` for `"status": "enabled"` and any `warnings`. Confirm `HERMES_WEBUI_EXTENSION_DIR` is set in the env file the WebUI actually reads, and hard-reload. |
| Panel says *"proxy not authorized"* | Approve it in **Settings → Extensions**, or use the button in the panel. |
| Consent returns `403` | WebUI authentication is off. `token-v1` fails closed by design — set a WebUI password first. |
| Panel says *"sidecar unreachable (503)"* | `systemctl --user status hermes-session-cleaner`, then `journalctl --user -u hermes-session-cleaner -n 50`. |
| `403 Cross-origin mismatch` when testing with `curl` | Expected: that is the WebUI's provenance check. Send `Origin`/`Referer` headers matching the WebUI origin, or just test from the browser. |
| Service dies at logout | `loginctl enable-linger $USER`. |
| Sizes look unchanged after a purge | Run the `VACUUM` (leave the checkbox on). Note that the CLI's own before/after size line can be stale — trust `du -h ~/.hermes/state.db`. |

### Compatibility note

The WebUI extension contract is stable and documented, but it is still someone
else's project. If a future release reshapes the left rail, the button falls
back to a floating launcher instead of disappearing. If the extension API itself
changes, re-run `./install.sh` after upgrading.

### License

Apache License 2.0 — see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).

This repository contains **no third-party code**. The sidecar scaffold
(`sidecar_base.py`, `sidecar.py`) is downloaded from the
[upstream extensions repository](https://github.com/hermes-webui/hermes-webui-extensions)
at install time and is not redistributed here — that repository publishes no
license terms, and the upstream contract wants the scaffold byte-identical
anyway.

Independent, unofficial project — not affiliated with or endorsed by the Hermes
Agent or Hermes WebUI projects.

---

## Français

### Ce que ça fait

Ajoute une icône de balai dans la barre latérale gauche de la WebUI, juste
au-dessus de l'engrenage Paramètres. Elle ouvre un panneau qui permet de :

- lister toutes les conversations stockées, groupées et comptées **par source**
  (`telegram`, `cli`, `tui`, `subagent`, …) ;
- supprimer **une sélection**, **toutes les conversations d'une source**, ou
  **absolument tout** ;
- **compacter la base ensuite** (`VACUUM`) — c'est ça qui rend réellement
  l'espace disque et écrase physiquement le contenu supprimé ;
- suivre la progression en direct, une purge en masse dépassant la durée d'une
  requête.

Sur une installation réelle, purger 44 conversations a fait passer `state.db` de
**54 Mo à 192 Ko**.

### Pourquoi cet outil existe

La WebUI a déjà une suppression par conversation. Elle ne suffit pas, et les
manques ne sautent pas aux yeux :

| Manque | Ce qui se passe réellement |
|---|---|
| **La corbeille ne purge pas les conversations messaging.** | Pour les sessions importées d'un canal externe (Telegram, Discord…), la suppression dans la WebUI écrit un *tombstone* : la ligne disparaît de la barre latérale mais **le transcript reste dans `state.db`**. C'est le comportement voulu en amont, pas un bug — mais les conversations « supprimées » sont toujours sur le disque. |
| **`hermes sessions prune --source X` peut ne matcher qu'une partie.** | Sur une installation réelle, `hermes sessions stats` annonçait 26 sessions `cli` alors que `prune --source cli --dry-run` n'en matchait que 4 — y compris avec `--include-archived`. Session Cleaner **énumère donc les identifiants et les supprime un par un**, ce qui est fiable. |
| **Supprimer ne libère pas l'espace.** | SQLite supprime logiquement ; les pages libérées restent dans le fichier et le contenu reste récupérable jusqu'à un `VACUUM`. Session Cleaner propose de lancer `hermes sessions optimize` juste après la purge. |

Il n'existe par ailleurs aucun équivalent dans la galerie officielle d'extensions
(vérifié le 2026-07-26) : la plus proche, `session-export-pdf`, ne fait
qu'exporter.

### Comment ça marche

```
Navigateur ──▶ WebUI ──▶ proxy sidecar consenti ──▶ sidecar (127.0.0.1) ──▶ CLI hermes
              auth +    /api/extensions/session-     service systemd user    sessions delete
              CSRF      cleaner/sidecar/*            Python stdlib, 0 dép.   sessions optimize
                        X-Hermes-Sidecar-Token
```

Deux morceaux :

1. **L'extension** — du JS/CSS injecté dans l'app shell via le mécanisme
   officiel de manifest. Elle n'appelle que des endpoints documentés.
2. **Le sidecar** — un petit service HTTP loopback qui effectue les suppressions
   en appelant la CLI officielle `hermes sessions`. Il utilise le scaffold
   canonique de l'upstream, donc le garde-fou de token « deny-by-default » est
   hérité, pas réimplémenté.

**Aucun fichier des deux arbres source d'Hermès n'est modifié** — c'est tout
l'intérêt : mettre à jour Hermes Agent ou Hermes WebUI n'oblige à rien
réappliquer.

### Prérequis

- **Linux avec une session utilisateur systemd** (`systemctl --user`).
- **Hermes Agent** dont la CLI expose `hermes sessions` (`list`, `delete`,
  `optimize`).
- **Hermes WebUI** assez récente pour gérer les manifests d'extension et le
  proxy sidecar `token-v1` — c'est-à-dire qui sert `/api/extensions/status` et
  affiche **Settings → Extensions**.
- **L'authentification de la WebUI doit être activée.** Sans elle, `token-v1`
  échoue volontairement en mode fermé et le consentement/proxy renvoie `403` :
  sinon n'importe qui atteignant la WebUI pourrait s'en servir comme oracle à
  jetons.
- **`python3`** capable de tourner avec `-S` (3.8+ ; uniquement la bibliothèque
  standard, rien n'est installé).
- `git` ou `curl`, pour récupérer le scaffold sidecar upstream à l'installation.

### Installation

À lancer **sur la machine qui fait tourner Hermès**, avec l'utilisateur
propriétaire de `~/.hermes` :

```bash
git clone https://github.com/tboome33/Hermes-WebUI-Plugin-SessionCleaner.git
cd Hermes-WebUI-Plugin-SessionCleaner
./install.sh --dry-run     # inspecter le plan d'abord
./install.sh
```

Puis, dans le navigateur :

1. Recharger la WebUI (`Ctrl+F5`).
2. Ouvrir **Settings → Extensions** et **approuver le proxy sidecar** pour
   *Session Cleaner*. Tant que ce n'est pas fait, le sidecar est injoignable :
   c'est ce consentement qui déclenche la création du jeton par la WebUI. (Le
   panneau propose aussi un bouton *Autoriser le proxy sidecar*.)
3. Cliquer sur l'icône de balai dans la barre latérale gauche.

L'installeur est idempotent : le relancer met à jour les assets sur place, garde
une sauvegarde horodatée de tout ce qu'il modifie, et refuse d'écraser un
`HERMES_WEBUI_EXTENSION_DIR` que vous auriez posé à la main.

#### Options

Chaque option prenant une valeur a un équivalent en variable d'environnement
(les deux interrupteurs, `--dry-run` et `--no-restart`, n'en ont pas) ;
`./install.sh --help` les liste toutes.

| Option | Défaut | Rôle |
|---|---|---|
| `--port N` | `17801` | Port loopback du sidecar |
| `--ext-root DIR` | `~/hermes-webui-extensions-local` | Où l'extension est installée |
| `--hermes-home DIR` | `~/.hermes` | Home d'Hermès (installs multi-profils) |
| `--state-dir DIR` | `<hermes-home>/webui` | State dir de la WebUI (où naît le jeton) |
| `--env-file PATH` | `~/.config/hermes-webui.env` | Fichier d'env à câbler |
| `--webui-service NAME` | `hermes-webui` | Unité systemd user à redémarrer |
| `--python PATH` | `/usr/bin/python3` | Interpréteur épinglé du sidecar |
| `--hermes-bin PATH` | autodétecté | Chemin de la CLI `hermes` |
| `--scaffold-dir DIR` | — | Installer hors-ligne depuis un checkout local |
| `--no-restart` | — | Ne pas redémarrer la WebUI |
| `--dry-run` | — | Afficher le plan, ne rien modifier |

### Avant de t'en servir

La suppression est **définitive et immédiate**. Fais une sauvegarde d'abord si
les transcripts comptent :

```bash
hermes sessions export --format md          # écrit dans ~/.hermes/session-exports/
```

Deux points à savoir :

- Supprimer la session dans laquelle tu discutes efface aussi son historique ;
  la plateforme en recrée une vierge au message suivant, de façon transparente.
- Avec le `VACUUM` activé (défaut), les pages libérées sont réécrites : le
  contenu purgé n'est plus récupérable dans le fichier de base. Les sauvegardes
  *externes* que tu aurais faites ne sont évidemment pas touchées.

### Modèle de sécurité

- **Loopback uniquement.** Le sidecar écoute sur `127.0.0.1` ; il n'est jamais
  exposé au réseau.
- **Sous consentement.** La WebUI refuse de lui proxifier quoi que ce soit tant
  que tu n'as pas explicitement approuvé le proxy sidecar.
- **Authentifié par jeton.** Chaque requête proxifiée porte un
  `X-Hermes-Sidecar-Token` que la WebUI génère dans son state dir (mode `0600`).
  Le scaffold le valide en deny-by-default à un point de passage unique —
  `/health` est la seule route joignable sans lui.
- **Honnête sur ses limites.** Le jeton protège contre les *autres* utilisateurs
  locaux et les processus sandboxés. Il ne protège **pas** contre du code
  arbitraire tournant déjà sous ton propre compte, qui peut lire le fichier de
  jeton — ou lancer `hermes sessions delete` directement.
- **Les entrées sont validées.** Les identifiants de session doivent matcher
  `^\d{8}_\d{6}_[0-9a-f]{4,16}$` et les sources `^[a-z0-9_-]{1,32}$` ; rien
  venant de l'utilisateur n'atteint un shell (la CLI est de toute façon invoquée
  sans shell).
- **Aucun secret, aucune télémétrie, aucun appel réseau** à l'exécution.

### Option : la skill agent

`skill/session-cleaner/SKILL.md` apprend à l'agent lui-même à exécuter la même
procédure : tu peux donc simplement demander — dans Telegram ou dans la WebUI —
*« efface toutes mes conversations Telegram »*, et il listera, demandera
confirmation, purgera, puis compactera. Installation :

```bash
cp -r skill/session-cleaner ~/.hermes/skills/
systemctl --user restart hermes-gateway
```

### Mise à jour

```bash
git pull && ./install.sh
```

Les assets sont servis avec un hash de contenu en query string : les navigateurs
prennent la nouvelle version sans rechargement forcé.

### Désinstallation

```bash
./uninstall.sh
```

Retire le service, les fichiers installés et le bloc géré du fichier d'env. Il
ne touche jamais à `state.db` — tes conversations ne risquent rien.

### Dépannage

| Symptôme | Cause et correctif |
|---|---|
| Pas d'icône après rechargement | Assets non injectés. Vérifier `curl -b <cookie> http://127.0.0.1:8787/api/extensions/status` (`"status": "enabled"`, `warnings`). Confirmer que `HERMES_WEBUI_EXTENSION_DIR` est bien dans le fichier d'env que la WebUI lit vraiment, puis recharger de force. |
| Le panneau dit « proxy non autorisé » | L'approuver dans **Settings → Extensions**, ou via le bouton du panneau. |
| Le consentement renvoie `403` | L'authentification WebUI est désactivée. `token-v1` échoue en mode fermé par conception — poser un mot de passe WebUI d'abord. |
| « Sidecar injoignable (503) » | `systemctl --user status hermes-session-cleaner`, puis `journalctl --user -u hermes-session-cleaner -n 50`. |
| `403 Cross-origin mismatch` en test `curl` | Normal : c'est le contrôle de provenance de la WebUI. Envoyer des en-têtes `Origin`/`Referer` correspondant à l'origine de la WebUI, ou tester depuis le navigateur. |
| Le service meurt à la déconnexion | `loginctl enable-linger $USER`. |
| Les tailles semblent inchangées | Lancer le `VACUUM` (laisser la case cochée). La ligne avant/après affichée par la CLI peut mentir — se fier à `du -h ~/.hermes/state.db`. |

### Note de compatibilité

Le contrat d'extension de la WebUI est stable et documenté, mais ça reste le
projet de quelqu'un d'autre. Si une version future remanie la barre latérale, le
bouton retombe sur un lanceur flottant au lieu de disparaître. Si l'API
d'extension elle-même change, relancer `./install.sh` après la mise à jour.

### Licence

Apache License 2.0 — voir [`LICENSE`](LICENSE) et [`NOTICE`](NOTICE).

Ce dépôt ne contient **aucun code tiers**. Le scaffold sidecar
(`sidecar_base.py`, `sidecar.py`) est téléchargé depuis le
[dépôt d'extensions upstream](https://github.com/hermes-webui/hermes-webui-extensions)
au moment de l'installation et n'est pas redistribué ici — ce dépôt ne publie
aucune licence, et le contrat upstream exige de toute façon un scaffold
byte-identique.

Projet indépendant et non officiel — sans affiliation ni approbation des projets
Hermes Agent ou Hermes WebUI.
