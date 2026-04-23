# 🎬 Cinema — Streaming privé LAN-only

Stack Docker Compose clé-en-main autour de **Jellyfin**, durcie par un
reverse-proxy **Caddy** (TLS local + blocage LAN par IP) et une passerelle
d'authentification forte **Authelia** (login + 2FA TOTP obligatoire).

Conçue pour tourner aussi bien sur **CasaOS**, sur un **Raspberry Pi**, ou sur
n'importe quel hôte Linux avec `docker` et le plugin `docker compose`.

---

## Sommaire

- [Qu'est-ce qui est dans la boîte ?](#quest-ce-qui-est-dans-la-boîte-)
- [Installation](#installation)
- [Premier lancement](#premier-lancement)
- [Gestion quotidienne (script `cinema.sh`)](#gestion-quotidienne-script-cinemash)
- [Ajouter un film / une série](#ajouter-un-film--une-série)
- [Sécurité](#sécurité)
- [FAQ](#faq)

---

## Qu'est-ce qui est dans la boîte ?

```
cinema/
├── docker-compose.yml        # 3 services : jellyfin, authelia, caddy
├── cinema.sh                 # script de gestion (start/stop/restart/…)
├── .env.example              # configuration (à copier en .env)
├── config/
│   ├── caddy/Caddyfile       # reverse-proxy, HTTPS, LAN-only, forward_auth
│   └── authelia/
│       ├── configuration.yml # 2FA obligatoire, argon2id, anti-bruteforce
│       ├── users_database.yml
│       └── secrets/          # généré au premier start
└── data/                     # volumes persistants
    ├── jellyfin-config/
    ├── jellyfin-cache/
    ├── authelia/
    ├── caddy-data/
    └── caddy-config/
```

**Flux de requête :**

```
Client LAN → Caddy (443, TLS)
              ├─ bloque si IP hors LAN → 403
              ├─ /authelia/*  → Authelia (login + TOTP)
              └─ /*           → forward_auth Authelia → Jellyfin
```

---

## Installation

### 1. Prérequis sur l'hôte

- `docker` ≥ 20.10 + `docker compose` v2 (plugin officiel)
- 1 dossier pour tes médias (ex: `/mnt/films`)

Sous CasaOS, Docker est déjà là. Sur un Debian/Ubuntu neuf :

```bash
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker $USER   # re-login après
```

### 2. Copier le projet sur l'hôte cible

```bash
git clone <ton-repo> cinema        # ou rsync, ou scp
cd cinema
cp .env.example .env
```

### 3. Éditer `.env`

```ini
CINEMA_HOST=cinema.lan
TZ=Europe/Paris
MEDIA_DIR=/mnt/films                # <— ton dossier réel
HTTP_PORT=80
HTTPS_PORT=443
ALLOWED_CIDRS=192.168.1.0/24 127.0.0.1/32 ::1/128   # resserre à ton subnet
```

### 4. Résolution de nom sur les clients

Sur chaque appareil qui se connectera (laptop, TV, téléphone) ajoute une ligne
dans `/etc/hosts` (Linux/macOS) ou `%SystemRoot%\System32\drivers\etc\hosts`
(Windows) :

```
192.168.1.42  cinema.lan
```

*(remplace `192.168.1.42` par l'IP LAN du serveur)*

Si tu gères un DNS local (Pi-hole, AdGuard, unbound) ajoute plutôt un
enregistrement A — tout le LAN en profite sans toucher aux clients.

---

## Premier lancement

```bash
./cinema.sh start
```

Au premier démarrage le script :

1. vérifie Docker et `.env`
2. génère les secrets Authelia (`jwt`, `session`, `storage`) dans
   `config/authelia/secrets/` (permissions 600)
3. lance les trois conteneurs

Puis crée ton premier utilisateur :

```bash
./cinema.sh user-add alice
```

Le script te demande un mot de passe (≥ 12 caractères), le hache en
**argon2id** (3 itérations, 64 Mo, 4 threads) et l'enregistre.

### Configuration TOTP au premier login

1. Ouvre `https://cinema.lan/` dans un navigateur LAN.
2. Accepte l'avertissement TLS (certif auto-signé Caddy — voir section
   Sécurité pour rendre l'autorité de confiance).
3. Saisis `alice` + mot de passe → Authelia te propose de configurer le 2FA.
4. Scanne le QR avec **Aegis** (Android) ou **Google Authenticator** et
   valide le code à 6 chiffres.

Tu arrives ensuite sur Jellyfin, qui te demandera de **créer le compte admin
Jellyfin** (séparé de ton compte Authelia — voir FAQ) et de pointer vers le
dossier médias `/media` (monté depuis `MEDIA_DIR`).

---

## Gestion quotidienne (script `cinema.sh`)

```
./cinema.sh start              Démarre la stack
./cinema.sh stop               Arrête proprement
./cinema.sh restart            Stop + start
./cinema.sh status             Liste les conteneurs + santé
./cinema.sh logs               Tail des logs (tous)
./cinema.sh logs jellyfin      Tail d'un service précis
./cinema.sh update             docker pull + up -d
./cinema.sh backup             Archive config + DB Authelia (pas les médias)
./cinema.sh user-add <login>   Crée un utilisateur (mdp + TOTP au login)
./cinema.sh user-passwd <login>  Change son mot de passe
./cinema.sh user-rm <login>    Supprime un utilisateur
./cinema.sh doctor             Vérifie docker, .env, secrets, users
```

---

## Ajouter un film / une série

1. Dépose le fichier dans ton `MEDIA_DIR` en respectant la convention :
   ```
   MEDIA_DIR/
   ├── movies/
   │   └── Inception (2010)/Inception (2010).mkv
   └── shows/
       └── Severance/
           ├── Season 01/Severance - S01E01.mkv
           └── Season 01/Severance - S01E02.mkv
   ```
2. Dans l'admin Jellyfin (`https://cinema.lan/web/#!/dashboard`), clique
   **Bibliothèques → Analyser toutes les bibliothèques**.
3. Jellyfin va récupérer les métadonnées (TMDB), affiches, sous-titres, etc.

**Formats lus en direct par tout navigateur** : MP4 H.264 + AAC.
**Formats transcodés à la volée par Jellyfin** : MKV, HEVC, etc. — le Pi
souffrira pour du 1080p H.265. Conseil : transcoder une fois en amont avec
`ffmpeg -i input.mkv -c:v libx264 -crf 20 -c:a aac output.mp4`.

---

## Sécurité

### Ce qui est en place d'office

| Couche | Protection |
|---|---|
| Réseau | Caddy refuse 403 toute IP hors `ALLOWED_CIDRS` (RFC1918 par défaut) |
| Transport | TLS 1.3 via certificat interne Caddy |
| Authentification | login + **TOTP 2FA obligatoire** (Authelia) |
| Mots de passe | argon2id (3 iter / 64 Mo / 4 threads) |
| Anti-bruteforce | 3 essais → ban 10 min (Authelia) |
| Sessions | cookies `Secure; SameSite=Strict`, 15 min d'inactivité |
| En-têtes HTTP | HSTS, X-Frame-Options DENY, X-Content-Type-Options, Referrer-Policy |
| Surface d'attaque | Jellyfin **n'est jamais exposé directement** ; seul Caddy l'est |

### Rendre le certificat Caddy de confiance

Caddy génère une autorité locale à `data/caddy-data/pki/authorities/local/root.crt`.
Copie ce fichier sur chaque client et importe-le comme autorité racine
(paramètres système → gestionnaire de certificats). Les warnings TLS
disparaissent alors.

### Resserrer encore

- Remplace `ALLOWED_CIDRS` par **ton subnet exact** (`192.168.1.0/24`) au
  lieu du RFC1918 entier.
- Ajoute un VPN (WireGuard, Tailscale) si tu veux y accéder hors de chez toi
  — **ne jamais ouvrir les ports 80/443 sur internet**.
- Active la config `fail2ban` côté hôte pour les tentatives SSH.

---

## FAQ

**Pourquoi deux systèmes d'utilisateurs (Authelia + Jellyfin) ?**
Authelia garde la porte d'entrée (2FA obligatoire, rate-limiting, session).
Jellyfin gère les profils familiaux (avatars, suivi "en cours de lecture",
contrôle parental). Idéalement : un utilisateur Authelia par humain réel,
et **un seul utilisateur Jellyfin partagé** (ou un par profil familial selon
tes préférences).

**Quid de la consommation CPU ?**
Le transcodage à la volée de 1080p sur un Raspberry Pi 4 monopolise
littéralement 100 % de 4 cœurs. Solutions :
1. Convertis tes fichiers en MP4 H.264 + AAC avant dépôt (lecture directe).
2. Active l'accélération matérielle V4L2 sur Pi 5 (activer `devices: - /dev/dri:/dev/dri` dans le compose).
3. Déploie sur un hôte plus costaud si transcodage obligatoire.

**Comment sauvegarder ?**
`./cinema.sh backup` produit `backups/cinema-YYYYMMDDTHHMMSSZ.tar.gz` avec
toute la configuration et la base Authelia. **Les médias ne sont pas
inclus** (trop gros) — utilise ton backup habituel pour ton `MEDIA_DIR`.

**Je veux changer de port.**
Édite `HTTP_PORT` / `HTTPS_PORT` dans `.env` puis `./cinema.sh restart`.

**L'admin Jellyfin tombe sur "vous n'êtes pas authentifié" en boucle.**
Ferme le cookie `cinema_session` (DevTools → Application → Cookies), reconnecte-toi via
`https://cinema.lan/authelia/` d'abord puis reviens sur `/`.

---

## Licence

MIT.
