# Cupboard

`kubernetes/apps/default/cupboard` runs Cupboard, the household's pantry app: it knows what is in the kitchen (loose levels, `plenty`, `low` or `gone`, and use-by dates for chilled food), takes spoken or dictated updates and has an AI model parse them, suggests meals from stock, saves the chosen recipe to [Mealie](https://mealie.hera.ac), proposes stock changes after cooking, and builds a Tesco shopping list with product links and an estimated total. One StatefulSet, one replica, a SQLite database on a 1Gi volume.

The source is the public repository [coredev-uk/cupboard](https://github.com/coredev-uk/cupboard) (a Bun and Hono API with a Svelte SPA); its own workflow builds the image on GitHub-hosted runners (`ubuntu-26.04`, no Docker daemon: `crane` appends the app to a distroless base). The image is `ghcr.io/coredev-uk/cupboard:<commit>`, public, so the cluster pulls it without credentials, pinned in `kubernetes/apps/default/cupboard/app/helmrelease.yaml` as `<commit>@sha256:<digest>`. Renovate does not bump a commit-sha tag, so Clarence's `privatePins` (`ghcr.io/coredev-uk/cupboard` in `policy-home-ops.json`) opens the `clarence/pin/cupboard` pull request for each newer build on the repository's default branch. Clarence also serves the Cupboard repository itself (`clarence-cupboard`, policy `policy-cupboard.json`): it rules on Renovate's pull requests there, and GitHub's webhook deliveries for it are forwarded from the home-ops controller (`webhook.peers`).

The data volume `config-cupboard-0` holds `/data` (the database); Kopiur backs it up and restores it onto a new volume (`ks.yaml`, user and group 65532, the image's `nonroot`).

`https://cupboard.hera.ac` is on `envoy-internal` only (LAN and VPN), behind Pocket ID: an Envoy Gateway SecurityPolicy (`securitypolicy.yaml`) signs people in with OIDC, and a NetworkPolicy keeps everything but `envoy-internal` off port 8080, so the app has no login of its own. The session is long-lived so the home-screen app on the phone seldom asks again; Envoy refreshes the token with Pocket ID's refresh token. Gatus has no endpoint for it, as with the Kopiur console, since an unauthenticated probe only meets the sign-in redirect.

The shopping list is for the shop picked in Cupboard's Settings; shops are integrations in the app, and Tesco is the first. Each new item gets one AI web lookup (OpenRouter's web plugin, Exa, limited to tesco.com), remembered per item; a product link and price can be pasted by hand, and a tesco.com search link is the fallback. Prices and the total are estimates.

One-time setup:

- Create the Pocket ID client at `https://id.hera.ac` (Administration, OIDC Clients): name `Cupboard`, callback URL `https://cupboard.hera.ac/oauth2/callback`, logout callback URL `https://cupboard.hera.ac/`, not public, no PKCE needed. Restrict it to the group that should use the kitchen (your own, plus anyone who shares it). Copy the client ID and secret.
- In 1Password item `cupboard`: `OPENROUTER_API_KEY` (cap it with a credit limit under openrouter.ai/settings/keys), `MEALIE_API_TOKEN` (Mealie, profile, API tokens), `CUPBOARD_OIDC_CLIENT_ID` and `CUPBOARD_OIDC_CLIENT_SECRET` (from the Pocket ID client).
- Add `coredev-uk/cupboard` to the `bot-clarence` App's installation (pull request labels, merges and the pin's commit list) and to `bot-cecil`'s (Renovate).
- Newer builds of `main` arrive as `clarence/pin/cupboard` pull requests. The first pod waits on its volume until Kopiur's restore finds no snapshot and carries on with an empty one.
- On an iPhone or iPad, open `https://cupboard.hera.ac` in Safari and Add to Home Screen. Any dictation keyboard works in the text boxes.
