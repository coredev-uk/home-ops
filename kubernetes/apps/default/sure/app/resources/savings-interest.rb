# Pays interest into savings accounts Sure has no feed for, the way the
# provider does: on the 1st of each month, for the month before, on each day's
# balance at the AER then in force (daily rate (1 + AER)^(1/365) - 1, summed
# and rounded to the penny). Against Moneybox's statements that comes out
# within about 10p a month, a little under. Idempotent: a month already paid
# (an entry named "Interest…" on the 1st) is left alone, and it starts after
# the newest one.
#
# Configuration comes from the environment (sure-secret), as JSON:
#   SAVINGS_INTEREST  [{"account": "<Sure account>",
#                       "aer": {"<YYYY-MM-DD from>": <AER %>, …}}, …]
JSON.parse(ENV.fetch("SAVINGS_INTEREST")).each do |config|
  account = Account.find_by!(name: config.fetch("account"))
  # Daily rate for each AER, from the date it applies.
  rates = config.fetch("aer").map { |from, aer| [ Date.iso8601(from), BigDecimal(((1 + aer.to_f / 100)**(1.0 / 365) - 1).to_s) ] }
                .sort.reverse
  daily_rate = ->(day) { rates.find { |from, _| from <= day }&.last or raise "#{account.name}: no AER for #{day}" }

  transactions = account.entries.where(entryable_type: "Transaction")
  last_paid = transactions.where("name LIKE 'Interest%'").maximum(:date)&.beginning_of_month || account.opening_anchor_date.beginning_of_month
  payment = last_paid.next_month
  paid = 0
  while payment <= Date.current
    unless transactions.where(date: payment).where("name LIKE 'Interest%'").exists?
      # Each day's closing balance; a day without a row keeps the last one.
      balances = account.balances.where(currency: account.currency, date: ..(payment - 1)).order(:date).pluck(:date, :end_balance)
      period = payment.prev_month..(payment - 1)
      interest = period.sum do |day|
        balance = balances.reverse_each.find { |date, _| date <= day }&.last || 0
        balance * daily_rate.(day)
      end.round(2)
      if interest.positive?
        account.entries.create!(date: payment, name: "Interest", amount: -interest, currency: account.currency, entryable: Transaction.new)
        # The next month's interest is on balances that include this one.
        Balance::Materializer.new(account, strategy: account.linked? ? :reverse : :forward).materialize_balances
        paid += 1
        puts "#{account.name}: #{interest.to_s('F')} interest for #{period.first.strftime('%B %Y')}, paid #{payment}"
      end
    end
    payment = payment.next_month
  end
  account.sync_later if paid.positive?
  puts "#{account.name}: #{paid} interest payment(s) added"
end
