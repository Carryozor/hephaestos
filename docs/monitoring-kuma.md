# Supervision avec Uptime Kuma (optionnel)

Hephaestos expose deux mécanismes de supervision complémentaires.

## 1. Sondes de santé HTTP (pull)

Sans authentification (destinées à une sonde interne, à garder sur le réseau privé) :

| Endpoint | Signification |
|---|---|
| `GET /api/health` | Le backend est vivant (`{"ok": true}`). |
| `GET /api/public/health/{serveur}` | `200` si le serveur est **up ET** l'état rapporté par l'agent est frais, **ou s'il a été éteint volontairement** depuis Hephaestos ; `503` sinon (crash, ou agent muet depuis > 10 min). |
| `GET /api/public/status/{serveur}` | État lisible, `{"message": "OK - …"}` ou `{"message": "ERREUR - …"}`, toujours en `200`. Recommandé : un seul monitor par jeu. |

Monitor recommandé (créé automatiquement par la liaison ci-dessous) : type **HTTP(s) - Requête JSON**, requête `message`, opérateur `contains`, valeur `OK`.

| Vert | Rouge |
|---|---|
| en ligne, à jour | serveur tombé |
| en ligne, mise à jour en attente (appliquée automatiquement) | mise à jour échouée |
| redémarrage ou mise à jour en cours (60 min au plus) | agent Windows muet depuis plus de 10 min |
| éteint volontairement | aucun état rapporté |

Un arrêt volontaire = ordre « stop » abouti dans Hephaestos. Un jeu arrêté directement sous Windows reste vu comme une panne ; un jeu éteint depuis Hephaestos puis relancé à la main sous Windows n'est surveillé que tant qu'il tourne (son crash serait pris pour l'arrêt volontaire) : relancez-le depuis Hephaestos. Tant qu'un jeu est éteint volontairement, un agent muet n'est visible que par le push « vie de l'agent » ci-dessous.

## 2. Création automatique des monitors (liaison Kuma)

Hephaestos peut créer lui-même le monitor de chaque nouveau jeu, une seule fois, dès qu'il devient actif. Il ne modifie et ne supprime jamais rien dans Kuma : une ligne que vous supprimez n'est pas recréée.

1. Dans `.env` :

   | Variable | Rôle |
   |---|---|
   | `HEPHAESTOS_KUMA_URL` | Adresse de Kuma vue par Hephaestos. Absente = liaison désactivée. |
   | `HEPHAESTOS_PROBE_BASE_URL` | Adresse d'Hephaestos vue par Kuma (obligatoire avec la précédente). |
   | `HEPHAESTOS_KUMA_PARENT` | (Optionnel) Numéro du groupe Kuma où ranger les monitors. |
   | `HEPHAESTOS_KUMA_NOTIFICATIONS` | (Optionnel) Numéros des notifications à activer, ex. `1,3`. |

2. Recréer le conteneur, puis relier le compte Kuma (2FA acceptée) : `docker exec -it hephaestos python kuma-login.py`

> Kuma ne propose pas d'accès limité : le jeton enregistré dans `data/kuma-token` (mode 0600) donne **tous les droits sur Kuma**, sans 2FA. Changer le mot de passe Kuma le révoque. Avec une adresse `http://`, identifiants et jeton circulent en clair : réservez-la à une même machine ou à un réseau privé chiffré. Pour relancer la création d'un jeu, retirez son nom de `data/kuma-monitors.json`.

Testé avec Uptime Kuma 2.5.11.

## 3. Push (dead-man / indicateurs poussés par l'agent)

L'agent peut pousser des heartbeats vers des monitors **Push** Uptime Kuma :

- **Vie de l'agent** : un push régulier ; l'absence de heartbeat = agent mort.
- **Mise à jour disponible** (par jeu) : `up` = à jour, `down` + message = mise à jour dispo. Ce push ignore l'arrêt volontaire : préférez `/api/public/status/{serveur}` et laissez `kuma_maj_push` vide.

Format d'URL de push :

```
https://<votre-uptime-kuma>/api/push/<token>?status=up|down&msg=<message-encodé>
```

Renseignez ces URLs dans la config de l'agent :

- `kuma_agent_push` : heartbeat de vie de l'agent.
- `kuma_maj_push` (par serveur) : indicateur « mise à jour dispo ».

> Créez chaque monitor Push dans votre Uptime Kuma, récupérez son token, et collez l'URL correspondante. Les tokens sont propres à **votre** installation — ne les committez pas.

## Recommandations d'intervalle

- Monitors Push « mise à jour » : intervalle large (ex. 1800 s).
- Heartbeat agent : aligné sur le cycle de l'agent (2 min) avec une marge (ex. 600 s) avant de déclarer un down.
