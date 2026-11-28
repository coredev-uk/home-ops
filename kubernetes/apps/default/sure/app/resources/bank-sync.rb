# Syncs Monzo and Starling into Sure straight from the banks' own developer
# APIs: every transaction, pending ones included, and the balance the bank
# shows, onto the Sure accounts bank-sync.yaml maps them to.
#
#   bank-sync.rb               sync every mapped account
#   bank-sync.rb --dry-run     report what a sync would change, writing nothing
#   bank-sync.rb --backfill    first reconcile each account's history with the
#                              bank's, back to its opening (Starling only: below)
#   bank-sync.rb monzo-login   authorise Monzo (interactive), then backfill and
#                              sync everything
#
# Transactions are imported from the day after the account's opening balance,
# or from the last day another provider (Lunch Flow) imported into it,
# whichever is later, as it stands on the first sync (then kept in Sure's
# settings as bank_sync_start_<account id>). Around that cutover, an entry the
# other provider already imported with the same amount is taken over rather
# than duplicated. An entry edited, excluded or locked in Sure keeps what it
# has. Each run re-reads the last 30 days before the newest imported
# transaction, so pending ones pick up their final amount, and drops the ones
# the bank declined, reversed or stopped returning while pending. Last, the
# account's balance is set to the bank's: Sure moves the opening balance to
# match, or records a balance update for today on an account that already
# has some.
#
# Credentials (sure-secret):
#   STARLING_TOKEN       Starling personal access token with account:read,
#                        account-list:read, balance:read, transaction:read and
#                        space:read; it doesn't expire
#   MONZO_CLIENT_ID      a confidential Monzo client (developers.monzo.com),
#   MONZO_CLIENT_SECRET  redirect URL as in bank-sync.yaml
# Monzo's tokens live encrypted in Sure's settings table. Monzo stops sharing
# data about every 90 days until it is approved again (`monzo-login`), and
# returns more than the last 90 days of transactions only in the 5 minutes
# after an approval, so its backfill only runs as part of a login. A pot's own
# transactions never go back further than 90 days; before that its history is
# rebuilt from the transfers to and from it on the current account.
require "net/http"
require "json"
require "yaml"
require "securerandom"

# Which accounts, and your other accounts' names, are personal, so they come
# from a secret rather than the repo; see bank-sync.yaml.
CONFIG = YAML.load_file(File.join(__dir__, "bank-sync.yaml"))
                .deep_merge(JSON.parse(File.read("/app/bank-sync-private/accounts.json")))
DRY_RUN = ARGV.include?("--dry-run")
MODE = (ARGV - [ "--dry-run", "--backfill" ]).first || "sync"
BACKFILL = ARGV.include?("--backfill") || MODE == "monzo-login"
# Days re-read before the newest imported transaction.
OVERLAP = 30
# Days either side of a transaction to look for the same one from another
# provider, near the cutover.
CLAIM_WINDOW = 3
MONZO_API = "https://api.monzo.com"
MONZO_HISTORY = 89
MONZO_TOKENS = "bank_sync_monzo_tokens"
MONZO_POT_ACCOUNTS = "bank_sync_monzo_pot_accounts"
STARLING_API = "https://api.starlingbank.com/api/v2"
# Feed statuses that moved money; the rest (declined, reversed, upcoming,
# retrying, account checks) never did.
STARLING_KEEP = %w[PENDING SETTLED REFUNDED].freeze
RELOGIN = "run `just kube sure-bank-sync monzo-login`".freeze

class BankError < StandardError; end

