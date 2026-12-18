# Supervision avec Uptime Kuma (optionnel)

Hephaestos expose deux mécanismes de supervision complémentaires.

## 1. Sondes de santé HTTP (pull)

Sans authentification (destinées à une sonde interne, à garder sur le réseau privé) :

| Endpoint | Signification |
|---|---|
| `GET /api/health` | Le backend est vivant (`{"ok": true}`). |
| `GET /api/public/health/{serveur}` | `200` si le serveur est **up ET** l'état rapporté par l'agent est frais, **ou s'il a été éteint volontairement** depuis Hephaestos ; `503` sinon (crash, ou agent muet depuis > 10 min). |
| `GET /api/public/update/{serveur}` | Texte : `OK: a_jour (build X)`, `OK: arret volontaire`, `MAJ_dispo build X -> Y` ou `INCONNU: …`. Toujours `200` : monitor **Mot-clé** sur `OK:`. |

Dans Uptime Kuma, créez un monitor **HTTP(s)** par serveur pointant sur `/api/public/health/<nom>`. Un `503` = serveur à relancer **ou** agent en panne — dans les deux cas, une alerte est justifiée.

Un arrêt volontaire = ordre « stop » abouti dans Hephaestos. Un jeu arrêté directement sous Windows reste vu comme une panne ; un jeu éteint depuis Hephaestos puis relancé à la main sous Windows n'est surveillé que tant qu'il tourne (son crash serait pris pour l'arrêt volontaire) : relancez-le depuis Hephaestos. Tant qu'un jeu est éteint volontairement, un agent muet n'est visible que par le push « vie de l'agent » ci-dessous.

## 2. Push (dead-man / indicateurs poussés par l'agent)

L'agent peut pousser des heartbeats vers des monitors **Push** Uptime Kuma :

- **Vie de l'agent** : un push régulier ; l'absence de heartbeat = agent mort.
- **Mise à jour disponible** (par jeu) : `up` = à jour, `down` + message = mise à jour dispo. Ce push ignore l'arrêt volontaire : préférez `/api/public/update/{serveur}` et laissez `kuma_maj_push` vide.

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
