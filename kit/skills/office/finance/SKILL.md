---
name: finance
description: >
  Personal finance in a Google Sheet through the bundled `finance-table` tool: record
  income, payments, spending, debts and savings from chat messages, voice notes,
  screenshots and bank statements; import statements without duplicates; answer
  «сколько потратила», «какой остаток», «топ категорий». Month and year totals compute
  themselves. Use when the user mentions money spent or received, sends a statement
  or asks about their budget. Every write is confirmed first. Needs a Google login.
  Not for other spreadsheets, mail or documents: use gws.
---

# finance — личные финансы в таблице

Tool path: `"$AGENT_WS/skills/finance/finance-table"`. It runs on gws-cli's login
(`gws-cli auth status`; no login → ask the user to run `agent-login google`).

```bash
FT="$AGENT_WS/skills/finance/finance-table"
"$FT" create --currency RUB --timezone Europe/Moscow     # once, at setup
"$FT" append < rows.json                                 # write confirmed entries
"$FT" rows --from 2026-12-01 --to 2026-12-31             # read the ledger (JSON)
"$FT" match --date 2026-12-05 --amount 1250 --ledger-account "Основная карта" --direction out
"$FT" mark --row 42 --source чат+выписка                 # statement confirmed a chat entry
```

`create` saves the spreadsheet id to `$AGENT_WS/core/finance.json`; the other commands
read it from there. Sources of truth: the user's bank statements and what the user
writes in chat. This skill works with the table only — no calendar, no reminders.

## The table

| Tab | What it is | Who writes |
|---|---|---|
| Операции | the ledger: one operation per row | the agent (append only) |
| Январь … Декабрь | plan and fact per category, progress bars, charts, operations of the month | user: plans; the rest computes |
| Итоги года | month-by-month table, year plan and fact | user: the year in H3 |
| Категории | category names and monthly plans per Тип | user (the agent with confirmation) |
| Балансы | account balance snapshots | the agent, from a screenshot or statement |
| Подписки | recurring payments list | user or agent |
| Настройки | main currency (B4), starting balance (B5), accounts | user at setup |

Orange cells are formulas: never write into them. White cells are input.

### Ledger row (`Операции`, columns A–K)

| Field | Required | Value |
|---|---|---|
| Дата | yes | `YYYY-MM-DD` |
| Тип | yes | Поступления / Платежи / Расходы / Долги / Накопления |
| Категория | yes | a name listed on «Категории» for that Тип (the tool checks); no `* ? ~` |
| Сумма | yes | positive number in the main currency; Тип gives the direction |
| Описание | no | short, from the user's words or the statement |
| Подкатегория | fill it | free text: «кафе», «такси до аэропорта», «стоматолог» |
| Исходная сумма, Валюта, Курс | when not the main currency | Курс = units of Валюта per 1 unit of main currency, so Сумма = Исходная сумма / Курс |
| Счет | yes | an account name from «Настройки» |
| Откуда | yes | чат / выписка / чат+выписка / скриншот |

Which Тип: Поступления — everything that came in; Платежи — fixed and regular
(rent, utilities, phone, subscriptions, insurance, taxes); Расходы — everyday spending;
Долги — paying off loans, cards, installments; Накопления — money set aside for a goal.

`append` takes a JSON list of objects with these field names. Numbers are JSON numbers,
dates are `YYYY-MM-DD` strings; Исходная сумма, Валюта and Курс come all together or not
at all. Any bad row and the tool writes nothing. It writes below the last filled row as
plain values (text is never read as a formula or a number), so other tabs stay intact.

## Setup (once, with the user)

1. Ask: main currency, time zone, accounts (cards, cash, crypto), starting balance.
2. `"$FT" create --currency <ISO> --timezone <Area/City>` and send the user the `url`.
3. Fill «Настройки»: accounts and starting balance (write with `gws-cli sheets write`).
4. Show the default categories and ask what to rename, drop or add. Plans per category
   are optional; the user can fill them in any month tab.

## Rules

1. **Confirm before every write.** Show the entry, wait for «да» / «ок» / «внеси».
   No answer — nothing is written. Several entries go in one confirmation as a list.
2. **Append only.** Never edit or delete existing rows. A correction is a new row with
   the user's consent (for a wrong amount: the user fixes the cell by hand, or the
   agent adds a compensating entry they approve). The only edit the agent makes itself
   is `mark` on the Откуда cell.