class HttpError < StandardError
  attr_reader :status

  def initialize(status, body)
    @status = status
    code = body["code"] || body["error"] if body.is_a?(Hash)
    super("HTTP #{status}#{" #{code}" if code}")
  end
end

# A mapped account: `fetch` returns the bank's transactions between two dates
# (to today without the second), as Sure entries would have them; `balance`
# the bank's balance, as Sure keeps it. `opened` is when the bank opened it,
# for a backfill; nil where history can't be backfilled now.
Target = Struct.new(:label, :account, :source, :earliest, :opened, :fetch, :balance, keyword_init: true)

def http_json(method, url, token: nil, form: nil, attempts: 3)
  uri = URI(url)
  request = (method == :post ? Net::HTTP::Post : Net::HTTP::Get).new(uri)
  request["Accept"] = "application/json"
  request["Authorization"] = "Bearer #{token}" if token
  request.set_form_data(form) if form
  response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 60) do |http|
    http.request(request)
  end
  status = response.code.to_i
  if (status == 429 || status >= 500) && attempts > 1
    sleep response["Retry-After"].to_i.clamp(5, 60)
    return http_json(method, url, token:, form:, attempts: attempts - 1)
  end

  body = begin
    JSON.parse(response.body.to_s)
  rescue JSON::ParserError
    {}
  end
  raise HttpError.new(status, body) unless response.is_a?(Net::HTTPSuccess)

  body
end

def money(minor_units, currency)
  BigDecimal(minor_units.to_s) / Money::Currency.new(currency).minor_unit_conversion
end

# Banks timestamp in UTC; Sure dates by the day in TZ (Europe/London).
def local_date(timestamp)
  Time.iso8601(timestamp).getlocal.to_date
end

# Sure keeps a liability's balance as the amount owed.
def as_sure_balance(account, amount)
  account.classification == "liability" ? -amount : amount
end

# ---- Monzo ---------------------------------------------------------------

def monzo_client
  [ ENV.fetch("MONZO_CLIENT_ID"), ENV.fetch("MONZO_CLIENT_SECRET") ]
end

def monzo_tokens
  stored = Setting[MONZO_TOKENS]
  stored && JSON.parse(ActiveRecord::Encryption.encryptor.decrypt(stored))
end

def store_monzo_tokens(tokens)
  Setting[MONZO_TOKENS] = ActiveRecord::Encryption.encryptor.encrypt(tokens.to_json)
  tokens
end

# Saved before anything else: refreshing invalidates the previous tokens.
# `approved_at`, when access was last approved in the app, carries over.
def save_monzo_tokens(response, approved_at:)
  store_monzo_tokens(
    "access_token" => response.fetch("access_token"),
    "refresh_token" => response.fetch("refresh_token"),
    "expires_at" => (Time.current + response.fetch("expires_in").to_i).iso8601,
    "approved_at" => approved_at
  )
end

def monzo_access_token
  tokens = monzo_tokens or raise BankError, "Monzo isn't authorised: #{RELOGIN}"
  return tokens["access_token"] if Time.iso8601(tokens["expires_at"]) > 10.minutes.from_now

  client_id, client_secret = monzo_client
  response = http_json(:post, "#{MONZO_API}/oauth2/token", form: {
    grant_type: "refresh_token", client_id:, client_secret:, refresh_token: tokens["refresh_token"]
  })
  save_monzo_tokens(response, approved_at: tokens["approved_at"])["access_token"]
rescue HttpError => e
  raise BankError, "Monzo refused to refresh its token (#{e.message}): #{RELOGIN}"
end

def monzo_get(path, token, params = [])
  http_json(:get, "#{MONZO_API}#{path}?#{URI.encode_www_form(params)}", token:)
rescue HttpError => e
  raise unless [ 401, 403 ].include?(e.status)

  raise BankError, "Monzo refused #{path} (#{e.message}); access lapses about every 90 days: #{RELOGIN}"
end

# Oldest first, 100 at a time; only `since` (a transaction id) pages, and one
# request may not span more than about a year. Kept for the run, so a backfill
# can fetch everything before it starts writing.
def monzo_transactions(token, account_id, from, to = nil)
  @monzo_transactions ||= {}
  @monzo_transactions[[ account_id, from, to ]] ||= begin
    stop = to ? (to + 1).to_time : Time.now
    window = from.to_time
    transactions = []
    while window < stop
      window_end = [ window + 360.days, stop ].min
      since = window.utc.iso8601
      loop do
        page = monzo_get("/transactions", token, [
          [ "account_id", account_id ], [ "since", since ], [ "before", window_end.utc.iso8601 ],
          [ "limit", 100 ], [ "expand[]", "merchant" ]
        ])["transactions"]
        transactions.concat(page)
        break if page.size < 100

        since = page.last["id"]
      end
      window = window_end
    end
    transactions
  end
