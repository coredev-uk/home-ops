# Sure bank sync

`kubernetes/apps/default/sure/app/resources/bank-sync.rb` brings Monzo and Starling into Sure straight from the banks' own developer APIs, hourly (`sure-bank-sync` cronjob). It imports every transaction, pending ones included, and sets each account's balance to the one the bank shows. The script's header describes the rules: where imports start, how a cutover from another provider avoids duplicates, and what happens to pending, declined and reversed transactions.

Which accounts it syncs, onto which Sure accounts, and the names of your accounts outside Sure are personal, so they aren't in the repo: they're the `BANK_SYNC_ACCOUNTS` field (JSON) of the 1Password item `sure`, which the `sure-bank-sync` ExternalSecret mounts beside `resources/bank-sync.yaml`. That file documents the format and holds the rest (the redirect URL, the category maps, the metrics endpoint).

The Sure accounts must be manual. A run refuses an account that is still linked to another provider.

## One-time setup

1. **Starling.** At [developer.starlingbank.com](https://developer.starlingbank.com), go to Personal Access, link your account (you approve it in the app), and create a token with `account:read`, `account-list:read`, `balance:read`, `transaction:read` and `space:read`. It doesn't expire.
2. **Monzo.** At [developers.monzo.com](https://developers.monzo.com), create a **confidential** client whose redirect URL is `http://localhost/monzo` (the `redirect_uri` in `bank-sync.yaml`).
3. Add `STARLING_TOKEN`, `MONZO_CLIENT_ID`, `MONZO_CLIENT_SECRET` and `BANK_SYNC_ACCOUNTS` to the 1Password item `sure` **before** merging. The ExternalSecrets template them, and stop syncing if a field is missing.
4. Authorise Monzo with `just kube sure-bank-sync monzo-login`. Press Enter, open the link, and then open the link Monzo emails you. Paste the `http://localhost/monzo?code=…` address the browser fails to load, then approve access in the Monzo app. The login then backfills (below) and syncs every account. To see what a sync would do first, run `just kube sure-bank-sync --dry-run`.
5. To move an account over from another provider, unlink it from that provider in Sure, keeping its history, then remove it there. The next run picks it up from the last day the other provider imported, and on the days around that cutover takes over that provider's entry for a transaction instead of adding a second one.

`just kube sure-bank-sync --dry-run` reports at any time without writing anything. `just kube sure-bank-sync` runs a sync attached. Either way the job stays for a day, so its output can be read with the `kubectl logs` command printed at the end.

## Backfilling history

A backfill reconciles each account's history with the bank's, from the day the bank opened the account to the day before the regular sync's start. A bank transaction Sure already has, imported by another provider or typed in, is linked to it (same amount within 3 days) and keeps its name, category and notes; any other is imported, filling gaps wherever they are. Sure's entries that match nothing at the bank are listed in the output, as duplicates or mistakes to look at; nothing is deleted. The opening balance moves to before the oldest transaction, and the balance step afterwards sets its amount, which should come out at what the account held when it was opened (usually zero): anything else is history that is still missing or wrong.

- **Starling:** `just kube sure-bank-sync --backfill`, at any time. A round-up is imported beside the purchase it came from, since only the goal's feed lists it.
- **Monzo:** only during `monzo-login`. Monzo returns history older than 90 days only in the 5 minutes after access is approved, so the login fetches all of it before writing any. A pot's own transactions only go back 90 days; older pot history is rebuilt from the transfers to and from it on the current account, so interest paid into the pot before then is folded into its opening balance.

## Keeping it running

- **Monzo re-approval.** About every 90 days Monzo stops sharing data until access is approved again in its app, without warning. Each run pushes when access was last approved (`sure_bank_sync_monzo_approved_timestamp_seconds`, to vmagent), and `SureMonzoApprovalDue` warns from 80 days on; `SureBankSyncNotReporting` warns when that metric stops arriving. Run `just kube sure-bank-sync monzo-login` again; if it lapses first, the cronjob fails with "access lapses about every 90 days", and nothing is lost if it is renewed within 60 days.
- **Monzo history.** Monzo only returns the last 90 days of transactions. A gap longer than that can't be filled from the API, and the run says so.
- **Monzo pots.** A pot's transactions are read through an account id Monzo only reveals on transfers into or out of the pot (`bank_sync_monzo_pot_accounts` in Sure's settings remembers it). This isn't documented by Monzo, so a change on their side shows up as a failing pot.
- **Starling token.** If the token is revoked, the run fails with "Starling refused the token". Create a new one and update the 1Password item.
- **Monzo tokens** are stored encrypted, with Sure's Active Record encryption keys, as `bank_sync_monzo_tokens` in Sure's settings table. Each refresh replaces them. The cronjob and a login never run at once, because each takes a Postgres advisory lock first.
- **Sync timing.** Rules and AI categorisation run in the nightly Sure sync (06:30). Transfers between Sure accounts are matched after each run.
- **Your other accounts.** Transactions to or from an account of yours that isn't in Sure are named in `own_accounts` (in `BANK_SYNC_ACCOUNTS`). Each run marks them as transfers on the synced accounts, since Sure's rules can only make a transfer to an account Sure has.

## Savings interest

Savings accounts without a feed get their interest from `resources/savings-interest.rb`, a daily cronjob (`sure-savings-interest`, 07:45). On the 1st of each month it pays the month before's interest the way Moneybox does: each day's balance at the AER then in force, summed. Against Moneybox's statements that comes out within about 10p a month. The accounts and their AERs are the `SAVINGS_INTEREST` field (JSON) of the 1Password item `sure`: `[{"account": "<Sure account>", "aer": {"<from date>": <AER %>}}]`. When the rate changes, add the new rate with the date it applies from.