3. **Account is required.** If the message does not say which card or cash, ask.
4. **Never invent an FX rate.** Fetch it (below); if the fetch fails, ask the user.
5. **New category only with confirmation.** If nothing fits, propose the closest one
   and offer to add a new category to «Категории».
6. **Text replies.** Answers in chat, no files and no charts — the table has charts.

## From a chat message

Triggers: «потратила», «заплатила», «купила», «перевела», «пришло», «получила»,
«отложила», «вернула долг», a bare amount with a word («-1200 такси»), a voice note
(transcribe with groq-voice first), a receipt or bank screenshot.

Compact form: `-1200 такси`, `+85к зарплата`, `-20 usd подписка`. Minus = outflow,
plus = inflow, «к» = thousand. No date → today in the user's time zone.

Confirmation format:

```
Внести?
• 1 200,00 RUB
• Расходы / Такси / такси до работы
• Основная карта
• 2026-12-05, из чата
```

Foreign currency adds the original: `• 1 200,00 RUB (15.00 USD, курс 0.0125)`.

### Transfers

Moving money between the user's own accounts (card to card, card to cash, exchange)
is neither income nor spending: record nothing. Only money put aside for a goal
(a savings account, a deposit, buying crypto to keep) is one row in Накопления, from
the account the money left. Never Расходы, never two rows.

### Exchange rates

Rate for the operation date (not today's), base = main currency, lowercase codes:

```
https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@<YYYY-MM-DD>/v1/currencies/<main>.json
```

`[<main>][<currency>]` is Курс as is (fiat and crypto: usd, eur, btc, eth, usdt …).
Mirror if it fails: `https://<YYYY-MM-DD>.currency-api.pages.dev/v1/currencies/<main>.json`.
Both fail → ask the user for the rate.

## Bank statements

The user sends a statement (PDF, CSV, XLSX, screenshot). Download it, read every line.

1. Skip own-account transfers, holds that were cancelled, and lines the user excludes.
2. For each line, check `"$FT" match --date D --amount A --ledger-account "<Счет>"
   --direction in|out` (in = money came to the account; a refund is in, not a match for
   the purchase). The amount is taken without sign. It finds only entries not yet
   confirmed by a statement: same account, amount within 3% of Сумма or Исходная сумма
   (bank conversion differs), ±2 days.
   - one match → already recorded from chat: plan `mark --row N --source чат+выписка`;
   - several matches → ask which one;
   - no match → a new entry with Откуда = выписка.
   One ledger entry confirms one statement line only: once a row is planned for `mark`,
   leave it out of the matches for the other lines. A repeated statement (overlapping
   period) finds nothing to confirm; compare its lines with `rows` entries marked
   выписка / чат+выписка before adding anything.
3. Pick Тип and Категория from the merchant and description; unclear lines go to the
   user as a question, not to «Другое» silently.
4. Show one summary: how many new entries (grouped by category with sums), how many
   confirmed by the statement, which lines are unclear. Write only after «да».
5. Chat entries in the statement's period that the statement does not have: list them
   and ask — cash, another card, or a mistake.

## Balances

A screenshot or statement with an account balance → one row in the log of «Балансы»
(header on row 23, columns A–G: Дата, Счет, Остаток, Валюта, Курс, В <main>, Откуда)
after confirmation. Курс and «В <main>» follow the ledger rule: В <main> = Остаток / Курс;
in the main currency leave Курс empty and repeat the balance. Find the first empty row
(`gws-cli sheets read <id> "'Балансы'!A24:A"`) and write exactly that row with
`gws-cli sheets write`; never insert rows. The top of the tab shows the latest balance
per account by itself.

## Questions

Read, then compute or quote:

- one month: the month tab (`gws-cli sheets read <id> "'Декабрь'!A1:Y60"`): the summary
  table rows 10–16 holds plan, fact and closing balance;
- a year: «Итоги года» rows 6–19;
- anything finer (a category over a period, a merchant, top-N): `"$FT" rows --from --to`
  and sum the JSON.

Answer with numbers and the period, e.g. «В декабре на Кафе и доставку ушло 8 400 RUB,
план 6 000, перерасход 2 400».