end

def monzo_pot_id(transaction)
  transaction.dig("metadata", "pot_id").presence ||
    (transaction["description"] if transaction["description"].to_s.start_with?("pot_"))
end

def monzo_record(transaction, pot_names)
  merchant = transaction["merchant"] if transaction["merchant"].is_a?(Hash)
  name = [
    merchant&.dig("name"), pot_names[monzo_pot_id(transaction)],
    transaction.dig("counterparty", "name"), transaction["description"]
  ].map { |candidate| candidate.to_s.squish }.find(&:present?)
  # A transfer between your own accounts and pots is described by an id.
  name = "Transfer" if name.nil? || name.match?(/\A[a-z]+_[0-9A-Za-z]+\z/)
  notes = transaction["notes"].to_s.squish
  {
    id: transaction["id"],
    date: local_date(transaction["created"]),
    # Monzo debits are negative; Sure's outflows positive.
    amount: -money(transaction["amount"], transaction["currency"]),
    currency: transaction["currency"],
    name:,
    notes: (notes if notes.present? && notes != name),
    # `settled` is "" or absent until it settles.
    pending: transaction["settled"].blank?,
    drop: transaction["decline_reason"].present? || transaction["amount"].to_i.zero?,
    # A move to or from a pot. One that isn't in Sure is matched to nothing,
    # so it is marked a transfer here rather than counting as spending.
    kind: ("funds_movement" if transaction["scheme"] == "uk_retail_pot"),
    extra: { "category" => transaction["category"], "scheme" => transaction["scheme"] }.compact
  }
end

# A pot's transactions are read through the account id Monzo gives the pot,
# which only appears on transfers into or out of it. Remembered once seen.
def monzo_pot_accounts(token, current_accounts, pot_ids)
  known = JSON.parse(Setting[MONZO_POT_ACCOUNTS] || "{}")
  return known if (pot_ids - known.keys).empty?

  current_accounts.each do |account|
    monzo_transactions(token, account["id"], Date.today - MONZO_HISTORY).each do |transaction|
      pot_id = monzo_pot_id(transaction)
      pot_account_id = transaction.dig("metadata", "pot_account_id")
      known[pot_id] = pot_account_id if pot_id && pot_account_id.present?
    end
  end
  Setting[MONZO_POT_ACCOUNTS] = known.to_json
  known
end

def monzo_targets
  token = monzo_access_token
  accounts = monzo_get("/accounts", token)["accounts"].reject { |account| account["closed"] }
  current_accounts = accounts.select { |account| %w[uk_retail uk_retail_joint].include?(account["type"]) }
  # Deleted pots too: they name old transfers.
  all_pots = current_accounts.flat_map do |account|
    monzo_get("/pots", token, [ [ "current_account_id", account["id"] ] ])["pots"]
      .map { |pot| pot.merge("current_account_id" => account["id"]) }
  end
  pots = all_pots.reject { |pot| pot["deleted"] }
  puts "Monzo accounts: #{accounts.map { |account| account['type'] }.join(', ')}"
  puts "Monzo pots: #{pots.map { |pot| pot['name'] }.join(', ')}"
  pot_names = all_pots.to_h { |pot| [ pot["id"], pot["name"] ] }
  mapped_pots = pots.select { |pot| CONFIG.dig("monzo", "accounts").any? { |m| m["pot"] == pot["name"] } }
  pot_accounts = monzo_pot_accounts(token, current_accounts, mapped_pots.map { |pot| pot["id"] })
  # Full history only in the minutes after an approval.
  backfill = MODE == "monzo-login"
  # A backfill's transactions on an account, between two dates, out of one
  # fetch of its whole history that the account and its pots share.
  history = lambda do |account_id, from, to|
    bank = accounts.find { |candidate| candidate["id"] == account_id }
    monzo_transactions(token, account_id, local_date(bank["created"])).select { |t| (from..to).cover?(local_date(t["created"])) }
  end

  CONFIG.dig("monzo", "accounts").map do |mapping|
    label = "Monzo #{mapping['type'] || mapping['pot']}"
    resolve = lambda do
      account = Account.find_by!(name: mapping.fetch("sure"))
      if mapping["type"]
        bank = accounts.find { |candidate| candidate["type"] == mapping["type"] } or
          raise BankError, "no open Monzo account of type #{mapping['type']}"
        account_id = bank["id"]
        opened = local_date(bank["created"])
        balance = lambda do
          response = monzo_get("/balance", token, [ [ "account_id", account_id ] ])
          as_sure_balance(account, money(response["balance"], response["currency"]))
        end
        fetch = lambda do |from, to = nil|
          (to ? history.(account_id, from, to) : monzo_transactions(token, account_id, from)).map { |t| monzo_record(t, pot_names) }
        end
      else
        pot = pots.find { |candidate| candidate["name"] == mapping["pot"] } or
          raise BankError, "no Monzo pot named #{mapping['pot']}"
        account_id = pot_accounts[pot["id"]] or
          raise BankError, "no transfer to or from this pot in the last 90 days, so its transactions can't be read yet"
        opened = local_date(pot["created"])
        balance = -> { money(pot["balance"], pot["currency"]) }
        fetch = lambda do |from, to = nil|
          next monzo_transactions(token, account_id, from).map { |t| monzo_record(t, pot_names) } unless to

          # A backfill, which reaches past the pot's own 90 days: the other
          # side of each transfer on the current account. Interest paid into
          # the pot isn't there, so it is listed as matching nothing at the
          # bank and folded into the opening balance.
          history.(pot["current_account_id"], from, to)
            .select { |t| monzo_pot_id(t) == pot["id"] }
            .map { |t| monzo_record(t, pot_names).merge(id: "#{t['id']}-pot", amount: money(t["amount"], t["currency"]), name: pot["name"]) }
        end
      end
      Target.new(label:, account:, source: "monzo", earliest: Date.today - MONZO_HISTORY,
                 opened: (opened if backfill), fetch:, balance:)
    end
    [ label, resolve ]
  end
end

def monzo_login
  client_id, client_secret = monzo_client
  redirect_uri = CONFIG.dig("monzo", "redirect_uri")
  puts "Press Enter to start."
  $stdin.gets
  state = SecureRandom.hex(8)
  query = URI.encode_www_form(client_id:, redirect_uri:, response_type: "code", state:)
  puts "1. Open this, enter your email and open the link Monzo emails you:\n\n   https://auth.monzo.com/?#{query}\n\n"
  puts "2. Paste the address the browser ends up on (#{redirect_uri}?code=...):"
  params = URI.decode_www_form(URI($stdin.gets.to_s.strip).query.to_s).to_h
  raise BankError, "that address isn't from this login (state mismatch)" unless params["state"] == state

  tokens = save_monzo_tokens(http_json(:post, "#{MONZO_API}/oauth2/token", form: {
    grant_type: "authorization_code", client_id:, client_secret:, redirect_uri:, code: params["code"]
  }), approved_at: nil)
  puts "3. Approve access in the Monzo app; waiting up to 5 minutes..."
  60.times do
    http_json(:get, "#{MONZO_API}/accounts", token: tokens["access_token"])
    store_monzo_tokens(tokens.merge("approved_at" => Time.current.iso8601))
    puts "Approved."
    return
  rescue HttpError => e
    raise unless e.status == 403

    sleep 5
  end
  raise BankError, "Monzo access wasn't approved in time"
end

# ---- Starling ------------------------------------------------------------

def starling_get(path, params = {})
  url = "#{STARLING_API}#{path}"
  url += "?#{URI.encode_www_form(params)}" if params.any?
  http_json(:get, url, token: ENV.fetch("STARLING_TOKEN"))
rescue HttpError => e
  raise unless e.status == 401

  raise BankError, "Starling refused the token (#{e.message}); it was revoked: create another"
end

# By transaction time, at most a year per request.
def starling_feed(account_uid, category_uid, from, to = nil)
  start = from.to_time
  finish = to ? (to + 1).to_time : Time.now
  items = []
  while start < finish
    stop = [ start + 360.days, finish ].min
    items.concat starling_get("/feed/account/#{account_uid}/category/#{category_uid}/transactions-between",
      minTransactionTimestamp: start.utc.iso8601(3), maxTransactionTimestamp: stop.utc.iso8601(3))["feedItems"]
    start = stop
  end
  items
end

# A purchase's round-up leaves the account with it but isn't an item of its
# own in the account's feed (only in the goal's), so it gets a record beside
# the purchase.
def starling_records(item)
  amount = money(item.dig("amount", "minorUnits"), item.dig("amount", "currency"))
  name = [ item["counterPartyName"], item["reference"], item["source"].to_s.humanize ]
    .map { |candidate| candidate.to_s.squish }.find(&:present?)
  record = {
    id: item["feedItemUid"],
    date: local_date(item["transactionTime"]),
    # Amounts are unsigned; Sure's outflows are positive.
    amount: item["direction"] == "IN" ? -amount : amount,
    currency: item.dig("amount", "currency"),
    name:,
    notes: item["userNote"].to_s.squish.presence,
    pending: item["status"] == "PENDING",
    drop: !STARLING_KEEP.include?(item["status"]),
    # A move to or from a space, which is a transfer like a Monzo pot's.
    kind: ("funds_movement" if item["source"] == "INTERNAL_TRANSFER"),
    extra: {
      "status" => item["status"], "spending_category" => item["spendingCategory"], "reference" => item["reference"],
      "source" => item["source"]
    }.compact
  }
  round_up = item.dig("roundUp", "amount")
  return [ record ] unless round_up && round_up["minorUnits"].to_i.positive?

  [ record, record.merge(id: "#{record[:id]}-roundup", name: "Round-up", notes: nil, kind: "funds_movement",
                         amount: money(round_up["minorUnits"], round_up["currency"]), extra: { "round_up_of" => record[:id] }) ]
end

def starling_targets
  accounts = starling_get("/accounts")["accounts"]
  puts "Starling accounts: #{accounts.map { |account| account['name'] }.join(', ')}"

  CONFIG.dig("starling", "accounts").map do |mapping|
    label = "Starling #{mapping['space'] || mapping['account']}"
    resolve = lambda do
      account = Account.find_by!(name: mapping.fetch("sure"))
      bank = if mapping["account"]
        accounts.find { |candidate| candidate["name"] == mapping["account"] } or
          raise BankError, "no Starling account named #{mapping['account']}"
      else
        accounts.first
      end
      account_uid = bank["accountUid"]
      if mapping["space"]
        spaces = starling_get("/account/#{account_uid}/spaces")
        space = spaces["savingsGoals"].to_a.find { |s| s["name"] == mapping["space"] }
        if space
          category_uid = space["savingsGoalUid"]
          amount = space["totalSaved"]
        else
          space = spaces["spendingSpaces"].to_a.find { |s| s["name"] == mapping["space"] } or
            raise BankError, "no Starling space named #{mapping['space']}"
          category_uid = space["spaceUid"]
          amount = space["balance"]
        end
        balance = -> { money(amount["minorUnits"], amount["currency"]) }
      else
        category_uid = bank["defaultCategory"]
        balance = lambda do
          # Settled plus pending outgoing, as the app shows; spaces excluded.
          effective = starling_get("/accounts/#{account_uid}/balance")["effectiveBalance"]
          as_sure_balance(account, money(effective["minorUnits"], effective["currency"]))
        end
      end
      Target.new(
        label:, account:, source: "starling", earliest: nil, balance:,
        # A space's history isn't backfilled.
        opened: (local_date(bank["createdAt"]) if BACKFILL && !mapping["space"]),
        fetch: ->(from, to = nil) { starling_feed(account_uid, category_uid, from, to).flat_map { |item| starling_records(item) } }
      )
    end
    [ label, resolve ]
  end
end

# ---- Sure ----------------------------------------------------------------

# The other provider's entry for the same transaction, near the cutover.
def claimable(foreign, record, start, claimed)
  return nil if record[:date] > start + CLAIM_WINDOW

  foreign.where(amount: record[:amount], currency: record[:currency])
         .where(date: (record[:date] - CLAIM_WINDOW)..(record[:date] + CLAIM_WINDOW))
         .where.not(id: claimed.to_a)
         .min_by { |entry| (entry.date - record[:date]).abs }
end

# Sure's own import adapter can't be used: it records each change under the
# provider's name, and Sure only accepts its built-in providers' names there.
# Same rules, though: an entry edited, excluded or locked in Sure keeps what
# it has, and a locked attribute is left alone.
def upsert(account, source, record, entry)
  entry ||= account.entries.new(external_id: record[:id], source:, entryable: Transaction.new)
  return if entry.persisted? && entry.protected_from_sync?

  attributes = record.slice(:date, :amount, :currency, :name)
  attributes[:notes] = record[:notes] if record[:notes]
  attributes.reject! { |attribute, _| entry.persisted? && entry.locked?(attribute) }
  entry.assign_attributes(attributes)
  entry.transaction.extra = (entry.transaction.extra || {}).merge(source => record[:extra].merge("pending" => record[:pending]))
  # Only on import: Sure sets the kind itself when it matches a transfer.
  entry.transaction.kind = record[:kind] if record[:kind] && entry.new_record?
  entry.save!
  entry.transaction.save! if entry.transaction.changed?
end

# The bank's own category (as set in its app) for a transaction Sure hasn't
# categorised, through the `categories` map in bank-sync.yaml; transfers and
# anything unmapped stay uncategorised. Sure's nightly rules still override
# it, and its AI categorises what's left.
BANK_CATEGORY_KEYS = { "monzo" => "category", "starling" => "spending_category" }.freeze

def categorise(account, source)
  mapping = CONFIG.dig(source, "categories") or return 0

  categories = account.family.categories.where(name: mapping.values.uniq).index_by(&:name)
  missing = mapping.values.uniq - categories.keys
  puts "No Sure category named #{missing.join(', ')}" if missing.any?
  count = 0
  Transaction.joins(:entry).where(entries: { account_id: account.id, source: }, category_id: nil, kind: "standard").find_each do |transaction|
    category = categories[mapping[transaction.extra&.dig(source, BANK_CATEGORY_KEYS.fetch(source))]]
    next if category.nil? || transaction.locked?(:category_id)

    transaction.update!(category:)
    count += 1
  end
  count
end

# Money to or from an account of yours that isn't in Sure (`own_accounts` in
# bank-sync.yaml, by the transaction's name) is a transfer, not spending or
# income. Sure's rules can only make a transfer to an account it has, so this
# marks it here, on any of the account's transactions Sure hasn't matched.
def mark_own_transfers(account)
  names = CONFIG.fetch("own_accounts", []).map { |name| name.downcase.squish }
  return 0 if names.empty?

  Transaction.joins(:entry).where(entries: { account_id: account.id }, kind: "standard")
             .where("LOWER(entries.name) IN (?)", names)
             .where.not(id: Transfer.select(:inflow_transaction_id)).where.not(id: Transfer.select(:outflow_transaction_id))
             .update_all(kind: "funds_movement")
end

def sync_target(target)
  account = target.account
  source = target.source
  if account.linked?
    raise BankError, "#{account.name} is linked to #{account.provider_name}; unlink it in Sure first" unless DRY_RUN

    puts "#{target.label}: #{account.name} is linked to #{account.provider_name}; a sync would refuse it"
  end

  transactions = account.entries.where(entryable_type: "Transaction")
  own = transactions.where(source:)
  foreign = transactions.where.not(external_id: nil).where.not(source: [ source, nil ])
  # Fixed on the first sync: taking over the other provider's last entries
  # would otherwise walk it back a day at a time.
  start_key = "bank_sync_start_#{account.id}"
  start = Setting[start_key]&.then { |stored| Date.iso8601(stored) }
  unless start
    start = [ account.opening_anchor_date + 1, foreign.maximum(:date) ].compact.max
    Setting[start_key] = start.iso8601 unless DRY_RUN
  end
  newest = own.maximum(:date)
  from = newest ? [ start, newest - OVERLAP ].max : start
  if target.earliest && from < target.earliest
    puts "#{target.label}: the bank only returns transactions since #{target.earliest}, not #{from}"
    from = target.earliest
  end

  records = target.fetch.(from).select { |record| record[:date] >= start }
  counts = Hash.new(0)
  returned = records.map { |record| record[:id] }
  claimed = Set.new
  records.each do |record|
    entry = own.find_by(external_id: record[:id])
    if record[:drop]
      next unless entry

      counts[:removed] += 1
      entry.destroy! unless DRY_RUN
      next
    end

    Entry.transaction do
      if entry.nil?
        if (entry = claimable(foreign, record, start, claimed))
          claimed << entry.id
          counts[:taken_over] += 1
          entry.update!(external_id: record[:id], source:) unless DRY_RUN
        else
          counts[:added] += 1
        end
      end
      upsert(account, source, record, entry) unless DRY_RUN
    end
  end

  # Gone from the bank: a pending one was released; a settled one is a
  # surprise worth a look, so it stays.
  own.where(date: from..).where.not(external_id: returned).find_each do |entry|
    if entry.entryable.extra&.dig(source, "pending")
      counts[:removed] += 1
      entry.destroy! unless DRY_RUN
    else
      puts "#{target.label}: #{entry.date} #{entry.name} #{entry.amount} is no longer returned by the bank; left in Sure"
    end
  end
  own_transfers = DRY_RUN ? 0 : mark_own_transfers(account)
  categorised = DRY_RUN ? 0 : categorise(account, source)

  bank_balance = target.balance.()
  # The balance is set by moving the opening balance, which only adds up in
  # the account's currency. Lunch Flow opened its accounts with a zero
  # opening balance in USD; zero is zero in any currency.
  anchor = account.valuations.opening_anchor.includes(:entry).first&.entry
  if anchor && anchor.currency != account.currency
    raise BankError, "#{account.name}'s opening balance is in #{anchor.currency}, not #{account.currency}: fix it in Sure" unless anchor.amount.zero?

    anchor.update!(currency: account.currency) unless DRY_RUN
  end
  unless DRY_RUN
    # Today's balance from the entries as they now are, so the correction
    # below is against them, not the balance before this import.
    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    # Afresh: the account memoises its opening balance.
    account = Account.find(account.id)
  end
  summary = "#{counts[:added]} new, #{counts[:taken_over]} taken over, #{counts[:removed]} removed, " \
            "#{categorised} categorised, #{own_transfers} to your own accounts; " \
            "bank balance #{bank_balance.to_s('F')}, Sure #{account.balance.to_s('F')}"
  puts "#{target.label} -> #{account.name} (since #{from}): #{summary}"
  return if DRY_RUN

  if (bank_balance - account.balance).abs >= BigDecimal("0.01")
    result = account.set_current_balance(bank_balance)
    raise BankError, "couldn't set the balance: #{result.error}" unless result.success?

    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    landed = Account.find(account.id).balance
    raise BankError, "Sure's balance came out at #{landed.to_s('F')}, not the bank's #{bank_balance.to_s('F')}" if (landed - bank_balance).abs >= BigDecimal("0.01")
  elsif counts.values.sum.positive?
    account.sync_later
  end
end

# The dates a backfill covers: from the day the bank opened the account to the
# day before the regular sync's start. Nil when there's nothing to cover.
def backfill_range(target)
  return nil unless target.opened

  stored = Setting["bank_sync_start_#{target.account.id}"]
  stop = (stored ? Date.iso8601(stored) : Date.today) - 1
  [ target.opened, stop ] if target.opened <= stop
end

# Reconciles the account's history with the bank's, up to the regular sync's
# start. A bank transaction Sure already has is linked to it: by id, or else
# the nearest entry from elsewhere (another provider, or typed in) with the
# same amount within CLAIM_WINDOW days, which keeps its name, category and
# notes. Any other bank transaction is imported, filling gaps wherever they
# are. Entries from elsewhere that match nothing at the bank are listed: they
# are duplicates or mistakes, for a person to look at. The opening balance
# moves to the day before the oldest transaction; the balance step of the sync
# that follows sets its amount, which comes out at what the account held when
# it opened (zero, for most) once the history is complete.
def backfill_target(target)
  opened, stop = backfill_range(target)
  return false unless opened

  account = target.account
  source = target.source
  transactions = account.entries.where(entryable_type: "Transaction")
  own = transactions.where(source:)
  others = transactions.where(date: (opened - CLAIM_WINDOW)..(stop + CLAIM_WINDOW))
                       .where("entries.source IS DISTINCT FROM ?", source).to_a
  linked = Set.new
  added = taken = 0
  target.fetch.(opened, stop).each do |record|
    next if record[:drop] || own.exists?(external_id: record[:id])

    other = others.select { |entry| !linked.include?(entry.id) && entry.amount == record[:amount] && entry.currency == record[:currency] && (entry.date - record[:date]).abs <= CLAIM_WINDOW }
                  .min_by { |entry| (entry.date - record[:date]).abs }
    if other
      linked << other.id
      taken += 1
      other.update!(external_id: record[:id], source:) unless DRY_RUN
    else
      added += 1
      upsert(account, source, record, nil) unless DRY_RUN
    end
  end

  unmatched = others.reject { |entry| linked.include?(entry.id) || entry.date < opened || entry.date > stop }
  puts "#{target.label}: #{added} imported, #{taken} linked to what Sure had, from #{opened} to #{stop}; " \
       "#{unmatched.size} of Sure's entries match nothing at the bank"
  unmatched.sort_by(&:date).each { |entry| puts "  #{entry.date} #{entry.amount.to_s('F')} #{entry.name} (#{entry.source || 'typed in'})" }

  oldest = transactions.minimum(:date)
  if !DRY_RUN && oldest && account.opening_anchor_date >= oldest
    result = Account::OpeningBalanceManager.new(account).set_opening_balance(balance: account.opening_anchor_balance, date: oldest - 1)
    raise BankError, "couldn't move the opening balance: #{result.error}" unless result.success?
  end
  true
end

# When Monzo's access was approved, for the alert that it is due again
# (SureMonzoApprovalDue in prometheusrule.yaml). Pushed on every run, so its
# absence means the job isn't running.
def push_metrics
  approved_at = monzo_tokens&.dig("approved_at") or return

  body = %(sure_bank_sync_monzo_approved_timestamp_seconds{namespace="default"} #{Time.iso8601(approved_at).to_i}\n)
  response = Net::HTTP.post(URI(CONFIG.fetch("metrics_url")), body, "Content-Type" => "text/plain")
  puts "Couldn't push metrics: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
rescue StandardError => e
  puts "Couldn't push metrics: #{e.class}: #{e.message}"
end

# ---- Run -----------------------------------------------------------------

# One run at a time: the cron job and a login share Monzo's single token.
ActiveRecord::Base.connection.execute("SELECT pg_advisory_lock(#{'bank'.unpack1('N')})")

case MODE
when "sync"
when "monzo-login"
  monzo_login
else
  abort "Unknown mode #{MODE}: sync, monzo-login; --dry-run, --backfill"
end
puts "Dry run: nothing is written." if DRY_RUN

failures = 0
# Monzo first: after a login its backfill has minutes before Monzo stops
# returning history, so it fetches all of it before writing any.
{ "Monzo" => -> { monzo_targets }, "Starling" => -> { starling_targets } }.each do |bank, targets|
  resolved = targets.().map do |label, resolve|
    [ label, resolve.() ]
  rescue StandardError => e
    [ label, e ]
  end
  resolved.each do |label, target|
    next unless target.is_a?(Target) && target.source == "monzo" && (range = backfill_range(target))

    target.fetch.(*range)
  rescue StandardError => e
    puts "#{label}: couldn't fetch its history (#{e.message})"
  end
  resolved.each do |label, target|
    raise target if target.is_a?(StandardError)

    backfilled = backfill_target(target)
    sync_target(target)
    if backfilled && !DRY_RUN
      account = Account.find(target.account.id)
      puts "#{label}: opening balance on #{account.opening_anchor_date} is now #{account.opening_anchor_balance.to_s('F')}"
    end
  rescue StandardError => e
    failures += 1
    puts "#{label}: #{e.class == BankError ? e.message : "#{e.class}: #{e.message}"}"
  end
rescue StandardError => e
  failures += 1
  puts "#{bank}: #{e.class == BankError ? e.message : "#{e.class}: #{e.message}"}"
end
push_metrics
exit(1) if failures.positive?
